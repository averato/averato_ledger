%%%-------------------------------------------------------------------
%%% @doc The Agent Ring for a person or company and its own agents (averato_payment_rings docs/AGENT_RING.md §2):
%%% the balances in each ring, its agents with their AT, the ceiling over all of them, topping an agent up (bridge
%%% in) and bringing AT back (bridge out). Amounts in µ-units as decimal strings.
%%%
%%% Essential first (S-10): a top-up never takes what the principal needs for electricity. It is capped at what is
%%% above al_rings:essential_cover/1, the one essential-first figure. The chain also refuses it while the principal
%%% is restricted, and above its ceiling.
%%%
%%% Bringing AT back: for an agent whose key the Ledger holds, the principal signs. For an own-key agent the agent
%%% signs (the operation is prepared for its own key). Its principal may sign instead only once the agent has been
%%% dormant for 90 days (AgentToken may_bring_back).
%%% @end
%%%-------------------------------------------------------------------
-module(al_agents).

-export([balances/1, mine/1, set_ceiling/3, topup/3, bring_back/3, bring_out/3, allow_holder/2, register/3, pay/3, on_final/2, forget/1, follow_principal/2]).

-define(MIN_PAYMENT, 10000).      % µAT: agent payments of at least 0.01 AT (S-8), fee-free
-define(DAILY_PAYMENTS, 1000).   % an agent's payments per UTC day (S-8)

-define(DORMANT_MS, 90 * 86400000).

