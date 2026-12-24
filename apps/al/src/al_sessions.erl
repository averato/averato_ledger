%%% Metered compute sessions in AT (M-6; averato_payment_rings docs/METERED_SESSIONS.md; contract SessionEscrow): an
%%% agent opens a session with a provider and pays its most into the escrow; the agent signs running totals off the
%%% chain (its own key, or here for an agent whose key the Ledger holds); the provider closes once with the latest; the
%%% agent reclaims sessions never closed. No admin, no fee. The Ledger keeps a list of each agent's sessions.
-module(al_sessions).
-export([open/3, pay/3, voucher/3, close/3, reclaim/3, cancel/3, list/2, on_final/2]).

-define(DEFAULT_MS, 3600000).          % a session lasts an hour unless the agent asks otherwise
-define(DEFAULT_GRACE_MS, 3600000).    % and the agent may take its money back an hour after it ends

open(P, B, Caller) ->
    with_agent(P, B, fun(Ag) ->
        case {al_participant:find(maps:get(<<"provider_id">>, B, <<>>)), amount(maps:get(<<"max">>, B, null), 1),
              amount(maps:get(<<"duration_ms">>, B, ?DEFAULT_MS), 1), amount(maps:get(<<"grace_ms">>, B, ?DEFAULT_GRACE_MS), 1),
              amount(maps:get(<<"max_unvouchered">>, B, 0), 0)} of
            {none, _, _, _, _} -> {error, 404, <<"no_such_provider">>, <<"provider_id: a participant allowed to hold AT">>};
            {_, error, _, _, _} -> {error, 400, <<"bad_amount">>, <<"max is a positive integer of µAT">>};
            {_, _, error, _, _} -> {error, 400, <<"bad_duration">>, <<"duration_ms is a positive number of milliseconds">>};
            {_, _, _, error, _} -> {error, 400, <<"bad_grace">>, <<"grace_ms is a positive number of milliseconds">>};
            {_, _, _, _, error} -> {error, 400, <<"bad_unvouchered">>, <<"max_unvouchered is a number of µAT, not negative">>};
            {{ok, Pr}, {ok, Max}, {ok, Dur}, {ok, Grace}, {ok, Unv}} ->
                Ref = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
                {ok, 1} = al_db:query("INSERT INTO agent_sessions (ref, agent, provider, max, duration_ms, grace_ms, max_unvouchered) "
                                      "VALUES ($1, $2, $3, $4, $5, $6, $7)", [Ref, acct(Ag), acct(Pr), Max, Dur, Grace, Unv]),
                with_ref(Ref, al_operation:start(session_open, Ag, Pr, Max, null, Caller,
                    fun(_) -> #{action => session_open, from => acct(Ag), ref => Ref, provider => acct(Pr), max => integer_to_binary(Max),
                                duration_ms => integer_to_binary(Dur), grace_ms => integer_to_binary(Grace),
                                max_unvouchered => integer_to_binary(Unv)} end, fun(_, _) -> ok end))
        end
    end).

