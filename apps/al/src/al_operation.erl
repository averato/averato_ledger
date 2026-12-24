%%%-------------------------------------------------------------------
%%% @doc Operations: everything the Ledger asks Averato Chain to do, from the
%%% request to finality (docs/AVERATO_LEDGER_SPEC.md §4.4, §5.3, §9, §10).
%%%   * energy: producers and consumers (admin), meter readings (the meter
%%%     gateway, `service.meters');
%%%   * transfers, settlements and agents' limits: signed at once when the
%%%     gateway holds the payer's key (agents, machines, pools), otherwise
%%%     waiting for the payer's wallet (`awaiting_signature' + the text).
%%% The journal is written only from the chain's own events, when the
%%% transaction is final (`finalize/2'), in one transaction with its event.
%%% @end
%%%-------------------------------------------------------------------
-module(al_operation).

-export([daily_use/1]).
-export([set_line/2, credit_draw/2, credit_repay/2, line_of/1,
         set_producer/2, set_consumer/2, reading/2, transfer/2, settle/2, limits/2,
         sign/3, cancel/2, find/1, outcome/2, open/0, journal_lines/1, start/8, view/1, lost/1, expire_unsigned/1]).

%%--------------------------------------------------------------------
%% Energy (spec §5.3)

set_producer(B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{account := A, participant_id := Id, type := T}) ->
        Cap = maps:get(<<"capacity_w">>, B, null), Meter = maps:get(<<"meter_key">>, B, null),
        Lic = maps:get(<<"licence_ref">>, B, <<>>),
        case {T, is_integer(Cap) andalso Cap > 0, is_account(Meter)} of
            {<<"company">>, true, true} ->
                chain_admin(producer, Id, "/v1/energy/producers",
                            #{account => A, meter => Meter, capacity_w => Cap, licence => Lic}, Caller,
                            fun(Q) -> Q("UPDATE participants SET energy_role = 'producer', meter_key = $2, capacity_w = $3, "
                                        "licence_ref = $4 WHERE participant_id = $1::text::uuid", [Id, Meter, Cap, Lic]) end);
            {<<"company">>, _, _} -> {error, 400, <<"bad_producer">>, <<"capacity_w (watts) and meter_key (ak_...) are needed">>};
            _ -> {error, 400, <<"not_a_company">>, <<"a producer is a licensed company">>}
        end
    end).

set_consumer(B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{account := A, participant_id := Id} = P) ->
        %% a person is a household (C8: never blocked from electricity) unless the body says otherwise
        Household = maps:get(<<"household">>, B, maps:get(type, P, null) =:= <<"person">>),
        with_participant(maps:get(<<"producer_id">>, B, null), fun(#{account := PA, participant_id := PId, energy_role := R}) ->
            Meter = maps:get(<<"meter_key">>, B, null),
            case {R, is_account(Meter)} of
                {<<"producer">>, true} ->
                    chain_admin(consumer, Id, "/v1/energy/consumers", #{account => A, producer => PA, meter => Meter,
                                                                        household => Household =:= true}, Caller,
                                fun(Q) -> Q("UPDATE participants SET energy_role = 'consumer', meter_key = $2, "
                                            "producer_id = $3::text::uuid, trader_id = COALESCE($4::text::uuid, trader_id) "
                                            "WHERE participant_id = $1::text::uuid", [Id, Meter, PId, maps:get(<<"trader_id">>, B, null)]) end);
                {<<"producer">>, false} -> {error, 400, <<"bad_meter">>, <<"meter_key (ak_...) is needed">>};
                _ -> {error, 400, <<"not_a_producer">>, <<"producer_id must be a registered producer">>}
            end
        end)
    end).

chain_admin(Kind, Id, Path, Body, Caller, Update) ->
    case al_gateway:post(Path, Body) of
        {ok, Outcome} ->
            Op = al_util:uuid(),
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, state, caller) "
                            "VALUES ($1::text::uuid, $2, $3::text::uuid, 'submitted', $4)", [Op, atom_to_binary(Kind), Id, Caller]),
                {ok, 1} = Update(Q),
                ok = al_audit:log(Q, Caller, <<"energy.", (atom_to_binary(Kind))/binary>>, Id, null, Body)
            end),
            outcome(Op, Outcome),
            {ok, 200, view(Op)};
        Err -> Err
    end.

%% A meter's signed hourly reading. The reading is kept even if the chain
%% refuses it, so the same (kind, meter, hour) is never sent twice.
reading(B, Caller) ->
    Kind = maps:get(<<"kind">>, B, null),
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{account := A, participant_id := Id, energy_role := R}) ->
        Hour = maps:get(<<"hour">>, B, null), Sig = maps:get(<<"signature">>, B, null),
        Role = case Kind of <<"production">> -> <<"producer">>; <<"consumption">> -> <<"consumer">>; _ -> bad end,
        case {Role, R =:= Role, is_integer(Hour) andalso Hour >= 0, amount(maps:get(<<"amount">>, B, null), 0), is_binary(Sig)} of
            {bad, _, _, _, _} -> {error, 400, <<"bad_kind">>, <<"kind is production or consumption">>};
            {_, false, _, _, _} -> {error, 400, <<"wrong_energy_role">>, <<"this participant is not registered for this kind of reading">>};
            {_, true, true, {ok, Amt}, true} ->
                Op = al_util:uuid(),
                Inserted = al_db:tx(fun(Q) ->
                    {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, amount, state, caller) "
                                "VALUES ($1::text::uuid, 'reading', $2::text::uuid, $3, 'submitted', $4)", [Op, Id, Amt, Caller]),
                    %% An hour is taken only by a reading that was accepted or is on its way. One that was refused
                    %% (a bad meter signature, production not yet reported, …) leaves the hour open: a correctly signed
                    %% reading can still come, and nobody holding the meters token can block an hour with bad ones.
                    {ok, _} = Q("DELETE FROM meter_readings r USING operations o WHERE r.operation_id = o.operation_id "
                                "AND r.kind = $1 AND r.participant_id = $2::text::uuid AND r.hour = $3 AND o.state = 'failed'",
                                [Kind, Id, Hour]),
                    case Q("INSERT INTO meter_readings (kind, participant_id, hour, amount, signature, operation_id) "
                           "VALUES ($1, $2::text::uuid, $3, $4, $5, $6::text::uuid) ON CONFLICT DO NOTHING",
                           [Kind, Id, Hour, Amt, Sig, Op]) of
                        {ok, 1} -> ok;
                        {ok, 0} -> {rollback, duplicate}
                    end
                end),
                case Inserted of
                    duplicate -> {error, 409, <<"already_reported">>, <<"this meter's reading for this hour was already received">>};
                    ok ->
                        case al_gateway:post("/v1/energy/readings", #{kind => Kind, account => A, hour => integer_to_binary(Hour),
                                                                      amount => integer_to_binary(Amt), signature => Sig}) of
                            {ok, Outcome} -> outcome(Op, Outcome), {ok, 200, view(Op)};
                            {error, S, C, D} -> fail(Op, C), {error, S, C, D}
                        end
                end;
            _ -> {error, 400, <<"bad_reading">>, <<"hour (integer, hours since 1970 UTC), amount (µkWh) and signature are needed">>}
        end
    end).

%%--------------------------------------------------------------------
%% Payments, settlements, limits

transfer(B, Caller) ->
    with_participant(maps:get(<<"from">>, B, null), fun(From) ->
        with_participant(maps:get(<<"to">>, B, null), fun(To) ->
            case amount(maps:get(<<"amount">>, B, null), 1) of
                {ok, Amt} ->
                    Gw = fun(Op) -> #{action => transfer, from => acct(From), to => acct(To), amount => integer_to_binary(Amt), ref => Op} end,
                    case maps:get(<<"request_id">>, B, null) of
                        null -> start(transfer, From, To, Amt, maps:get(<<"purpose">>, B, null), Caller, Gw);
                        %% Paying a payment request: its payee and exact amount, held for this payment.
                        Req -> start(transfer, From, To, Amt, maps:get(<<"purpose">>, B, null), Caller, Gw,
                                     fun(Q, Op) -> al_payment_request:claim(Q, Req, {maps:get(participant_id, To), Amt}, Op) end)
                    end;
                error -> bad_amount()
            end
        end)
    end).

%% Settling energy debt. If the consumer's money does not cover the amount and it has an essential credit line with
%% room, the Ledger proposes the split: its money first, the rest from the line (owner's decision C4: the consumer
%% signs the operation, whose text names both amounts). The answer carries from_balance and from_credit.
settle(B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{energy_role := R} = P) ->
        case {R, amount(maps:get(<<"amount">>, B, null), 1)} of
            {<<"consumer">>, {ok, Amt}} ->
                Balance = max(0, al_recon:balance(acct(P))),
                case line_of(P) of
                    unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
                    Line ->
                Room = case Line of
                           #{<<"kind">> := <<"essential">>, <<"limit">> := L, <<"drawn">> := D} -> max(0, int(L) - int(D));
                           _ -> 0
                       end,
                FromCredit = min(Room, max(0, Amt - Balance)),
                FromBalance = Amt - FromCredit,
                Split = fun({ok, S, V}) -> {ok, S, V#{from_balance => integer_to_binary(FromBalance),
                                                      from_credit => integer_to_binary(FromCredit)}};
                           (E) -> E end,
                Split(case FromCredit of
                          0 -> start(settle, P, undefined, Amt, null, Caller,
                                     fun(Op) -> #{action => settle, from => acct(P), amount => integer_to_binary(Amt), ref => Op} end);
                          _ -> start(settle, P, undefined, Amt, null, Caller,
                                     fun(Op) -> #{action => settle_with_credit, from => acct(P),
                                                  from_balance => integer_to_binary(FromBalance),
                                                  from_credit => integer_to_binary(FromCredit), ref => Op} end)
                      end)
                end;
            {<<"consumer">>, error} -> bad_amount();
            _ -> {error, 400, <<"not_a_consumer">>, <<"only a consumer settles energy debt">>}
        end
    end).

%% Open an interest-free credit line or change its limit (admin; TR-033). An essential line (a household's, used only
%% for electricity) may be sized in days of its own consumption (P-118): `days' instead of `limit'.
set_line(B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{participant_id := Id} = P) ->
        Kind = maps:get(<<"kind">>, B, null),
        Limit = case {amount(maps:get(<<"limit">>, B, null), 0), maps:get(<<"days">>, B, null)} of
                    {{ok, L}, _} -> {ok, L};
                    {error, Days} when is_integer(Days), Days > 0, Kind =:= <<"essential">> -> {ok, Days * daily_use(P)};
                    _ -> error
                end,
        %% a firm line is for companies only -- not for a person, a sole trader included (owner, 16 Dec 2026)
        case {lists:member(Kind, [<<"essential">>, <<"firm">>]), Limit} of
            {true, _} when Kind =:= <<"firm">>, map_get(type, P) =/= <<"company">> ->
                {error, 400, <<"firm_line_for_companies">>, <<"a firm credit line is for companies only">>};
            {false, _} -> {error, 400, <<"bad_kind">>, <<"kind is essential or firm">>};
            {true, error} -> {error, 400, <<"bad_limit">>, <<"limit (µAVER) or, for an essential line, days of consumption">>};
            {true, {ok, Lim}} ->
                chain_admin(credit_line, Id, "/v1/credit/lines", #{account => acct(P), kind => Kind, limit => integer_to_binary(Lim)},
                            Caller, fun(_) -> {ok, 1} end)
        end
    end).

%% A firm draws on its line (TR-034: new AVER into its own account), or a member repays (TR-035: its AVER burned).
credit_draw(B, Caller) -> credit_op(credit_draw, B, Caller).
credit_repay(B, Caller) -> credit_op(credit_repay, B, Caller).

credit_op(Action, B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(P) ->
        case amount(maps:get(<<"amount">>, B, null), 1) of
            {ok, Amt} -> start(Action, P, undefined, Amt, null, Caller,
                               fun(Op) -> #{action => Action, from => acct(P), amount => integer_to_binary(Amt), ref => Op} end);
            error -> bad_amount()
        end
    end).

%% The participant's credit line on the chain ({kind, limit, drawn}), or none.
%% The account's credit line from the chain: the line, none, or unavailable (the chain did not answer) -- never
%% "none" for a failed read, or a person would be told they have no line when the chain was only slow.
line_of(#{account := A}) ->
    case al_gateway:get("/v1/accounts/" ++ binary_to_list(A)) of
        {ok, #{<<"line">> := L}} when is_map(L) -> L;
        {ok, _} -> none;
        _ -> unavailable
    end.

%% Average matched consumption per day (µAVER) over the hours actually metered in the last 30 days, for sizing an
%% essential line and saying how many days it covers. Not the 30 days' sum divided by 30: a meter a day old would show
%% a thirtieth of its real use, and a line would seem to cover thirty times longer than it does.
daily_use(#{participant_id := Id, account := A}) ->
    From = (erlang:system_time(second) div 3600) - 30 * 24,
    {ok, [{S, Hours}]} = al_db:query("SELECT COALESCE(sum(j.delta), 0)::text, count(DISTINCT r.hour) FROM meter_readings r "
                                     "JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account = 'energy.debt:' || $2 "
                                     "WHERE r.participant_id = $1::text::uuid AND r.kind = 'consumption' AND r.hour >= $3", [Id, A, From]),
    case Hours of
        0 -> 0;
        _ -> binary_to_integer(S) * 24 div Hours
    end.

limits(B, Caller) ->
    with_participant(maps:get(<<"participant_id">>, B, null), fun(#{owner_id := Owner} = Agent) ->
        Ls = [amount(maps:get(K, B, null), 0) || K <- [<<"per_tx">>, <<"per_day">>, <<"per_period">>]],
        %% ring (OD-10, written exactly so, capitals included): "AVER" (the agent's AVER, the default) or "AVERa" (its
        %% AVERa in the Agent Ring); the earlier "ct" and "at" still read. Anything else is refused, other spellings
        %% included: limits never land on a ring that was not asked for.
        Ring = case maps:get(<<"ring">>, B, <<"AVER">>) of
                   R when R =:= <<"AVERa">>; R =:= <<"at">> -> {ok, at_limits};
                   R when R =:= <<"AVER">>; R =:= <<"ct">> -> {ok, set_limits};
                   _ -> error
               end,
        case {Owner, Ls, Ring} of
            {null, _, _} -> {error, 400, <<"not_limited">>, <<"only agents and machines have limits">>};
            {_, _, error} -> {error, 400, <<"bad_ring">>, <<"ring: AVER or AVERa">>};
            {_, [{ok, Tx}, {ok, Day}, {ok, Per}], {ok, Kind}} ->
                with_participant(Owner, fun(O) ->
                    start(Kind, O, Agent, null, null, Caller,
                          fun(_) -> #{action => Kind, from => acct(O), account => acct(Agent), per_tx => integer_to_binary(Tx),
                                      per_day => integer_to_binary(Day), per_period => integer_to_binary(Per)} end)
                end);
            _ -> {error, 400, <<"bad_limits">>, <<"per_tx, per_day and per_period in µAVER are needed">>}
        end
    end).

%% Records the operation, then asks the gateway: done at once for a key it
%% holds, or prepared for the payer's wallet. Hook(Q, Op) runs in the same
%% database transaction as the record (e.g. a rule's application); an
%% {error, ...} from it stops everything.
start(Kind, P, Counter, Amt, Purpose, Caller, GatewayBody) ->
    start(Kind, P, Counter, Amt, Purpose, Caller, GatewayBody, fun(_, _) -> ok end).

start(Kind, P, Counter, Amt, Purpose, Caller, GatewayBody, Hook) ->
    Op = al_util:uuid(),
    Recorded = al_db:tx(fun(Q) ->
        {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, counterparty_id, amount, purpose, state, caller) "
                    "VALUES ($1::text::uuid, $2, $3::text::uuid, $4::text::uuid, $5, $6, 'submitted', $7)",
                    [Op, atom_to_binary(Kind), maps:get(participant_id, P), id_of(Counter), Amt, Purpose, Caller]),
        case Hook(Q, Op) of
            ok -> ok;
            {error, _, _, _} = E -> {rollback, E}
        end
    end),
    case Recorded of
        ok -> submit(Op, GatewayBody);
        Err -> Err
    end.

submit(Op, GatewayBody) ->
    case al_gateway:post("/v1/operations", GatewayBody(Op)) of
        {ok, #{<<"status">> := <<"awaiting_signature">>, <<"op">> := G, <<"message">> := M} = R} ->
            %% The transaction to check before signing: an own-key account (an agent's) also gets the exact bytes its
            %% key signs; a person's wallet the fee and gas price its text's hash is made of (`auth`).
            Auth = case maps:get(<<"auth">>, R, null) of null -> null; A -> jsx:encode(A) end,
            {ok, 1} = al_db:query("UPDATE operations SET state = 'awaiting_signature', gateway_op = $2, message = $3, "
                                  "sign_bytes = $4, tx = $5, auth = $6, updated_at = now() WHERE operation_id = $1::text::uuid",
                                  [Op, G, M, maps:get(<<"sign_bytes">>, R, null), maps:get(<<"tx">>, R, null), Auth]),
            {ok, 202, view(Op)};
        {ok, #{<<"outcome">> := Outcome}} -> outcome(Op, Outcome), {ok, 200, view(Op)};
        {error, S, C, D} -> fail(Op, C), {error, S, C, D}
    end.

%% The payer's wallet signature (EIP-191 personal_sign of `message').
sign(Op, Sig, Caller) ->
    case find(Op) of
        {ok, #{state := <<"awaiting_signature">>, gateway_op := G} = O} ->
            case may(Caller, O) of
                false -> {error, 403, <<"forbidden">>, <<"not your operation">>};
                true ->
                    case al_gateway:post("/v1/operations/" ++ binary_to_list(G) ++ "/signature", #{signature => Sig}) of
                        {ok, #{<<"status">> := S} = R} when S =:= <<"failed">>; S =:= <<"expired">> ->
                            fail(Op, maps:get(<<"error">>, R, <<"REFUSED_ON_CHAIN">>)), {ok, 200, view(Op)};
                        {ok, #{<<"outcome">> := Outcome}} when is_map(Outcome) -> outcome(Op, Outcome), {ok, 200, view(Op)};
                        {ok, _} -> {ok, 200, view(Op)};
                        Err -> Err
                    end
            end;
        {ok, _} -> {error, 409, <<"not_awaiting_signature">>, <<"this operation is not waiting for a signature">>};
        none -> {error, 404, <<"not_found">>, <<"no such operation">>}
    end.

cancel(Op, Caller) ->
    case find(Op) of
        {ok, #{state := <<"awaiting_signature">>, gateway_op := G} = O} ->
            case may(Caller, O) of
                false -> {error, 403, <<"forbidden">>, <<"not your operation">>};
                true ->
                    _ = al_gateway:post("/v1/operations/" ++ binary_to_list(G) ++ "/cancel", #{}),
                    ok = al_db:tx(fun(Q) ->
                        {ok, 1} = Q("UPDATE operations SET state = 'cancelled', updated_at = now() WHERE operation_id = $1::text::uuid", [Op]),
                        al_payment_request:released(Q, Op)
                    end),
                    {ok, 200, view(Op)}
            end;
        {ok, _} -> {error, 409, <<"not_awaiting_signature">>, <<"only an unsigned operation can be cancelled">>};
        none -> {error, 404, <<"not_found">>, <<"no such operation">>}
    end.

%%--------------------------------------------------------------------
%% Following the chain

%% A gateway outcome (#{hash, status, height, events}) for an operation.
outcome(Op, #{<<"status">> := <<"final">>} = O) -> finalize(Op, O);
outcome(Op, #{<<"status">> := <<"failed">>}) -> fail(Op, <<"REFUSED_ON_CHAIN">>);
outcome(Op, #{<<"hash">> := H} = O) ->
    {ok, _} = al_db:query("UPDATE operations SET tx_hash = $2, height = $3, state = CASE WHEN $3::bigint IS NULL THEN 'submitted' "
                          "ELSE 'included' END, updated_at = now() WHERE operation_id = $1::text::uuid AND state IN ('submitted', 'included')",
                          [Op, H, maps:get(<<"height">>, O, null)]),
    ok;
outcome(_, _) -> ok.

%% Final: the journal from the chain's events, and the event, at once.
finalize(Op, O) ->
    R = finalize1(Op, O),
    %% fraud monitoring (al_risk): after the payment is recorded, never holding it up
    spawn(fun() -> catch al_risk:check(Op) end),
    R.

finalize1(Op, #{<<"hash">> := H} = O) ->
    Events = maps:get(<<"events">>, O, []),
    al_db:tx(fun(Q) ->
        case Q("SELECT kind, state FROM operations WHERE operation_id = $1::text::uuid FOR UPDATE", [Op]) of
            {ok, [{_, <<"final">>}]} -> ok;
            {ok, [{Kind, _}]} ->
                Lines = journal_lines(Events),
                [{ok, 1} = Q("INSERT INTO journal (operation_id, ledger_account, delta) VALUES ($1::text::uuid, $2, $3)", [Op, Acc, D])
                 || {Acc, D} <- Lines],
                {ok, 1} = Q("UPDATE operations SET state = 'final', tx_hash = $2, height = $3, events = $4::text::jsonb, "
                            "updated_at = now() WHERE operation_id = $1::text::uuid", [Op, H, maps:get(<<"height">>, O, null), jsx:encode(Events)]),
                ok = al_payment_request:paid(Q, Op),
                ok = al_agents:on_final(Q, Events),
                ok = al_sessions:on_final(Q, Events),
                ok = al_bulk:on_final(Q, Events),
                ok = al_payment_report:on_final(Q, Op),
                ok = al_recovery:on_final(Q, Kind, Op),
                Accounts = [A || {A, _} <- Lines, binary:match(A, <<"ak_">>) =:= {0, 3}]
                           ++ [A || {<<"energy.debt:", A/binary>>, _} <- Lines]
                           ++ [hd(binary:split(A, <<":">>)) || {<<"averi:", A/binary>>, _} <- Lines],
                _ = al_outbox:emit(Q, event_type(Kind), <<"operation:", Op/binary>>, al_participant:merchant_ids(Accounts), unit_of(Kind),
                                   #{operation_id => Op, kind => Kind, tx_hash => H, lines => [#{account => A, delta => integer_to_binary(D)} || {A, D} <- Lines]}),
                ok
        end
    end).

fail(Op, Code) ->
    al_db:tx(fun(Q) ->
        case Q("UPDATE operations SET state = 'failed', error = $2, updated_at = now() "
               "WHERE operation_id = $1::text::uuid AND state NOT IN ('final', 'failed') RETURNING kind", [Op, Code]) of
            {ok, [{Kind}]} ->
                %% A rule's application is released: the business event may be tried again; so is a payment request.
                {ok, _} = Q("DELETE FROM rule_applications WHERE operation_id = $1::text::uuid", [Op]),
                ok = al_payment_request:released(Q, Op),
                _ = al_outbox:emit(Q, <<"ledger.operation.failed">>, <<"operation:", Op/binary>>, [], unit_of(Kind),
                                   #{operation_id => Op, kind => Kind, code => Code}), ok;
            {ok, []} -> ok
        end
    end).

%% Operations waiting for finality, for al_follower: {Op, TxHash, seconds
%% since it was last updated}.
open() ->
    {ok, Rows} = al_db:query("SELECT operation_id::text, tx_hash, extract(epoch FROM now() - updated_at)::bigint "
                             "FROM operations WHERE state IN ('submitted', 'included') "
                             "AND tx_hash IS NOT NULL ORDER BY created_at LIMIT 200", []),
    Rows.

%% The chain does not know the transaction any more (dropped, e.g. on an
%% abandoned fork): it failed. Nothing to reverse: no journal before final.
lost(Op) -> fail(Op, <<"NOT_ON_CHAIN">>).

%% Operations nobody signed in time (the gateway forgets them after 15
%% minutes) expire; a rule's application is released with them.
expire_unsigned(AfterS) ->
    al_db:tx(fun(Q) ->
        {ok, Rows} = Q("UPDATE operations SET state = 'expired', updated_at = now() WHERE state = 'awaiting_signature' "
                       "AND created_at < now() - make_interval(secs => $1) RETURNING operation_id::text, kind", [AfterS]),
        [begin
             {ok, _} = Q("DELETE FROM rule_applications WHERE operation_id = $1::text::uuid", [Op]),
             ok = al_payment_request:released(Q, Op),
             _ = al_outbox:emit(Q, <<"ledger.operation.expired">>, <<"operation:", Op/binary>>, [], null,
                                #{operation_id => Op, kind => K})
         end || {Op, K} <- Rows],
        length(Rows)
    end).

%% The double entry for each chain event (spec §9.2). Each set sums to zero.
journal_lines(Events) ->
    lists:flatmap(fun(#{<<"contract">> := <<"AgentToken">>, <<"name">> := N, <<"args">> := A}) -> at_lines(N, A);
                     (#{<<"name">> := N, <<"args">> := A}) -> lines(N, A);
                     (_) -> [] end, Events).

%% The Agent Ring's token: its own accounts (at:<account>), apart from AVER's.
at_lines(<<"Mint">>, [T, A | _]) -> [{<<"at:", T/binary>>, int(A)}, {<<"at.issued">>, -int(A)}];
at_lines(<<"Burn">>, [F, A | _]) -> [{<<"at:", F/binary>>, -int(A)}, {<<"at.issued">>, int(A)}];
at_lines(<<"Transfer">>, [F, T, A | _]) -> [{<<"at:", F/binary>>, -int(A)}, {<<"at:", T/binary>>, int(A)}];
at_lines(_, _) -> [].

lines(<<"Mint">>, [P, A | _]) -> [{P, int(A)}, {<<"aver.issued">>, -int(A)}];
lines(<<"Transfer">>, [F, T, A | _]) -> [{F, -int(A)}, {T, int(A)}];
lines(<<"Burn">>, [C, A | _]) -> [{C, -int(A)}, {<<"aver.issued">>, int(A)}];
lines(<<"Delivered">>, [C, _Hour, M]) -> case int(M) of 0 -> []; X -> [{<<"energy.debt:", C/binary>>, X}, {<<"energy.delivered">>, -X}] end;
lines(<<"Settled">>, [C, A]) -> [{<<"energy.debt:", C/binary>>, -int(A)}, {<<"energy.delivered">>, int(A)}];
%% Interest-free credit: part of the energy debt becomes credit debt (the burned part is in the token's Burn event);
%% a firm's draw is credit owed against credit issued; a repayment reverses it.
lines(<<"SettledWithCredit">>, [C, FB, FC]) ->
    [{<<"energy.debt:", C/binary>>, -(int(FB) + int(FC))}, {<<"energy.delivered">>, int(FB)}, {<<"credit:", C/binary>>, int(FC)}];
lines(<<"Drawn">>, [C, A]) -> [{<<"credit:", C/binary>>, int(A)}, {<<"credit.issued">>, -int(A)}];
lines(<<"Repaid">>, [C, A]) -> [{<<"credit:", C/binary>>, -int(A)}, {<<"credit.issued">>, int(A)}];
%% AVERi (AveriToken): its own accounts, never AVER's. Payloads: "project|ref"
%% when issued, "reason|project|ref" when retired.
lines(<<"Issued">>, [I, A, Payload]) ->
    [P | _] = binary:split(Payload, <<"|">>),
    [{<<"averi:", I/binary, ":", P/binary>>, int(A)}, {<<"averi.issued:", P/binary>>, -int(A)}];
lines(<<"Retired">>, [I, A, Payload]) ->
    [_Reason, P | _] = binary:split(Payload, <<"|">>, [global]),
    [{<<"averi:", I/binary, ":", P/binary>>, -int(A)}, {<<"averi.issued:", P/binary>>, int(A)}];
lines(_, _) -> [].

%% Which service's feed also carries an operation's events: readings go to
%% the meter gateway (TechUpgrade, `service.meters'), so it sees what was
%% accepted and what was refused.
unit_of(<<"reading">>) -> <<"meters">>;
unit_of(_) -> null.

event_type(<<"transfer">>) -> <<"ledger.transfer.final">>;
event_type(<<"settle">>) -> <<"ledger.settlement.final">>;
event_type(<<"reading">>) -> <<"ledger.energy.reading.final">>;
event_type(<<"set_limits">>) -> <<"ledger.limits.final">>;
event_type(K) -> <<"ledger.", K/binary, ".final">>.

%%--------------------------------------------------------------------
%% Reading

find(Op) ->
    case catch al_db:query("SELECT operation_id::text, kind, participant_id::text, counterparty_id::text, amount, purpose, state, "
                           "gateway_op, message, tx_hash, height, events::text, error, caller, created_at, updated_at, sign_bytes, tx, auth "
                           "FROM operations WHERE operation_id = $1::text::uuid", [Op]) of
        {ok, [{Id, K, P, Cp, Amt, Pur, St, G, M, H, Ht, Ev, Err, Caller, C, U, SB, Tx, Au}]} ->
            {ok, #{operation_id => Id, kind => K, participant_id => P, counterparty_id => Cp, amount => dec(Amt), purpose => Pur,
                   state => St, gateway_op => G, message => M, tx_hash => H, height => Ht, sign_bytes => SB, tx => Tx,
                   auth => case Au of null -> null; _ -> jsx:decode(Au, [return_maps]) end,
                   events => case Ev of null -> []; _ -> jsx:decode(Ev, [return_maps]) end, error => Err, caller => Caller,
                   created_at => al_util:ts(C), updated_at => al_util:ts(U)}};
        _ -> none
    end.

view(Op) -> {ok, O} = find(Op), maps:without([gateway_op, caller], O).

%%--------------------------------------------------------------------
%% Helpers

%% Who may sign or cancel: the caller who started it, or an admin (checked in al_api).
may({caller, C}, #{caller := C}) -> true;
may({member, _}, _) -> true;                   % a company's member adding its signature (checked by al_api and the gateway)
may(admin, _) -> true;
may(_, _) -> false.

with_participant(Id, Fun) ->
    case is_binary(Id) andalso al_participant:find(Id) of
        {ok, P} -> Fun(P);
        _ -> {error, 404, <<"participant_not_found">>, <<"no such participant">>}
    end.

amount(N, Min) when is_integer(N), N >= Min -> {ok, N};
amount(B, Min) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N >= Min -> {ok, N}; _ -> error end;
amount(_, _) -> error.

bad_amount() -> {error, 400, <<"bad_amount">>, <<"amount is a positive integer of µAVER (1 AVER = 1 000 000)">>}.
is_account(<<"ak_", _/binary>>) -> true;
is_account(_) -> false.
acct(#{account := A}) -> A.
id_of(undefined) -> null;
id_of(#{participant_id := Id}) -> Id.
int(B) when is_binary(B) -> binary_to_integer(B);
int(N) when is_integer(N) -> N.
dec(null) -> null;
dec(N) when is_integer(N) -> integer_to_binary(N);
dec(B) when is_binary(B) -> B.
