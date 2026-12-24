%%%-------------------------------------------------------------------
%%% @doc Bulk payments and payroll (P-3, owner 19 Dec 2026; BulkPay on the chain). A payer pays many payees with two
%%% signatures, whatever their number:
%%%   1. prepare: the batch (each payee and amount), the payer's own transaction;
%%%   2. fund: exactly the batch's total to BulkPay, the payer's own transaction (its limits apply to the total);
%%%   then the Ledger pays it out at once (anyone may): every payee in one transaction, all or none. A batch not yet
%%%   paid out can be cancelled by its payer; a funded one returns its total. No fee; nothing kept.
%%% @end
%%%-------------------------------------------------------------------
-module(al_bulk).
-export([create/3, fund/3, cancel/3, view/2, list/1, on_final/2, sweep/0, items/1, enc/1]).

-define(MAX, 100).

%% The batch, recorded, and its preparation for the payer's wallet. Items: [{participant_id | account, amount}].
create(#{participant_id := PId, account := PA} = P, B, Caller) ->
    case {items(maps:get(<<"items">>, B, null)), purpose(maps:get(<<"purpose">>, B, null))} of
        {{error, Why}, _} -> {error, 400, <<"bad_items">>, Why};
        {_, error} -> {error, 400, <<"bad_purpose">>, <<"purpose: 1 to 120 characters, e.g. \"Wages, December 2026\"">>};
        {{ok, Items}, {ok, Purpose}} ->
            case [I || #{account := A} = I <- Items, A =:= PA] of
                [_ | _] -> {error, 400, <<"pays_itself">>, <<"the payer is among the payees">>};
                [] ->
                    Id = binary:replace(al_util:uuid(), <<"-">>, <<>>, [global]),
                    Total = lists:sum([X || #{amount := X} <- Items]),
                    {ok, 1} = al_db:query("INSERT INTO bulk_batches (batch_id, payer_id, payer_account, purpose, items, total, payroll_run) "
                                          "VALUES ($1, $2::text::uuid, $3, $4, $5::text::jsonb, $6, $7::text::uuid)",
                                          [Id, PId, PA, Purpose, jsx:encode([enc(I) || I <- Items]), Total, maps:get(payroll_run, B, null)]),
                    R = al_operation:start(bulk_prepare, P, undefined, Total, Purpose, Caller,
                                           fun(_) -> #{action => bulk_prepare, from => PA, id => Id,
                                                       items => [#{account => A, amount => integer_to_binary(X)} || #{account := A, amount := X} <- Items]} end, fun(_, _) -> ok end),
                    with_batch(R, Id, prepare_op)
            end
    end.

%% The payer's own transfer of exactly the total; the payout follows when it is final.
fund(#{participant_id := PId} = P, #{<<"batch_id">> := Id}, Caller) ->
    case row(Id) of
        #{payer_id := PId, state := S, fund_op := FO} when (S =:= <<"preparing">> orelse S =:= <<"prepared">>) andalso FO =/= null
                                                           andalso element(1, FO) =:= awaiting ->
            {ok, 202, (al_operation:view(element(2, FO)))#{batch_id => Id}};
        #{payer_id := PId, state := S, total := T, purpose := Pu} when S =:= <<"preparing">>; S =:= <<"prepared">> ->
            R = al_operation:start(bulk_fund, P, undefined, T, Pu, Caller,
                                   fun(_) -> #{action => bulk_fund, from => acct(P), id => Id, amount => integer_to_binary(T)} end, fun(_, _) -> ok end),
            with_batch(R, Id, fund_op);
        #{payer_id := PId, state := S} -> {error, 409, <<"not_fundable">>, <<"this batch is ", S/binary>>};
        _ -> {error, 404, <<"no_batch">>, <<"no such batch">>}
    end.

cancel(#{participant_id := PId} = P, #{<<"batch_id">> := Id}, Caller) ->
    case row(Id) of
        #{payer_id := PId, state := S} when S =/= <<"paid">>, S =/= <<"cancelled">> ->
            al_operation:start(bulk_cancel, P, undefined, null, null, Caller,
                               fun(_) -> #{action => bulk_cancel, from => acct(P), id => Id} end, fun(_, _) -> ok end);
        #{payer_id := PId, state := S} -> {error, 409, <<"not_cancellable">>, <<"this batch is ", S/binary>>};
        _ -> {error, 404, <<"no_batch">>, <<"no such batch">>}
    end.

view(#{participant_id := PId}, Id) ->
    case row(Id) of
        #{payer_id := PId} = R -> {ok, 200, out(R)};
        _ -> {error, 404, <<"no_batch">>, <<"no such batch">>}
    end.

list(#{participant_id := PId}) ->
    {ok, Rows} = al_db:query("SELECT batch_id FROM bulk_batches WHERE payer_id = $1::text::uuid ORDER BY created_at DESC LIMIT 50", [PId]),
    {ok, 200, #{batches => [out(row(Id)) || {Id} <- Rows]}}.

%% The chain's BulkPay events, when an operation becomes final (in its transaction): the batch's state follows them; a
%% funded batch is paid out at once, outside the transaction.
on_final(Q, Events) ->
    lists:foreach(fun(#{<<"contract">> := <<"BulkPay">>, <<"name">> := N, <<"args">> := Args}) -> event(Q, N, Args);
                     (_) -> ok
                  end, Events).

event(Q, <<"Prepared">>, [_, Id | _]) -> set(Q, Id, <<"prepared">>), payroll(Q, Id, prepared);
event(Q, <<"Funded">>, [Payer, Id | _]) -> set(Q, Id, <<"funded">>), spawn(fun() -> timer:sleep(500), payout(Payer, Id) end), ok;
event(Q, <<"Paid">>, [_, Id | _]) -> set(Q, Id, <<"paid">>), payroll(Q, Id, paid);
event(Q, <<"Cancelled">>, [_, Id]) -> set(Q, Id, <<"cancelled">>);
event(_, _, _) -> ok.

%% A batch made from a payroll run (al_payroll) tells it.
payroll(Q, Id, What) ->
    case Q("SELECT payroll_run::text FROM bulk_batches WHERE batch_id = $1", [Id]) of
        {ok, [{Run}]} when Run =/= null -> al_payroll:on_batch(Q, What, Run, Id);
        _ -> ok
    end.

set(Q, Id, S) -> {ok, _} = Q("UPDATE bulk_batches SET state = $2, updated_at = now() WHERE batch_id = $1", [Id, S]), ok.

%% Every funded batch not yet paid out (e.g. the Ledger restarted between funding and payout).
sweep() ->
    {ok, Rows} = al_db:query("SELECT payer_account, batch_id FROM bulk_batches WHERE state = 'funded' AND updated_at < now() - interval '1 minute'", []),
    [payout(A, Id) || {A, Id} <- Rows],
    length(Rows).

payout(PayerAccount, Id) ->
    case al_gateway:post("/v1/bulk/pay", #{payer => PayerAccount, id => Id}) of
        {ok, Outcome} ->
            Op = al_util:uuid(),
            #{payer_id := PId, total := T, purpose := Pu} = row(Id),
            {ok, 1} = al_db:query("INSERT INTO operations (operation_id, kind, participant_id, amount, purpose, state, caller) "
                                  "VALUES ($1::text::uuid, 'bulk_payout', $2::text::uuid, $3, $4, 'submitted', 'system:bulk')",
                                  [Op, PId, T, Pu]),
            {ok, _} = al_db:query("UPDATE bulk_batches SET payout_op = $2::text::uuid WHERE batch_id = $1", [Id, Op]),
            al_operation:outcome(Op, Outcome);
        _ -> ok                                                   % refused (e.g. a payee no longer allowed): the payer may cancel
    end.

%% -- helpers ---------------------------------------------------------------------------------------------------------

with_batch({ok, S, V}, Id, Col) ->
    case maps:get(operation_id, V, maps:get(<<"operation_id">>, V, null)) of
        null -> ok;
        Op -> {ok, _} = al_db:query("UPDATE bulk_batches SET " ++ atom_to_list(Col) ++ " = $2::text::uuid WHERE batch_id = $1", [Id, Op])
    end,
    {ok, S, V#{batch_id => Id}};
with_batch(E, _, _) -> E.

items(L) when is_list(L), L =/= [], length(L) =< ?MAX ->
    Parsed = [item(I) || I <- L],
    case [W || {error, W} <- Parsed] of
        [W | _] -> {error, W};
        [] ->
            Is = [I || {ok, I} <- Parsed],
            As = [A || #{account := A} <- Is],
            case length(lists:usort(As)) =:= length(As) of
                true -> {ok, Is};
                false -> {error, <<"each payee once">>}
            end
    end;
items(_) -> {error, <<"items: 1 to 100 payees, each {participant_id or account, amount in µAVER}">>}.

item(#{<<"amount">> := Amt} = I) ->
    case {amount(Amt), who(I)} of
        {error, _} -> {error, <<"amount: whole µAVER above 0">>};
        {_, none} -> {error, <<"a payee is neither a participant nor an account">>};
        {{ok, X}, {Id, A}} -> {ok, #{participant_id => Id, account => A, amount => X}}
    end;
item(_) -> {error, <<"each item needs an amount">>}.

who(#{<<"participant_id">> := Id}) when is_binary(Id) ->
    case al_participant:find(Id) of {ok, #{account := A}} when is_binary(A) -> {Id, A}; _ -> none end;
who(#{<<"account">> := <<"ak_", _/binary>> = A}) ->
    case al_participant:by_account(A) of {ok, #{participant_id := Id}} -> {Id, A}; none -> {null, A} end;
who(_) -> none.

purpose(P) when is_binary(P) -> case string:length(string:trim(P)) of N when N >= 1, N =< 120 -> {ok, string:trim(P)}; _ -> error end;
purpose(_) -> error.

amount(N) when is_integer(N), N > 0 -> {ok, N};
amount(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N > 0 -> {ok, N}; _ -> error end;
amount(_) -> error.

row(Id) ->
    case al_db:query("SELECT batch_id, payer_id::text, payer_account, purpose, items::text, total::text, state, prepare_op::text, "
                     "fund_op::text, payout_op::text, created_at FROM bulk_batches WHERE batch_id = $1", [Id]) of
        {ok, [{B, PId, PA, Pu, Is, T, S, PO, FO, OO, At}]} ->
            #{batch_id => B, payer_id => PId, payer_account => PA, purpose => Pu, items => jsx:decode(Is, [return_maps]),
              total => binary_to_integer(T), state => S, prepare_op => PO, fund_op => fund_op(FO), payout_op => OO, created_at => At};
        _ -> none
    end.

fund_op(null) -> null;
fund_op(Op) ->
    case al_db:query("SELECT state FROM operations WHERE operation_id = $1::text::uuid", [Op]) of
        {ok, [{<<"awaiting_signature">>}]} -> {awaiting, Op};
        _ -> {done, Op}
    end.

out(R) -> (maps:without([payer_id, created_at], R))#{fund_op => case maps:get(fund_op, R) of null -> null; {_, Op} -> Op end, total => integer_to_binary(maps:get(total, R)), payees => length(maps:get(items, R)),
                                                       created_at => al_util:ts(maps:get(created_at, R))}.
enc(#{participant_id := Id, account := A, amount := X}) -> #{participant_id => Id, account => A, amount => integer_to_binary(X)}.
acct(#{account := A}) -> A.