%% The agent pays the session's most into the escrow (after it is opened).
pay(P, B, Caller) ->
    with_session(P, B, fun(Ag, #{max := Max, state := St}, Ref) ->
        case St of
            <<"opened">> -> with_ref(Ref, al_operation:start(session_pay, Ag, undefined, Max, null, Caller,
                                fun(_) -> #{action => session_pay, from => acct(Ag), ref => Ref, amount => integer_to_binary(Max)} end,
                                fun(_, _) -> ok end));
            _ -> {error, 409, <<"not_open">>, #{state => St}}
        end
    end).

%% A voucher for an agent whose key the Ledger holds (an own-key agent signs its own).
voucher(P, B, _Caller) ->
    with_session(P, B, fun(Ag, #{max := Max}, Ref) ->
        case amount(maps:get(<<"total">>, B, null), 0) of
            {ok, T} when T =< Max ->
                case al_gateway:post("/v1/sessions/voucher", #{account => acct(Ag), ref => Ref, total => integer_to_binary(T)}) of
                    {ok, V} -> {ok, 200, V};
                    {error, S, C, D} -> {error, S, C, D}
                end;
            _ -> {error, 400, <<"bad_total">>, #{max => integer_to_binary(Max)}}
        end
    end).

%% The provider closes a held session with the agent's voucher for the total.
close(Pr, B, Caller) ->
    Ref = maps:get(<<"ref">>, B, <<>>),
    case {row(Ref), amount(maps:get(<<"total">>, B, null), 0), maps:get(<<"voucher">>, B, null)} of
        {none, _, _} -> {error, 404, <<"no_such_session">>, <<"no such session">>};
        {#{provider := PA}, _, _} when PA =/= map_get(account, Pr) -> {error, 403, <<"not_the_provider">>, <<"only the session's provider closes it">>};
        {_, error, _} -> {error, 400, <<"bad_total">>, <<"total is an integer of µAT">>};
        {_, _, V} when not is_binary(V) -> {error, 400, <<"bad_voucher">>, <<"voucher: the agent's signature, hex">>};
        {_, {ok, T}, V} ->
            with_ref(Ref, al_operation:start(session_close, Pr, undefined, T, null, Caller,
                fun(_) -> #{action => session_close, from => acct(Pr), ref => Ref, total => integer_to_binary(T), voucher => V} end,
                fun(_, _) -> ok end))
    end.

%% The agent takes back sessions never closed, several in one transaction (after until + grace).
reclaim(P, B, Caller) ->
    with_agent(P, B, fun(Ag) ->
        Refs = [R || R <- maps:get(<<"refs">>, B, []), is_binary(R)],
        Mine = [R || R <- Refs, case row(R) of #{agent := A, state := <<"held">>} -> A =:= acct(Ag); _ -> false end],
        case {Refs, Mine =:= Refs} of
            {[], _} -> {error, 400, <<"bad_refs">>, <<"refs: the sessions to reclaim">>};
            {_, false} -> {error, 409, <<"not_reclaimable">>, <<"each must be a held session of this agent">>};
            _ -> al_operation:start(session_reclaim, Ag, undefined, null, null, Caller,
                                    fun(_) -> #{action => session_reclaim, from => acct(Ag), refs => Refs} end, fun(_, _) -> ok end)
        end
    end).

cancel(P, B, Caller) ->
    with_session(P, B, fun(Ag, _, Ref) ->
        with_ref(Ref, al_operation:start(session_cancel, Ag, undefined, null, null, Caller,
                                         fun(_) -> #{action => session_cancel, from => acct(Ag), ref => Ref} end, fun(_, _) -> ok end))
    end).

%% A principal's (or one agent's) sessions: those still holding money one by one, the closed ones as per-provider
%% day totals.
list(#{account := A} = P, AgentId) ->
    Agents = [acct(Ag) || Ag <- agents_of(P), AgentId =:= undefined orelse maps:get(participant_id, Ag) =:= AgentId]
             ++ [A || maps:get(type, P, null) =:= <<"agent">>],
    {ok, Open} = al_db:query("SELECT ref, agent, provider, max, duration_ms, grace_ms, max_unvouchered, state, "
                             "(extract(epoch FROM created_at) * 1000)::bigint FROM agent_sessions "
                             "WHERE agent = ANY($1) AND state IN ('opening', 'opened', 'held') ORDER BY created_at", [Agents]),
    {ok, Days} = al_db:query("SELECT agent, provider, (closed_at AT TIME ZONE 'UTC')::date::text, count(*), sum(total)::text, "
                             "sum(max - COALESCE(total, 0))::text FROM agent_sessions WHERE agent = ANY($1) AND state = 'closed' "
                             "AND closed_at >= now() - interval '30 days' GROUP BY 1, 2, 3 ORDER BY 3 DESC, 1, 2", [Agents]),
    {ok, 200, #{open => [#{ref => R, agent => Ag, provider => Pr, max => integer_to_binary(M), duration_ms => D, grace_ms => G,
                           max_unvouchered => integer_to_binary(U), state => S, opened_at => C,
                           until => case chain_session(R) of #{<<"until">> := Un} when Un > 0 -> Un; _ -> C + D end}
                         || {R, Ag, Pr, M, D, G, U, S, C} <- Open],
                closed_by_day => [#{agent => Ag, provider => Pr, day => Dy, sessions => N, paid => Pd, returned => Rt}
                                  || {Ag, Pr, Dy, N, Pd, Rt} <- Days]}}.

%% From a final operation's events: the escrow's word on each session.
on_final(Q, Events) ->
    lists:foreach(fun(#{<<"contract">> := <<"SessionEscrow">>, <<"name">> := N, <<"args">> := Args}) -> event(Q, N, Args);
                     (_) -> ok
                  end, Events).

event(Q, <<"Opened">>, [_, _, _, Ref]) -> set(Q, Ref, <<"opened">>);
event(Q, <<"Held">>, [Ref]) -> set(Q, Ref, <<"held">>);
event(Q, <<"Closed">>, [_, T, Ref]) ->
    {ok, _} = Q("UPDATE agent_sessions SET state = 'closed', total = $2, closed_at = now() WHERE ref = $1", [Ref, int(T)]);
event(Q, <<"Reclaimed">>, [_, _, Ref]) ->
    {ok, _} = Q("UPDATE agent_sessions SET state = 'reclaimed', total = 0, closed_at = now() WHERE ref = $1", [Ref]);
event(Q, <<"Cancelled">>, [Ref]) -> set(Q, Ref, <<"cancelled">>);
event(_, _, _) -> ok.

set(Q, Ref, St) -> {ok, _} = Q("UPDATE agent_sessions SET state = $2 WHERE ref = $1", [Ref, St]), ok.

%%--------------------------------------------------------------------

with_agent(P, B, Fun) ->
    case maps:get(type, P, null) of
        <<"agent">> -> Fun(P);                                    % the agent itself (an own-key agent's own session)
        _ -> case al_participant:find(maps:get(<<"agent_id">>, B, <<>>)) of
                 {ok, #{type := <<"agent">>, owner_id := O} = Ag} when O =:= map_get(participant_id, P) -> Fun(Ag);
                 _ -> {error, 404, <<"not_your_agent">>, <<"no such agent of yours">>}
             end
    end.

with_session(P, B, Fun) ->
    with_agent(P, B, fun(Ag) ->
        Ref = maps:get(<<"ref">>, B, <<>>),
        case row(Ref) of
            #{agent := A} = R when A =:= map_get(account, Ag) -> Fun(Ag, R, Ref);
            _ -> {error, 404, <<"no_such_session">>, <<"no such session of this agent">>}
        end
    end).

row(Ref) when is_binary(Ref) ->
    case al_db:query("SELECT agent, provider, max, state FROM agent_sessions WHERE ref = $1", [Ref]) of
        {ok, [{A, Pr, M, S}]} -> #{agent => A, provider => Pr, max => M, state => S};
        _ -> none
    end;
row(_) -> none.

chain_session(Ref) -> case al_gateway:get("/v1/sessions/" ++ binary_to_list(Ref)) of {ok, M} -> M; _ -> #{} end.

agents_of(#{participant_id := Id}) ->
    {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE owner_id = $1::text::uuid AND type = 'agent'", [Id]),
    [Ag || {AgId} <- Rows, {ok, Ag} <- [al_participant:find(AgId)]].

with_ref(Ref, {ok, S, View}) -> {ok, S, View#{session_ref => Ref}};
with_ref(_, Other) -> Other.

acct(#{account := A}) -> A.
int(B) when is_binary(B) -> binary_to_integer(B);
int(I) when is_integer(I) -> I.
amount(N, Min) when is_integer(N), N >= Min -> {ok, N};
amount(B, Min) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N >= Min -> {ok, N}; _ -> error end;
amount(_, _) -> error.
