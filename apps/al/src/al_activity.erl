%%%-------------------------------------------------------------------
%%% @doc A participant's activity (docs/AVERATO_TRANSACTIONS_INTERFACE.md
%%% §2, §6): every operation where it pays, receives or is the subject, in
%%% any state, newest first -- what moved, what is still open, what went
%%% wrong, and what the viewer can do now. Final amounts come from the
%%% journal (exact); open ones from the operation. Everyone appears by
%%% full name, persons too (D25: transparency in Averato City).
%%% @end
%%%-------------------------------------------------------------------
-module(al_activity).

-export([list/3, explain/1, title/5, counterparty/2]).

-define(LIMIT, 50).

%% Filters (all optional): from, to (ISO dates), kind, state, q, before
%% (an item's `at', for the next page), limit. CanAct: may the viewer sign
%% or cancel this participant's operations.
list(#{participant_id := P, account := A}, F, CanAct) ->
    Limit = min(max(maps:get(limit, F, ?LIMIT), 1), 200),
    {ok, Rows} = al_db:query(
        "SELECT o.operation_id::text, o.kind, o.participant_id::text, o.counterparty_id::text, o.amount::text, o.purpose, o.state, "
        "  o.tx_hash, o.height, o.error, o.rule_id, o.message, o.created_at, "
        "  (SELECT COALESCE(sum(j.delta), 0)::text FROM journal j WHERE j.operation_id = o.operation_id AND j.ledger_account = $2), "
        "  (SELECT COALESCE(sum(j.delta), 0)::text FROM journal j WHERE j.operation_id = o.operation_id AND j.ledger_account = 'energy.debt:' || $2), "
        "  (SELECT string_agg(substring(j.ledger_account FROM length('averi:' || $2 || ':') + 1) || '=' || j.delta::text, ',') "
        "     FROM journal j WHERE j.operation_id = o.operation_id AND j.ledger_account LIKE 'averi:' || $2 || ':%'), "
        "  EXISTS (SELECT 1 FROM journal j WHERE j.operation_id = o.operation_id AND j.ledger_account = $2 AND j.delta > 0 "
        "          AND o.kind = 'reading') "
        "FROM operations o "
        "WHERE (o.participant_id = $1::text::uuid OR o.counterparty_id = $1::text::uuid "
        "       OR o.operation_id IN (SELECT operation_id FROM journal WHERE ledger_account = $2)) "
        "  AND ($3::text IS NULL OR o.created_at >= $3::text::date) "
        "  AND ($4::text IS NULL OR o.created_at < $4::text::date + 1) "
        "  AND ($5::text IS NULL OR o.kind = $5) AND ($6::text IS NULL OR o.state = $6) "
        "  AND ($7::text IS NULL OR o.purpose ILIKE '%' || $7 || '%' OR o.rule_id ILIKE '%' || $7 || '%') "
        "  AND ($8::text IS NULL OR o.created_at < $8::text::timestamptz) "
        "ORDER BY (o.state IN ('awaiting_signature', 'submitted', 'included')) DESC, o.created_at DESC LIMIT $9",
        [P, A, opt(F, from), opt(F, to), opt(F, kind), opt(F, state), opt(F, q), opt(F, before), Limit]),
    Items = [item(P, R, CanAct) || R <- Rows],
    #{items => Items, next_before => case length(Items) of Limit -> maps:get(at, lists:last(Items)); _ -> null end}.

item(P, {Op, Kind, Payer, Payee, Amt, Purpose, St, Tx, H, Err, Rule, _Msg, At, Mine, Debt, Averi, Minted}, CanAct) ->
    Final = St =:= <<"final">>,
    Role = if Payer =:= P -> payer; Payee =:= P -> payee; true -> other end,
    %% Final: what the journal says moved on this participant's account.
    Delta = case Final of
                true -> binary_to_integer(Mine);
                false -> open_delta(Kind, Role, Amt)
            end,
    Other = case Role of payer -> Payee; payee -> Payer; other -> Payer end,
    AveriLines = averi(Averi),
    {Amount, Unit} = case Kind of
        <<"averi_", _/binary>> when AveriLines =/= null -> {lists:sum([binary_to_integer(D) || #{amount := D} <- AveriLines]), <<"AVERi">>};
        <<"averi_", _/binary>> -> {case Amt of null -> 0; _ -> binary_to_integer(Amt) * case Kind of <<"averi_retire">> -> -1; _ -> 1 end end, <<"AVERi">>};
        _ -> {Delta, <<"AVER">>}
    end,
    #{operation_id => Op, at => al_util:ts(At), kind => Kind,
      title => title(Kind, Role, Delta, Minted, Rule),
      amount => integer_to_binary(Amount), unit => Unit,
      energy_debt_change => case binary_to_integer(Debt) of 0 -> null; D -> integer_to_binary(D) end,
      averi => AveriLines,
      counterparty => counterparty(Other, P),
      purpose => Purpose, rule_id => Rule, state => St, error => Err,
      explanation => case {Err, St} of {null, <<"expired">>} -> explain(St); {null, <<"cancelled">>} -> <<"Cancelled; nothing moved.">>; _ -> explain(Err) end,
      tx_hash => Tx, height => H,
      actions => [sign || St =:= <<"awaiting_signature">>, CanAct, Role =:= payer orelse Kind =/= <<"transfer">>]
                 ++ [cancel || St =:= <<"awaiting_signature">>, CanAct]
                 ++ [verify || Tx =/= null]
                 ++ [receipt || Final]}.

%% Before finality: the operation's own amount, signed by the side.
open_delta(K, payer, A) when A =/= null, (K =:= <<"transfer">> orelse K =:= <<"credit">> orelse K =:= <<"charge">> orelse K =:= <<"settle">>
                                          orelse K =:= <<"sell">> orelse K =:= <<"exchange_delivery">>) ->
    -binary_to_integer(A);
open_delta(K, payee, A) when A =/= null, (K =:= <<"transfer">> orelse K =:= <<"credit">> orelse K =:= <<"charge">> orelse K =:= <<"exchange_delivery">>) ->
    binary_to_integer(A);
open_delta(_, _, _) -> 0.

title(<<"transfer">>, payer, _, _, _) -> <<"You paid">>;
title(<<"transfer">>, payee, _, _, _) -> <<"You received">>;
title(<<"credit">>, payee, _, _, R) -> <<"Reward: ", (nn(R))/binary>>;
title(<<"credit">>, _, _, _, R) -> <<"Paid out from this pool: ", (nn(R))/binary>>;
title(<<"charge">>, payer, _, _, R) -> <<"Charge: ", (nn(R))/binary>>;
title(<<"charge">>, _, _, _, R) -> <<"Charge received: ", (nn(R))/binary>>;
title(<<"settle">>, _, _, _, _) -> <<"Energy settled">>;
%% Automatic bill settlement (P-2): settled by the Ledger within the person's own instruction; the instructions themselves
title(<<"autosettle">>, _, _, _, _) -> <<"Bill settled automatically">>;
title(<<"bulk_prepare">>, _, _, _, _) -> <<"Bulk payment prepared">>;
title(<<"bulk_fund">>, _, _, _, _) -> <<"Bulk payment funded">>;
title(<<"bulk_cancel">>, _, _, _, _) -> <<"Bulk payment cancelled">>;
title(<<"bulk_payout">>, payee, _, _, _) -> <<"You received a bulk payment">>;
title(<<"bulk_payout">>, _, _, _, _) -> <<"Bulk payment paid out">>;
title(<<"autosettle_set">>, _, _, _, _) -> <<"Automatic bill settlement: your instruction">>;
title(<<"autosettle_line">>, _, _, _, _) -> <<"Automatic bill settlement: use of your credit line">>;
title(<<"sell">>, payer, _, _, _) -> <<"You sold AVER back (held in escrow)">>;
title(<<"sell">>, _, _, _, _) -> <<"AVER offered to you (held in escrow)">>;
title(<<"escrow_release">>, payer, _, _, _) -> <<"Sale completed: AVER released to the producer">>;
title(<<"escrow_release">>, _, _, _, _) -> <<"You received AVER you bought back">>;
title(<<"escrow_refund">>, payer, _, _, _) -> <<"Sale declined: AVER returned">>;
title(<<"escrow_refund">>, _, _, _, _) -> <<"Sale cancelled: AVER returned to you">>;
title(<<"exchange_delivery">>, payee, _, _, _) -> <<"You bought AVER">>;
title(<<"exchange_delivery">>, _, _, _, _) -> <<"AVER sold from the sales account">>;
title(<<"reading">>, _, _, true, _) -> <<"Energy you delivered (AVER created)">>;
title(<<"reading">>, _, _, _, _) -> <<"Meter reading">>;
title(<<"set_limits">>, _, _, _, _) -> <<"Agent's limits set">>;
title(<<"producer">>, _, _, _, _) -> <<"Registered as an energy producer">>;
title(<<"consumer">>, _, _, _, _) -> <<"Registered as an energy consumer">>;
title(<<"averi_issue">>, _, _, _, _) -> <<"AVERi issued">>;
title(<<"averi_retire">>, _, _, _, _) -> <<"AVERi retired (shares entered or refund)">>;
title(<<"averi_investor">>, _, _, _, _) -> <<"Verified as an investor">>;
title(<<"averi_project">>, _, _, _, _) -> <<"Investment project registered">>;
title(<<"recovery_contacts">>, _, _, _, _) -> <<"Trusted contacts for recovery set">>;
title(<<"recovery_cancel">>, _, _, _, _) -> <<"Recovery of your account cancelled">>;
title(<<"key_change">>, _, _, _, _) -> <<"Your account's wallet changed">>;
title(<<"firm_keys">>, _, _, _, _) -> <<"The company's signers changed">>;
title(<<"correction">>, _, D, _, _) when D > 0 -> <<"Correction: AVER returned to you">>;
title(<<"correction">>, _, _, _, _) -> <<"Correction of the Ledger's record">>;
title(K, _, _, _, _) -> K.

%% The other side, by its full name (D25).
counterparty(null, _) -> null;
counterparty(Id, Id) -> null;
counterparty(Id, _) ->
    case al_participant:find(Id) of
        {ok, #{type := T} = P} -> #{participant_id => Id, name => al_participant:name_of(P), type => T};
        none -> null
    end.

averi(null) -> null;
averi(Agg) ->
    [#{project_id => P, amount => D} || Pair <- binary:split(Agg, <<",">>, [global]), [P, D] <- [binary:split(Pair, <<"=">>)]].

%% What an error code means, in plain words.
explain(null) -> null;
explain(<<"INSUFFICIENT_BALANCE">>) -> <<"Not enough AVER on the account.">>;
explain(<<"OVER_LIMIT_PER_TRANSFER">>) -> <<"Above the agent's limit for one payment.">>;
explain(<<"OVER_LIMIT_PER_DAY">>) -> <<"Above the agent's daily limit.">>;
explain(<<"OVER_LIMIT_PER_PERIOD">>) -> <<"Above the agent's limit for the period.">>;
explain(<<"OVER_DEBT">>) -> <<"More than the energy owed.">>;
explain(<<"RECIPIENT_NOT_ALLOWED">>) -> <<"The receiver is not registered for AVER.">>;
explain(<<"SENDER_NOT_ALLOWED">>) -> <<"This account may not send AVER.">>;
explain(<<"REFUSED_ON_CHAIN">>) -> <<"Refused by Averato Chain, e.g. not signed by the account's own wallet.">>;
explain(<<"NOT_ON_CHAIN">>) -> <<"Lost: Averato Chain never confirmed it. Nothing moved.">>;
explain(<<"BAD_METER_SIGNATURE">>) -> <<"The reading was not signed by the registered meter.">>;
explain(<<"UNSETTLED_DEBT">>) -> <<"Not counted: energy from an earlier period is still unsettled.">>;
explain(<<"PAUSED">>) -> <<"AVER was paused by Averato at that moment.">>;
explain(<<"expired">>) -> <<"Not signed in time; nothing moved.">>;
explain(C) -> iolist_to_binary(["Refused: ", string:lowercase(binary:replace(C, <<"_">>, <<" ">>, [global]))]).

opt(F, K) -> case maps:get(K, F, undefined) of undefined -> null; <<>> -> null; V -> V end.
nn(null) -> <<"rule">>;
nn(B) -> B.
