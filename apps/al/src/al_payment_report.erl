%%%-------------------------------------------------------------------
%%% @doc A payer's report of a payment gone wrong (P-7, owner 20 Dec 2026): sent by mistake, a fraud, or paid but not
%%% received. Transfers are final; nobody can take AVER back from the receiver. The report tells the receiver
%%% (ledger.payment.reported) and lets it return the payment with one signed transfer linked to the report; or decline.
%%% A fraud report also flags the receiver for review (al_risk). The platform's reviewers see every report and close
%%% it with a note.
%%% @end
%%%-------------------------------------------------------------------
-module(al_payment_report).
-export([create/3, list/1, return/3, decline/3, on_final/2, admin_list/1, close/3]).

-define(REASONS, [<<"mistake">>, <<"fraud">>, <<"not_received">>]).

create(#{participant_id := Me}, B, _Caller) ->
    Reason = maps:get(<<"reason">>, B, null),
    Msg = case maps:get(<<"message">>, B, null) of M when is_binary(M), byte_size(M) =< 500 -> M; _ -> null end,
    case {lists:member(Reason, ?REASONS), op(maps:get(<<"operation_id">>, B, null))} of
        {false, _} -> {error, 400, <<"bad_reason">>, <<"reason: mistake, fraud or not_received">>};
        {_, {<<"transfer">>, <<"final">>, Me, Payee, Amt}} when Payee =/= null ->
            Id = al_util:uuid(), Op = maps:get(<<"operation_id">>, B),
            R = al_db:tx(fun(Q) ->
                case Q("INSERT INTO payment_reports (report_id, operation_id, payer_id, payee_id, amount, reason, message) "
                       "VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, $4::text::uuid, $5, $6, $7) ON CONFLICT (operation_id) DO NOTHING",
                       [Id, Op, Me, Payee, Amt, Reason, Msg]) of
                    {ok, 1} ->
                        {ok, P} = al_participant:find(Payee),
                        _ = al_outbox:emit(Q, <<"ledger.payment.reported">>, <<"report:", Id/binary>>,
                                           [X || X <- [maps:get(merchant_id, P, null)], X =/= null], <<"payments">>,
                                           #{report_id => Id, operation_id => Op, payee_id => Payee, amount => Amt, reason => Reason}),
                        ok;
                    {ok, 0} -> {error, 409, <<"already_reported">>, <<"this payment is already reported">>}
                end
            end),
            case R of
                ok ->
                    case Reason of
                        <<"fraud">> -> {ok, _} = al_db:query("INSERT INTO risk_flags (rule, participant_id, operation_id, detail) VALUES "
                                                             "('reported_fraud', $1::text::uuid, $2::text::uuid, $3::text::jsonb)",
                                                             [Payee, Op, jsx:encode(#{report_id => Id})]);
                        _ -> ok
                    end,
                    {ok, 201, view(Id)};
                E -> E
            end;
        {_, {<<"transfer">>, <<"final">>, _, _, _}} -> {error, 403, <<"not_your_payment">>, <<"only its payer reports a payment">>};
        {_, none} -> {error, 404, <<"no_payment">>, <<"no such payment">>};
        _ -> {error, 409, <<"not_reportable">>, <<"only a final payment to another participant is reported">>}
    end.

%% Reports where I paid or was paid.
list(#{participant_id := Me}) ->
    {ok, Rows} = al_db:query("SELECT report_id::text FROM payment_reports WHERE payer_id = $1::text::uuid OR payee_id = $1::text::uuid "
                             "ORDER BY created_at DESC LIMIT 100", [Me]),
    {ok, 200, #{reports => [view(Id) || {Id} <- Rows]}}.

%% The receiver returns the payment: a transfer back of the same amount, signed by its own wallet.
return(#{participant_id := Me} = P, #{<<"report_id">> := Id}, Caller) ->
    case row(Id) of
        #{payee_id := Me, state := <<"open">>, payer_id := Payer, amount := Amt, return_op := null} ->
            case al_operation:transfer(#{<<"from">> => Me, <<"to">> => Payer, <<"amount">> => Amt,
                                         <<"purpose">> => <<"Return of a reported payment">>}, Caller) of
                {ok, S, #{operation_id := Op} = V} ->
                    {ok, _} = al_db:query("UPDATE payment_reports SET return_op = $2::text::uuid, updated_at = now() WHERE report_id = $1::text::uuid", [Id, Op]),
                    {ok, S, V#{report_id => Id}};
                Err -> Err
            end;
        #{payee_id := Me, return_op := R} when R =/= null ->
            case al_operation:find(R) of
                {ok, #{state := <<"awaiting_signature">>}} -> {ok, 202, (al_operation:view(R))#{report_id => Id}};
                _ -> {error, 409, <<"not_open">>, <<"this report is no longer open">>}
            end;
        #{payee_id := Me} -> {error, 409, <<"not_open">>, <<"this report is no longer open">>};
        _ -> _ = P, {error, 404, <<"no_report">>, <<"no such report">>}
    end.

decline(#{participant_id := Me}, #{<<"report_id">> := Id} = B, _Caller) ->
    Note = case maps:get(<<"message">>, B, null) of M when is_binary(M), byte_size(M) =< 500 -> M; _ -> null end,
    case al_db:query("UPDATE payment_reports SET state = 'declined', note = $3, updated_at = now() WHERE report_id = $1::text::uuid "
                     "AND payee_id = $2::text::uuid AND state = 'open'", [Id, Me, Note]) of
        {ok, 1} -> {ok, 200, view(Id)};
        _ -> {error, 404, <<"no_open_report">>, <<"no such open report">>}
    end.

%% A return transfer became final: the report is returned.
on_final(Q, Op) ->
    {ok, _} = Q("UPDATE payment_reports SET state = 'returned', updated_at = now() WHERE return_op = $1::text::uuid AND state = 'open'", [Op]),
    ok.

admin_list(State) ->
    {ok, Rows} = al_db:query("SELECT report_id::text FROM payment_reports WHERE ($1::text IS NULL OR state = $1) "
                             "ORDER BY (state = 'open') DESC, created_at DESC LIMIT 200", [State]),
    {ok, 200, #{reports => [view(Id) || {Id} <- Rows]}}.

close(Id, B, Caller) ->
    case maps:get(<<"note">>, B, null) of
        N when is_binary(N), N =/= <<>> ->
            al_db:tx(fun(Q) ->
                case Q("UPDATE payment_reports SET state = 'closed', note = $2, updated_at = now() WHERE report_id = $1::text::uuid "
                       "AND state <> 'closed'", [Id, N]) of
                    {ok, 1} -> ok = al_audit:log(Q, Caller, <<"payment_report.close">>, Id, null, #{note => N}), {ok, 200, #{report_id => Id, state => <<"closed">>}};
                    _ -> {error, 404, <<"no_report">>, <<"no such report, or already closed">>}
                end
            end);
        _ -> {error, 400, <<"note_required">>, <<"note: what was found and done">>}
    end.

%% -- helpers ---------------------------------------------------------------------------------------------------------

op(Id) when is_binary(Id) ->
    case catch al_db:query("SELECT kind, state, participant_id::text, counterparty_id::text, amount::text FROM operations "
                           "WHERE operation_id = $1::text::uuid", [Id]) of
        {ok, [{K, S, P, C, A}]} -> {K, S, P, C, A};
        _ -> none
    end;
op(_) -> none.

row(Id) ->
    case catch al_db:query("SELECT payer_id::text, payee_id::text, amount::text, state, return_op::text FROM payment_reports "
                           "WHERE report_id = $1::text::uuid", [Id]) of
        {ok, [{Pa, Pe, A, S, R}]} -> #{payer_id => Pa, payee_id => Pe, amount => A, state => S, return_op => R};
        _ -> none
    end.

view(Id) ->
    {ok, [{Op, Pa, Pe, A, R, M, S, Ret, N, At}]} =
        al_db:query("SELECT operation_id::text, payer_id::text, payee_id::text, amount::text, reason, message, state, return_op::text, note, created_at "
                    "FROM payment_reports WHERE report_id = $1::text::uuid", [Id]),
    #{report_id => Id, operation_id => Op, payer => al_risk_who(Pa), payee => al_risk_who(Pe), amount => A, reason => R, message => M,
      state => S, return_operation_id => Ret, note => N, created_at => al_util:ts(At)}.

al_risk_who(Id) -> case al_participant:find(Id) of {ok, P} -> #{participant_id => Id, name => al_participant:name_of(P)}; none -> null end.
