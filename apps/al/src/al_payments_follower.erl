%%%-------------------------------------------------------------------
%%% @doc Follows Averato Payments' event feed (spec §7b): when the payment
%%% request of an AVERi purchase is paid (payment_request.paid, or
%%% .manually_confirmed when the project's company confirms a bank
%%% transfer), the purchase is marked paid and its AVERi issued. The feed
%%% position is stored, so nothing is missed or handled twice across
%%% restarts; issuing is idempotent anyway (once per payment).
%%% @end
%%%-------------------------------------------------------------------
-module(al_payments_follower).
-behaviour(gen_server).

-export([start_link/0, run_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

-define(PAID, [<<"payment_request.paid">>, <<"payment_request.manually_confirmed">>]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

run_now() -> gen_server:call(?MODULE, run, 60000).

init([]) ->
    erlang:send_after(tick(), self(), tick),
    {ok, #{}}.

handle_call(run, _, S) -> {reply, catch run(), S};
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    _ = (catch run()),
    erlang:send_after(tick(), self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

tick() -> application:get_env(al, payments_follow_ms, 3000).

run() ->
    case al_payments:enabled() of
        false -> ok;
        true ->
            {ok, _} = al_db:query("INSERT INTO feed_positions (feed) VALUES ('payments') ON CONFLICT DO NOTHING", []),
            {ok, [{Pos}]} = al_db:query("SELECT position FROM feed_positions WHERE feed = 'payments'", []),
            case al_payments:events(Pos) of
                {ok, #{<<"events">> := Evs}} -> lists:foreach(fun handle/1, Evs);
                _ -> ok
            end
    end.

handle(#{<<"event_id">> := Id, <<"event_type">> := T} = E) ->
    case lists:member(T, ?PAID) of
        true -> paid(maps:get(<<"data">>, E, #{}));
        false -> ok
    end,
    {ok, _} = al_db:query("UPDATE feed_positions SET position = GREATEST(position, $1), updated_at = now() WHERE feed = 'payments'", [Id]),
    ok.

paid(#{<<"request_id">> := R, <<"paid_amount">> := Eur}) ->
    Ref = integer_to_binary(R),
    case al_db:query("SELECT purchase_id::text FROM averi_purchases WHERE payment_ref = $1", [Ref]) of
        {ok, [{P}]} ->
            case al_averi:paid(P, #{<<"eur_paid">> => Eur, <<"payment_ref">> => Ref}, <<"service:payments">>) of
                {ok, _, _} -> ok;
                {error, _, Code, _} -> ?LOG_WARNING("AVERi purchase ~s, payment ~s: ~s", [P, Ref, Code])
            end;
        {ok, []} ->
            %% Or AVER bought from a producer (al_exchange).
            case al_db:query("SELECT order_id::text FROM exchange_orders WHERE payment_ref = $1", [Ref]) of
                {ok, [{O}]} ->
                    case al_exchange:paid(O, Eur) of
                        ok -> ok;
                        {error, _, Code, _} -> ?LOG_WARNING("AVER order ~s, payment ~s: ~s", [O, Ref, Code])
                    end;
                {ok, []} -> ok                             % not one of ours
            end
    end;
paid(_) -> ok.
