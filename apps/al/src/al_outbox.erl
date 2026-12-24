%%%-------------------------------------------------------------------
%%% @doc Outbound events (docs/AVERATO_LEDGER_SPEC.md §10, §11). `emit/6' writes an event in the
%%% caller's transaction. Business units and companies read them two ways:
%%%   * the feed -- GET /v1/events?after=<id> (what the caller may see);
%%%   * webhook subscriptions -- this process POSTs them in order, at least
%%%     once, signed (HMAC-SHA256 of "<timestamp>.<body>" with the
%%%     subscription's secret, header X-Averato-Signature: t=..,v1=..), with
%%%     exponential backoff; an event still failing after 24 hours of retries
%%%     goes to dead_letters and the subscription moves on.
%%% Visibility: a company sees events naming it (merchant_ids); a service
%%% sees events of its business unit.
%%% @end
%%%-------------------------------------------------------------------
-module(al_outbox).
-behaviour(gen_server).

-export([emit/6, feed/3, start_link/0, deliver_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

-define(TICK_MS, 2000).
-define(GIVE_UP_S, 86400).
-define(ACCOUNT_ALERTS, [<<"ledger.recovery.asked">>, <<"ledger.recovery.started">>, <<"ledger.recovery.finished">>,
                         <<"ledger.account.moved">>, <<"ledger.support.reply">>, <<"ledger.payment.reported">>,
                         <<"ledger.payroll.due">>]).

emit(Q, Type, Aggregate, MerchantIds, Bu, Data) ->
    {ok, [{Id}]} = Q("INSERT INTO outbox (event_type, aggregate, merchant_ids, business_unit, data) "
                     "VALUES ($1, $2, $3::text[]::uuid[], $4, $5::text::jsonb) RETURNING event_id",
                     [Type, Aggregate, [M || M <- MerchantIds, is_binary(M)], Bu, jsx:encode(Data)]),
    Id.

%% @doc Events after `After' that `Viewer' may see: {merchant, Id} |
%% {service, BusinessUnit} | admin.
feed(Viewer, After, Limit) ->
    {Where, P} = visible(Viewer),
    {ok, Rows} = al_db:query(["SELECT event_id, event_type, aggregate, business_unit, data::text, created_at "
                              "FROM outbox WHERE event_id > $1 AND ", Where,
                              " ORDER BY event_id LIMIT ", integer_to_list(min(max(Limit, 1), 500))],
                             [After | P]),
    [#{event_id => Id, event_type => T, aggregate => A, business_unit => Bu,
       data => jsx:decode(D, [return_maps]), created_at => al_util:ts(C)} || {Id, T, A, Bu, D, C} <- Rows].

visible(admin) -> {"TRUE", []};
visible({merchant, M}) -> {"$2::text::uuid = ANY(merchant_ids)", [M]};
%% The Messenger's server: the events behind its opt-in account alerts (owner, 20 Dec 2026), whatever their unit;
%% each names the participants to alert, and the server sends only an empty "open the app" push.
visible({service, <<"messenger">>}) -> {"event_type = ANY($2::text[])", [?ACCOUNT_ALERTS]};
visible({service, Bu}) -> {"business_unit = $2", [Bu]}.

%%--------------------------------------------------------------------
%% Delivery
%%--------------------------------------------------------------------
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

deliver_now() -> gen_server:call(?MODULE, deliver, 30000).

init([]) ->
    erlang:send_after(?TICK_MS, self(), tick),
    {ok, #{}}.

handle_call(deliver, _, S) -> {reply, catch run(), S};
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    _ = (catch run()),
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

run() ->
    {ok, Subs} = al_db:query("SELECT subscription_id, owner, url, event_types, secret, last_event_id, failures, "
                             "  extract(epoch FROM now() - COALESCE(first_failure_at, now()))::int "
                             "FROM webhook_subscriptions WHERE active AND next_attempt_at <= now()", []),
    [deliver(S) || S <- Subs],
    ok.

deliver({Id, Owner, Url, Types, Secret, Last, _Failures, FailingFor}) ->
    Events = [E || E = #{event_type := T} <- feed(viewer(Owner), Last, 50), Types =:= [] orelse lists:member(T, Types)],
    Skipped = case Events of [] -> last_id(viewer(Owner), Last); _ -> Last end,
    case Events of
        [] when Skipped =/= Last -> advance(Id, Skipped);
        [] -> ok;
        _ -> send_all(Id, Url, Secret, Events, FailingFor)
    end.

send_all(_, _, _, [], _) -> ok;
send_all(Id, Url, Secret, [#{event_id := E} = Ev | Rest], FailingFor) ->
    Body = jsx:encode(Ev),
    T = integer_to_binary(erlang:system_time(second)),
    Sig = binary:encode_hex(crypto:mac(hmac, sha256, Secret, [T, $., Body]), lowercase),
    H = [{"x-averato-signature", binary_to_list(<<"t=", T/binary, ",v1=", Sig/binary>>)},
         {"x-averato-event-id", integer_to_list(E)}],
    case httpc:request(post, {binary_to_list(Url), H, "application/json", Body},
                       [{timeout, 10000}, {connect_timeout, 3000}], []) of
        {ok, {{_, S, _}, _, _}} when S >= 200, S < 300 ->
            advance(Id, E),
            send_all(Id, Url, Secret, Rest, 0);
        Other when FailingFor >= ?GIVE_UP_S ->
            ?LOG_WARNING("webhook ~p gave up on event ~p: ~p", [Id, E, Other]),
            {ok, _} = al_db:query("INSERT INTO dead_letters (subscription_id, event_id, error) VALUES ($1, $2, $3) "
                                  "ON CONFLICT DO NOTHING", [Id, E, iolist_to_binary(io_lib:format("~p", [Other]))]),
            advance(Id, E);
        _ ->
            {ok, _} = al_db:query(
                "UPDATE webhook_subscriptions SET failures = failures + 1, "
                "  first_failure_at = COALESCE(first_failure_at, now()), "
                "  next_attempt_at = now() + make_interval(secs => LEAST(3600, power(2, LEAST(failures, 12))::int)) "
                "WHERE subscription_id = $1", [Id]),
            ok
    end.

advance(Id, E) ->
    {ok, _} = al_db:query("UPDATE webhook_subscriptions SET last_event_id = $2, failures = 0, first_failure_at = NULL, "
                          "next_attempt_at = now() WHERE subscription_id = $1", [Id, E]),
    ok.

last_id(Viewer, Last) ->
    case feed(Viewer, Last, 500) of
        [] -> Last;
        L -> maps:get(event_id, lists:last(L))
    end.

viewer(<<"service:", Bu/binary>>) -> {service, Bu};
viewer(<<"merchant:", M/binary>>) -> {merchant, M};
viewer(_) -> admin.