%% {ct, at, it}: the principal's AVER, its agents' AT together, IT (none yet). From the Ledger's journal (written at
%% finality), as every balance is; reconciliation checks it against the chain.
balances(#{account := A} = P) ->
    Aver = integer_to_binary(al_recon:balance(A)),
    %% its own AVERa (a provider or producer paid in it) and its agents'
    Avera = integer_to_binary(at_of(A) + lists:sum([at_of(GA) || #{account := GA} <- agents_of(P)])),
    %% OD-10 names; ct/at/it kept for clients not yet moved to them
    {ok, 200, #{'AVER' => Aver, 'AVERa' => Avera, 'AVERi' => <<"0">>, ct => Aver, at => Avera, it => <<"0">>}}.

%% The principal's agents and what it may top up now, with what limits it.
mine(#{account := A} = P) ->
    case principal(A) of
        none -> {error, 404, <<"no_agent_ring">>, <<"the Agent Ring is not available yet">>};
        unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
        #{<<"ceiling">> := Ceil} = C ->
            %% each agent's record from the Ledger's own table; the chain only for one it has not seen yet
            Recs = pmap(fun(#{account := GA}) -> known_rec(GA) end, agents_of(P)),
            #{ceiling_room := Room, above_essential := Above, topup_headroom := H, topup_reason := Why} = room(P, C),
            Now = erlang:system_time(millisecond),
            Agents = [begin
                          Rec = maps:get(GA, Recs, null),
                          Last = case Rec of #{<<"last_active">> := L} -> int(L); _ -> null end,
                          Own = own_key(Ag),
                          #{participant_id => Id, name => al_participant:name_of(Ag), account => GA,
                            ct => integer_to_binary(al_recon:balance(GA)), at => integer_to_binary(at_of(GA)),
                            'AVER' => integer_to_binary(al_recon:balance(GA)), 'AVERa' => integer_to_binary(at_of(GA)),   % OD-10
                            limits => case Rec of
                                          #{<<"per_tx">> := Tx, <<"per_day">> := D, <<"per_period">> := Pe} ->
                                              #{per_tx => bin(Tx), per_day => bin(D), per_period => bin(Pe)};
                                          _ -> null
                                      end,
                            own_key => Own,
                            dormant_since => case {Own, Last} of
                                                 {true, L2} when is_integer(L2), Now - L2 >= ?DORMANT_MS -> iso(L2 div 1000);
                                                 _ -> null
                                             end}
                      end || #{participant_id := Id, account := GA} = Ag <- agents_of(P)],
            {ok, 200, #{ceiling => Ceil, outstanding => maps:get(<<"bridged">>, C, <<"0">>),
                        ceiling_room => integer_to_binary(Room), above_essential => integer_to_binary(Above),
                        topup_headroom => integer_to_binary(H), topup_reason => Why, agents => Agents,
                        %% the Agent Ring's own rules (S-8), so a person can see them before a payment is refused
                        rules => #{min_payment => integer_to_binary(?MIN_PAYMENT), payments_per_day => ?DAILY_PAYMENTS,
                                   dormant_days => ?DORMANT_MS div 86400000}}}
    end.

%% The principal limits what all its agents may hold together (its own signature).
set_ceiling(P, B, Caller) ->
    case amount(maps:get(<<"ceiling">>, B, null), 0) of
        {ok, X} -> al_operation:start(set_ceiling, P, undefined, X, null, Caller,
                                      fun(Op) -> #{action => set_ceiling, from => acct(P), ceiling => integer_to_binary(X), ref => Op} end, fun(_, _) -> ok end);
        error -> {error, 400, <<"bad_amount">>, <<"ceiling is a non-negative integer of µAT">>}
    end.

%% Topping up one's own agent: CT burned, AT minted to the agent, within essential first and the ceiling.
topup(P, B, Caller) ->
    with_agent(P, B, fun(Ag) ->
        case amount(maps:get(<<"amount">>, B, null), 1) of
            error -> bad_amount();
            {ok, X} ->
                case principal(acct(P)) of
                    unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
                    Pr0 ->
                Pr = case Pr0 of none -> #{}; Pm -> Pm end,
                #{above_essential := Above, ceiling_room := Room} = room(P, Pr),
                if
                    X > Above -> {error, 409, <<"ESSENTIAL_FIRST_CAP">>, #{headroom => integer_to_binary(Above)}};
                    X > Room -> {error, 409, <<"CEILING_EXCEEDED">>, #{ceiling => maps:get(<<"ceiling">>, Pr, <<"0">>)}};
                    true -> al_operation:start(bridge_in, P, Ag, X, null, Caller,
                                               fun(Op) -> #{action => bridge_in, from => acct(P), agent => acct(Ag),
                                                            amount => integer_to_binary(X), ref => Op} end, fun(_, _) -> ok end)
                end
                end
        end
    end).

%% Bringing AT back to the principal's CT: signed by the principal for a Ledger-held agent, by the agent itself for an
%% own-key agent (the principal only once it is dormant).
bring_back(P, B, Caller) ->
    with_agent(P, B, fun(Ag) ->
        case amount(maps:get(<<"amount">>, B, null), 1) of
            error -> bad_amount();
            {ok, X} ->
                case at_of(acct(Ag)) >= X of
                    false -> {error, 409, <<"INSUFFICIENT_BALANCE">>, #{ring => <<"AVERa">>}};
                    true ->
                        Dormant = case agent_rec(acct(Ag)) of
                                      #{<<"last_active">> := L} -> erlang:system_time(millisecond) - int(L) >= ?DORMANT_MS;
                                      _ -> false
                                  end,
                        Signer = case own_key(Ag) andalso not Dormant of
                                     true -> Ag;
                                     false -> P
                                 end,
                        al_operation:start(bridge_out, Signer, Ag, X, null, Caller,
                                           fun(Op) -> #{action => bridge_out, from => acct(Signer), holder => acct(Ag),
                                                        amount => integer_to_binary(X), ref => Op} end, fun(_, _) -> ok end)
                end
        end
    end).

%% A holder that is not an agent (a compute provider or a producer paid in AVERa) brings its own AVERa back to its
%% own AVER (TR-042; EnergyMint.bridge_out signed by the holder itself). Agents use bring_back/3 (principal rules).
bring_out(#{account := A} = P, B, Caller) ->
    case {maps:get(type, P, null), amount(maps:get(<<"amount">>, B, null), 1)} of
        {<<"agent">>, _} -> {error, 400, <<"use_bring_back">>, <<"an agent's AVERa comes back through /v1/agents/bring-back">>};
        {_, error} -> bad_amount();
        {_, {ok, X}} ->
            case at_of(A) >= X of
                false -> {error, 409, <<"INSUFFICIENT_BALANCE">>, #{ring => <<"AVERa">>}};
                true -> al_operation:start(bridge_out, P, P, X, null, Caller,
                                           fun(Op) -> #{action => bridge_out, from => A, holder => A,
                                                        amount => integer_to_binary(X), ref => Op} end, fun(_, _) -> ok end)
            end
    end.

%% The platform lets a provider or producer hold AVERa (AgentToken.allow_holder), so agents can pay it.
allow_holder(#{account := A}, Allowed) ->
    case al_gateway:post("/v1/agent-ring/holders", #{account => A, allowed => Allowed =/= false}) of
        {ok, _} -> {ok, 200, #{account => A, holder => Allowed =/= false}};
        {error, S, Code, D} -> {error, S, Code, D}
    end.

%% Registers a new agent with AgentToken (its principal; own key or not), and in the Ledger's own table. A chain
%% without the Agent Ring is fine.
register(AgentAccount, PrincipalAccount, OwnKey) ->
    case al_gateway:post("/v1/agent-ring/agents", #{account => AgentAccount, principal => PrincipalAccount, own_key => OwnKey}) of
        {ok, _} -> {ok, _} = al_db:query("INSERT INTO agent_ring_agents (account, principal, own_key, per_period) VALUES ($1, $2, $3, 0) "
                                         "ON CONFLICT (account) DO NOTHING", [AgentAccount, PrincipalAccount, OwnKey =:= true]),
                   ok;
        _ -> ok
    end.

%% An agent pays in AT, through the Ledger (TR-041): at least 0.01 AT and at most 1,000 payments a UTC day, fee-free (S-8);
%% within the limits its principal set (checked on chain). Signed by the agent: at once if the Ledger holds its key,
%% else prepared for its own key.
pay(P, B, Caller) ->
    with_agent(P, B, fun(Ag) ->
        To = case al_participant:find(maps:get(<<"to">>, B, <<>>)) of
                 {ok, #{account := TA}} -> TA;
                 none -> maps:get(<<"to_account">>, B, null)
             end,
        {ok, [{Today}]} = al_db:query("SELECT count(*) FROM operations WHERE participant_id = $1::text::uuid AND kind = 'at_transfer' "
                                      "AND created_at >= date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' "
                                      "AND state <> 'failed'", [maps:get(participant_id, Ag)]),
        case {amount(maps:get(<<"amount">>, B, null), 1), is_binary(To)} of
            {error, _} -> bad_amount();
            {_, false} -> {error, 400, <<"bad_recipient">>, <<"to (a participant) or to_account (ak_)">>};
            {{ok, X}, _} when X < ?MIN_PAYMENT -> {error, 409, <<"AGENT_MIN_PAYMENT">>, #{min => integer_to_binary(?MIN_PAYMENT)}};
            {_, _} when Today >= ?DAILY_PAYMENTS -> {error, 409, <<"AGENT_DAILY_LIMIT">>, #{limit => ?DAILY_PAYMENTS}};
            {{ok, X}, true} ->
                al_operation:start(at_transfer, Ag, undefined, X, maps:get(<<"purpose">>, B, null), Caller,
                                   fun(Op) -> #{action => at_transfer, from => acct(Ag), to => To, amount => integer_to_binary(X), ref => Op} end,
                                   fun(_, _) -> ok end)
        end
    end).

%% From a final operation's events (inside its transaction): an agent's AT payment is a move (the dormant rule); a
%% change of its limits is read again from the chain on the next view.
on_final(Q, Events) ->
    lists:foreach(fun(#{<<"contract">> := <<"AgentToken">>, <<"name">> := <<"Transfer">>, <<"args">> := [F | _]}) ->
                          {ok, _} = Q("UPDATE agent_ring_agents SET last_active = now(), updated_at = now() WHERE account = $1", [F]);
                     (#{<<"contract">> := <<"AgentToken">>, <<"name">> := <<"AgentRegistered">>, <<"args">> := [A | _]}) ->
                          %% (re-)registered: its principal or limits may have changed; read again from the chain
                          {ok, _} = Q("UPDATE agent_ring_agents SET per_period = NULL, updated_at = now() WHERE account = $1", [A]);
                     (#{<<"contract">> := <<"AgentToken">>, <<"name">> := <<"LimitsSet">>, <<"args">> := [A, Tx, Day | _]}) ->
                          {ok, _} = Q("UPDATE agent_ring_agents SET per_tx = $2, per_day = $3, per_period = NULL, updated_at = now() "
                                      "WHERE account = $1", [A, int(Tx), int(Day)]);
                     (_) -> ok
                  end, Events).

%% An agent's record as the Ledger knows it, in the chain's shape; read from the chain (and kept) when it has none,
%% or when its limits just changed.
known_rec(A) ->
    case al_db:query("SELECT principal, own_key, per_tx, per_day, per_period, "
                     "(extract(epoch FROM last_active) * 1000)::bigint FROM agent_ring_agents WHERE account = $1", [A]) of
        {ok, [{Pr, Own, Tx, D, Pe, Last}]} when Pe =/= null ->
            #{<<"principal">> => Pr, <<"own_key">> => Own, <<"per_tx">> => integer_to_binary(Tx), <<"per_day">> => integer_to_binary(D),
              <<"per_period">> => integer_to_binary(Pe), <<"last_active">> => integer_to_binary(Last)};
        _ ->
            case agent_rec(A) of
                #{<<"principal">> := Pr, <<"own_key">> := Own, <<"per_tx">> := Tx, <<"per_day">> := D, <<"per_period">> := Pe,
                  <<"last_active">> := Last} = R ->
                    {ok, _} = al_db:query("INSERT INTO agent_ring_agents (account, principal, own_key, per_tx, per_day, per_period, last_active) "
                                          "VALUES ($1, $2, $3, $4, $5, $6, to_timestamp($7 / 1000.0)) ON CONFLICT (account) DO UPDATE SET "
                                          "principal = $2, own_key = $3, per_tx = $4, per_day = $5, per_period = $6, updated_at = now()",
                                          [A, Pr, Own =:= true, int(Tx), int(D), int(Pe), int(Last)]),
                    R;
                Other -> Other
            end
    end.

%% The Ledger's record of an agent is read again from the chain on its next view.
forget(A) -> {ok, _} = al_db:query("UPDATE agent_ring_agents SET per_period = NULL, updated_at = now() WHERE account = $1", [A]), ok.

%% A principal's account moved (al_recovery): each of its agents is registered again under the new address (the
%% registrar's act; its limits start at 0 and the principal signs them again), and the Ledger's record re-read.
follow_principal(PId, NewAccount) ->
    {ok, Rows} = al_db:query("SELECT account FROM participants WHERE owner_id = $1::text::uuid AND type = 'agent' AND account IS NOT NULL", [PId]),
    [begin
         case agent_rec(A) of
             #{<<"own_key">> := Own} ->
                 {ok, _} = al_gateway:post("/v1/agent-ring/agents", #{account => A, principal => NewAccount, own_key => Own =:= true}),
                 forget(A);
             _ -> ok
         end
     end || {A} <- Rows],
    ok.

%% -- Helpers -----------------------------------------------------------------------------

%% What the principal may top up now: the smallest of its ceiling's room, what is above its essential cover, and its
%% balance; and which of them limits it.
room(#{account := A} = P, C) ->
    Balance = max(0, al_recon:balance(A)),
    Cover = case maps:get(energy_role, P, null) of <<"consumer">> -> al_rings:essential_cover(P); _ -> 0 end,
    Above = max(0, Balance - Cover),
    Room = max(0, int(maps:get(<<"ceiling">>, C, <<"0">>)) - int(maps:get(<<"bridged">>, C, <<"0">>))),
    %% C8: while it is restricted (electricity debt from an earlier cycle) the chain refuses every top-up: say so here
    Restricted = maps:get(energy_role, P, null) =:= <<"consumer">> andalso
        case al_gateway:get("/v1/energy/consumers/" ++ binary_to_list(A)) of
            {ok, #{<<"restricted">> := true}} -> true;
            _ -> false
        end,
    H = case Restricted of true -> 0; false -> lists:min([Room, Above, Balance]) end,
    Why = if Restricted -> <<"restricted">>;
             H =:= Room, Room < Above -> <<"ceiling">>;
             H =:= Above, Above < Balance -> <<"essential_first">>;
             H =:= Balance -> <<"balance">>;
             true -> <<"ceiling">>
          end,
    #{ceiling_room => Room, above_essential => Above, topup_headroom => H, topup_reason => Why}.

agents_of(#{participant_id := P}) ->
    {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE owner_id = $1::text::uuid AND type = 'agent' "
                             "ORDER BY created_at", [P]),
    [Ag || {Id} <- Rows, {ok, Ag} <- [al_participant:find(Id)]].

with_agent(P, B, Fun) ->
    case al_participant:find(maps:get(<<"agent_id">>, B, <<>>)) of
        {ok, #{type := <<"agent">>, owner_id := O} = Ag} ->
            case O =:= maps:get(participant_id, P) of
                true -> Fun(Ag);
                false -> {error, 404, <<"not_your_agent">>, <<"this agent is not yours">>}
            end;
        _ -> {error, 404, <<"not_your_agent">>, <<"no such agent">>}
    end.

own_key(#{participant_id := Id}) ->
    {ok, [{K}]} = al_db:query("SELECT COALESCE(own_key, false) FROM participants WHERE participant_id = $1::text::uuid", [Id]),
    K =:= true.

pmap(Fun, Agents) ->
    Self = self(),
    Refs = [{A, spawn_monitor(fun() -> Self ! {pmap, self(), Fun(Ag)} end)} || Ag = #{account := A} <- Agents],
    maps:from_list([receive {pmap, Pid, R} -> erlang:demonitor(Ref, [flush]), {A, R};
                            {'DOWN', Ref, process, Pid, _} -> {A, null}
                    after 30000 -> erlang:demonitor(Ref, [flush]), {A, null} end
                    || {A, {Pid, Ref}} <- Refs]).

%% AT held, from the journal (AgentToken's events, at:<account>).
at_of(A) -> max(0, al_recon:sum_of(<<"at:", A/binary>>)).
%% The chain's light reads: an agent's record; a principal's ceiling and what it has bridged in (none: no Agent Ring).
agent_rec(A) -> case al_gateway:get("/v1/agent-ring/agents/" ++ binary_to_list(A)) of {ok, #{<<"agent">> := R}} -> R; _ -> null end.
%% The principal's ceiling and bridged amount: the record, none (no Agent Ring on this chain), or unavailable.
principal(A) ->
    case al_gateway:get("/v1/agent-ring/principals/" ++ binary_to_list(A)) of
        {ok, M} -> M;
        {error, 503, <<"NO_AGENT_RING">>, _} -> none;
        _ -> unavailable
    end.


acct(#{account := A}) -> A.
amount(N, Min) when is_integer(N), N >= Min -> {ok, N};
amount(B, Min) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N >= Min -> {ok, N}; _ -> error end;
amount(_, _) -> error.
bad_amount() -> {error, 400, <<"bad_amount">>, <<"amount is a positive integer of µ-units">>}.
int(B) when is_binary(B) -> binary_to_integer(B);
int(I) when is_integer(I) -> I.
bin(B) when is_binary(B) -> B;
bin(I) when is_integer(I) -> integer_to_binary(I).
iso(Seconds) -> list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}])).
