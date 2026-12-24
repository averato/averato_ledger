%%%-------------------------------------------------------------------
%%% @doc Reconciliation (spec §11.2): the journal against the chain.
%%%   * the AVER in existence: -journal(aver.issued) against the token's
%%%     total supply, and against EnergyMint's minted - settled;
%%%   * open energy debt: the journal against each consumer's debt;
%%%   * every participant's final balance against its balance on the chain.
%%% Participants with operations still in flight are listed, not compared.
%%% A difference raises ledger.reconciliation.failed; nothing is corrected
%%% automatically.
%%% @end
%%%-------------------------------------------------------------------
-module(al_recon).

-export([run/1, issued/0, balance/1, debt/1, sum_of/1, correct/3]).

run(Caller) ->
    {ok, Chain} = al_gateway:get("/v1/chain"),
    Issued = issued(),
    Supply = binary_to_integer(maps:get(<<"supply">>, Chain)),
    {ok, Busy} = al_db:query("SELECT DISTINCT p.account FROM operations o JOIN participants p "
                             "ON p.participant_id IN (o.participant_id, o.counterparty_id) "
                             "WHERE o.state IN ('awaiting_signature', 'submitted', 'included')", []),
    InFlight = [A || {A} <- Busy],
    {ok, Ps} = al_db:query("SELECT account, energy_role FROM participants ORDER BY created_at", []),
    Diffs = [#{what => supply, ledger => integer_to_binary(Issued), chain => integer_to_binary(Supply)} || InFlight =:= [], Issued =/= Supply]
         ++ [#{what => invariant, chain => Chain} || not maps:get(<<"invariant_ok">>, Chain, false)]
         ++ lists:flatmap(fun({A, Role}) -> compare(A, Role) end, [P || {A, _} = P <- Ps, not lists:member(A, InFlight)])
         ++ [#{what => averi, detail => R} || InFlight =:= [], R <- [al_averi:reconcile()], not maps:get(ok, R)],
    Ok = Diffs =:= [],
    Height = maps:get(<<"height">>, Chain, null),
    al_db:tx(fun(Q) ->
        {ok, [{Id}]} = Q("INSERT INTO reconciliations (ok, height, differences) VALUES ($1, $2, $3::text::jsonb) RETURNING reconciliation_id",
                         [Ok, Height, jsx:encode(Diffs)]),
        Ok orelse al_outbox:emit(Q, <<"ledger.reconciliation.failed">>, <<"reconciliation:", (integer_to_binary(Id))/binary>>, [], <<"monitoring">>,
                                 #{reconciliation_id => Id, differences => Diffs}),
        ok = al_audit:log(Q, Caller, <<"reconciliation.run">>, integer_to_binary(Id), null, #{ok => Ok}),
        #{reconciliation_id => Id, ok => Ok, height => Height, issued => integer_to_binary(Issued), supply => integer_to_binary(Supply),
          in_flight => InFlight, differences => Diffs}
    end).

compare(A, Role) ->
    {ok, C} = al_gateway:get("/v1/accounts/" ++ binary_to_list(A) ++ "/balances"),
    Bal = binary_to_integer(maps:get(<<"balance">>, C)),
    Mine = balance(A),
    [#{what => balance, account => A, ledger => integer_to_binary(Mine), chain => integer_to_binary(Bal)} || Mine =/= Bal]
    %% the Agent Ring: AT held, against the journal (at:<account>)
    ++ case maps:get(<<"at">>, C, null) of
           null -> [];
           AtB -> AtMine = sum(<<"at:", A/binary>>),
                  [#{what => at_balance, account => A, ledger => integer_to_binary(AtMine), chain => AtB}
                   || AtMine =/= binary_to_integer(AtB)]
       end
    ++ case {Role, maps:get(<<"consumer">>, C, null)} of
           {<<"consumer">>, #{<<"debt">> := D}} ->
               Debt = debt(A), ChainDebt = binary_to_integer(D),
               [#{what => debt, account => A, ledger => integer_to_binary(Debt), chain => D} || Debt =/= ChainDebt];
           _ -> []
       end.

%% A correction (admin only, audited): journal lines for what happened on the chain without the Ledger (e.g. a
%% contract replaced and its holdings returned to their owners by the new token, or a test made straight on the chain).
%% The lines sum to zero, and every participant's account they touch must then equal the chain exactly; otherwise
%% nothing is written. It never moves AVER; it only makes the Ledger's record say what the chain already says.
correct(Reason, Lines0, Caller) when is_binary(Reason), byte_size(Reason) >= 10, is_list(Lines0), Lines0 =/= [] ->
    Lines = [{A, D} || #{<<"account">> := A, <<"delta">> := D0} <- Lines0, is_binary(A), D <- [to_int(D0)], is_integer(D), D =/= 0],
    Participants = [A || {A, _} <- Lines, al_participant:by_account(A) =/= none],
    Check = [begin
                 {ok, C} = al_gateway:get("/v1/accounts/" ++ binary_to_list(A) ++ "/balances"),
                 Chain = binary_to_integer(maps:get(<<"balance">>, C)),
                 After = balance(A) + lists:sum([D || {X, D} <- Lines, X =:= A]),
                 {A, After, Chain}
             end || A <- lists:usort(Participants)],
    case {length(Lines) =:= length(Lines0), lists:sum([D || {_, D} <- Lines]), [X || {_, After, Chain} = X <- Check, After =/= Chain]} of
        {false, _, _} -> {error, 400, <<"bad_lines">>, <<"lines: [{account, delta}], each delta a non-zero integer">>};
        {_, S, _} when S =/= 0 -> {error, 400, <<"not_balanced">>, <<"the lines must sum to zero">>};
        {_, 0, [_ | _] = Off} ->
            {error, 409, <<"not_matching_chain">>,
             iolist_to_binary([[A, ": would be ", integer_to_binary(After), ", chain ", integer_to_binary(Chain), "; "] || {A, After, Chain} <- Off])};
        {_, 0, []} ->
            Op = al_util:uuid(),
            %% shown in the history of the first participant it touches (the others see it through their own lines)
            {ok, [{Admin}]} = case Participants of
                                  [First | _] -> al_db:query("SELECT participant_id::text FROM participants WHERE account = $1", [First]);
                                  [] -> al_db:query("SELECT participant_id::text FROM participants ORDER BY created_at LIMIT 1", [])
                              end,
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, purpose, state, caller) "
                            "VALUES ($1::text::uuid, 'correction', $2::text::uuid, $3, 'final', $4)", [Op, Admin, Reason, Caller]),
                [{ok, 1} = Q("INSERT INTO journal (operation_id, ledger_account, delta) VALUES ($1::text::uuid, $2, $3)", [Op, A, D]) || {A, D} <- Lines],
                ok = al_audit:log(Q, Caller, <<"ledger.correction">>, Op, null, #{reason => Reason, lines => [#{account => A, delta => D} || {A, D} <- Lines]}),
                {ok, 201, #{operation_id => Op, lines => length(Lines), checked => [#{account => A, balance => integer_to_binary(B)} || {A, B, _} <- Check]}}
            end)
    end;
correct(_, _, _) -> {error, 400, <<"bad_correction">>, <<"reason (at least 10 characters) and lines">>}.

to_int(N) when is_integer(N) -> N;
to_int(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N) -> N; _ -> bad end;
to_int(_) -> bad.

issued() -> -sum(<<"aver.issued">>).
balance(A) -> sum(A).
debt(A) -> sum(<<"energy.debt:", A/binary>>).
sum_of(Account) -> sum(Account).

sum(Acc) ->
    {ok, [{S}]} = al_db:query("SELECT COALESCE(sum(delta), 0)::text FROM journal WHERE ledger_account = $1", [Acc]),
    binary_to_integer(S).
