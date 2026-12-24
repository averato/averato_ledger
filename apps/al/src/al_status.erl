%%%-------------------------------------------------------------------
%%% @doc The public status page (P-13, owner 20 Dec 2026): is paying in AVER working now, how it went over the last
%%% 90 days, and what the platform says about any incident. Every minute each component is checked and sampled:
%%%   payments      the Ledger and its database; no payment stuck after signing (submitted, not final in 10 minutes);
%%%   chain         Averato Chain answers; where blocks come continuously (epoch finality), new blocks within 5
%%%                 minutes and finality no more than `status_finality_lag' blocks behind (default 200);
%%%   balances      the last daily reconciliation found the Ledger and the chain equal, within 26 hours;
%%%   notifications no shop's webhook failing;
%%%   meters        only where there are meters in service (reporting in the last 7 days): none more than 3 hours behind.
%%% Public: no participant's data, no amounts. GET /v1/status (JSON) and /status (the page).
%%% @end
%%%-------------------------------------------------------------------
-module(al_status).
-behaviour(gen_server).

-export([public/0, page/1, sample/0, incident/2, update/3]).
-export([start_link/0, init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TICK_MS, 60000).
-define(COMPONENTS, [{<<"payments">>, <<"Payments">>, <<"Paying, receiving and payment requests (Averato Ledger)">>},
                     {<<"chain">>, <<"Averato Chain">>, <<"Confirming payments on the chain">>},
                     {<<"balances">>, <<"Balances check">>, <<"The daily check that every account matches the chain">>},
                     {<<"notifications">>, <<"Shop notifications">>, <<"Payment notices to shops (webhooks)">>},
                     {<<"meters">>, <<"Electricity meters">>, <<"Hourly meter readings">>}]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> erlang:send_after(5000, self(), tick), {ok, #{}}.
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S0) ->
    S = case catch sample(S0) of M when is_map(M) -> M; _ -> S0 end,
    erlang:send_after(?TICK_MS, self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

sample() -> sample(#{}).

%% One sample of every component; the chain's last height and when it last moved are carried between samples.
sample(S) ->
    {Chain, S1} = chain(S),
    Checks = [{<<"payments">>, payments()}, {<<"chain">>, Chain}, {<<"balances">>, balances()},
              {<<"notifications">>, notifications()}] ++ [{<<"meters">>, M} || M <- meters()],
    al_db:tx(fun(Q) ->
        [{ok, 1} = Q("INSERT INTO status_samples (component, state, detail) VALUES ($1, $2, $3)", [C, St, D]) || {C, {St, D}} <- Checks],
        {ok, _} = Q("DELETE FROM status_samples WHERE at < now() - interval '95 days'", []),
        ok
    end),
    S1.

payments() ->
    case catch al_db:query("SELECT count(*) FROM operations WHERE state IN ('submitted', 'included') AND updated_at < now() - interval '10 minutes'", []) of
        {ok, [{0}]} -> {<<"operational">>, null};
        {ok, [{N}]} -> {<<"degraded">>, iolist_to_binary(io_lib:format("~B payments are taking longer than usual to confirm", [N]))};
        _ -> {<<"down">>, <<"the Ledger cannot reach its database">>}
    end.

chain(S) ->
    Now = erlang:system_time(second),
    case catch al_gateway:get("/v1/chain") of
        {ok, #{<<"height">> := H} = C} ->
            Moved = case maps:get(height, S, undefined) of H -> maps:get(moved_at, S, Now); _ -> Now end,
            S1 = S#{height => H, moved_at => Moved},
            Lag = case maps:get(<<"finalized_height">>, C, null) of null -> 0; F -> H - F end,
            Max = application:get_env(al, status_finality_lag, 200),
            R = case maps:get(<<"epoch_finality">>, C, false) of
                    true when Now - Moved > 300 -> {<<"down">>, <<"no new blocks for more than 5 minutes">>};
                    true when Lag > Max -> {<<"degraded">>, <<"payments are confirmed, but final confirmation is slower than usual">>};
                    _ -> {<<"operational">>, null}
                end,
            {R, S1};
        _ -> {{<<"down">>, <<"Averato Chain does not answer">>}, S}
    end.

balances() ->
    case catch al_db:query("SELECT ok, created_at > now() - interval '26 hours' FROM reconciliations ORDER BY reconciliation_id DESC LIMIT 1", []) of
        {ok, [{true, true}]} -> {<<"operational">>, null};
        {ok, [{false, _}]} -> {<<"degraded">>, <<"the last check found a difference; the platform is looking into it">>};
        {ok, [{true, false}]} -> {<<"degraded">>, <<"the daily check is late">>};
        {ok, []} -> {<<"operational">>, null};
        _ -> {<<"degraded">>, <<"the daily check could not be read">>}
    end.

notifications() ->
    case catch al_db:query("SELECT count(*) FILTER (WHERE active AND failures > 0) FROM webhook_subscriptions", []) of
        {ok, [{0}]} -> {<<"operational">>, null};
        {ok, [{N}]} -> {<<"degraded">>, iolist_to_binary(io_lib:format("notices to ~B shops are being retried", [N]))};
        _ -> {<<"degraded">>, null}
    end.

meters() ->
    Now = erlang:system_time(second) div 3600,
    %% meters in service: those that reported in the last 7 days (TechUpgrade's monitoring lists every meter)
    case catch al_db:query("SELECT max(r.hour) FROM participants p JOIN meter_readings r ON r.participant_id = p.participant_id "
                           "WHERE p.energy_role IS NOT NULL AND p.meter_key IS NOT NULL GROUP BY p.participant_id "
                           "HAVING max(r.hour) >= $1", [Now - 1 - 7 * 24]) of
        {ok, []} -> [];
        {ok, Rows} ->
            Late = length([x || {L} <- Rows, L =:= null orelse Now - 1 - L > 3]),
            case Late of
                0 -> [{<<"operational">>, null}];
                _ -> [{<<"degraded">>, iolist_to_binary(io_lib:format("~B of ~B meters are more than 3 hours behind", [Late, length(Rows)]))}]
            end;
        _ -> []
    end.

%% -- the public view -------------------------------------------------------------------------------------------------

public() ->
    {ok, Last} = al_db:query("SELECT DISTINCT ON (component) component, state, detail, at FROM status_samples "
                             "WHERE at > now() - interval '10 minutes' ORDER BY component, at DESC", []),
    {ok, Days} = al_db:query("SELECT component, to_char(date_trunc('day', at AT TIME ZONE 'Europe/Sofia'), 'YYYY-MM-DD'), "
                             "  count(*) FILTER (WHERE state = 'operational'), count(*) FILTER (WHERE state = 'degraded'), "
                             "  count(*) FILTER (WHERE state = 'down'), count(*) "
                             "FROM status_samples WHERE at > now() - interval '90 days' GROUP BY 1, 2 ORDER BY 1, 2", []),
    Now = maps:from_list([{C, {St, D, At}} || {C, St, D, At} <- Last]),
    Components = [begin
        {St, D, At} = maps:get(Id, Now, {<<"unknown">>, <<"no recent check">>, null}),
        Ds = [#{day => Day, operational => O, degraded => Dg, down => Dn, samples => N} || {C, Day, O, Dg, Dn, N} <- Days, C =:= Id],
        #{id => Id, name => Name, description => Desc, state => St, detail => D, checked_at => al_util:ts(At), days => Ds,
          availability_90d => availability(Ds)}
    end || {Id, Name, Desc} <- ?COMPONENTS, Id =/= <<"meters">> orelse maps:is_key(Id, Now)],
    Overall = case [St || #{state := St} <- Components] of
        L -> case {lists:member(<<"down">>, L), lists:member(<<"degraded">>, L) orelse lists:member(<<"unknown">>, L)} of
                 {true, _} -> <<"down">>; {_, true} -> <<"degraded">>; _ -> <<"operational">>
             end
    end,
    #{overall => Overall, components => Components, incidents => incidents(), generated_at => al_util:ts(calendar:universal_time())}.

%% Operational minutes, degraded counted half, as a percentage with two decimals.
availability([]) -> null;
availability(Ds) ->
    N = lists:sum([X || #{samples := X} <- Ds]),
    Good = lists:sum([O + Dg / 2 || #{operational := O, degraded := Dg} <- Ds]),
    float_to_binary(100 * Good / N, [{decimals, 2}]).

incidents() ->
    {ok, Rows} = al_db:query("SELECT incident_id, title, impact, array_to_string(components, ','), state, created_at, resolved_at "
                             "FROM status_incidents WHERE resolved_at IS NULL OR resolved_at > now() - interval '14 days' "
                             "ORDER BY created_at DESC LIMIT 20", []),
    [begin
        {ok, Us} = al_db:query("SELECT state, message, at FROM status_updates WHERE incident_id = $1 ORDER BY at DESC", [Id]),
        #{incident_id => Id, title => T, impact => I, components => [X || X <- binary:split(Cs, <<",">>, [global]), X =/= <<>>],
          state => St, created_at => al_util:ts(At), resolved_at => al_util:ts(R),
          updates => [#{state => S, message => M, at => al_util:ts(A)} || {S, M, A} <- Us]}
     end || {Id, T, I, Cs, St, At, R} <- Rows].

%% An admin opens an incident ({title, impact, components, message}) and updates it ({state, message}).
incident(B, Caller) ->
    Comps = [C || C <- maps:get(<<"components">>, B, []), lists:keymember(C, 1, ?COMPONENTS)],
    case {maps:get(<<"title">>, B, null), maps:get(<<"impact">>, B, <<"minor">>), maps:get(<<"message">>, B, null)} of
        {T, I, M} when is_binary(T), byte_size(T) > 0, byte_size(T) =< 120, (I =:= <<"minor">> orelse I =:= <<"major">>), is_binary(M), byte_size(M) > 0 ->
            {ok, [{Id}]} = al_db:query("INSERT INTO status_incidents (title, impact, components, state, created_by) "
                                       "VALUES ($1, $2, $3, 'investigating', $4) RETURNING incident_id", [T, I, Comps, Caller]),
            {ok, 1} = al_db:query("INSERT INTO status_updates (incident_id, state, message, created_by) VALUES ($1, 'investigating', $2, $3)", [Id, M, Caller]),
            {ok, 201, #{incident_id => Id}};
        _ -> {error, 400, <<"bad_incident">>, <<"title (up to 120), impact minor|major, message; components from the page's list">>}
    end.

update(Id, B, Caller) ->
    St = maps:get(<<"state">>, B, null), M = maps:get(<<"message">>, B, null),
    case lists:member(St, [<<"investigating">>, <<"identified">>, <<"monitoring">>, <<"resolved">>]) andalso is_binary(M) andalso M =/= <<>> of
        false -> {error, 400, <<"bad_update">>, <<"state investigating|identified|monitoring|resolved, and a message">>};
        true ->
            case al_db:query("UPDATE status_incidents SET state = $2, resolved_at = CASE WHEN $2 = 'resolved' THEN now() ELSE NULL END "
                             "WHERE incident_id = $1", [Id, St]) of
                {ok, 1} ->
                    {ok, 1} = al_db:query("INSERT INTO status_updates (incident_id, state, message, created_by) VALUES ($1, $2, $3, $4)", [Id, St, M, Caller]),
                    {ok, 200, #{incident_id => Id, state => St}};
                _ -> {error, 404, <<"no_incident">>, <<"no such incident">>}
            end
    end.

%% The page and its own script and style, as separate files (a host's Content-Security-Policy may forbid inline ones).
page(File) ->
    {ok, Bin} = file:read_file(filename:join([code:priv_dir(al), "status", File])),
    Bin.
