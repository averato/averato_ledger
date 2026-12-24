%%%-------------------------------------------------------------------
%%% @doc Payment requests (migration 0009): a payee asks for an exact amount
%%% (a shop in the Averato Messenger; a vending machine's account through
%%% Averato Vending); a QR code (the request id) or a 6-character code
%%% points to it. The payer's app reads it (who asks, by full name; how
%%% much; for what) and pays it with a transfer that names it
%%% (`request_id'): the Ledger checks the payee and the amount, holds the
%%% request while that payment is under way, and marks it paid only when the
%%% payment is final (`ledger.payment_request.paid' to the payee). A failed,
%%% expired or cancelled payment opens it again. Paid once.
%%% @end
%%%-------------------------------------------------------------------
-module(al_payment_request).

-export([create/2, find/1, by_code/1, cancel/2, claim/4, paid/2, released/2, refund/3, list/2, refunds/1]).

-define(MAX_TTL_S, 3600).
-define(DEFAULT_TTL_S, 300).
-define(ALPHABET, <<"ABCDEFGHJKLMNPQRSTUVWXYZ23456789">>).

create(B, Caller) ->
    Amount = case maps:get(<<"amount">>, B, null) of
        A when is_integer(A), A > 0 -> A;
        A when is_binary(A) -> case catch binary_to_integer(A) of N when is_integer(N), N > 0 -> N; _ -> bad end;
        _ -> bad
    end,
    Ttl = case maps:get(<<"expires_in">>, B, ?DEFAULT_TTL_S) of T when is_integer(T), T >= 30, T =< ?MAX_TTL_S -> T; _ -> bad end,
    Purpose = text(maps:get(<<"purpose">>, B, null), 200),
    Ref = text(maps:get(<<"ref">>, B, null), 100),
    Items = case maps:get(<<"items">>, B, null) of L when is_list(L), length(L) =< 20 -> L; null -> null; _ -> bad end,
    Urls = {url(maps:get(<<"success_url">>, B, null)), url(maps:get(<<"cancel_url">>, B, null))},
    case {al_participant:find(maps:get(<<"payee_id">>, B, <<>>)), Amount, Ttl, Items} of
        _ when element(1, Urls) =:= bad; element(2, Urls) =:= bad ->
            {error, 400, <<"bad_url">>, <<"success_url, cancel_url: https:// addresses of at most 500 characters">>};
        {none, _, _, _} -> {error, 404, <<"participant_not_found">>, <<"no such payee">>};
        {_, bad, _, _} -> {error, 400, <<"bad_amount">>, <<"amount: a positive integer of µAVER">>};
        {_, _, bad, _} -> {error, 400, <<"bad_expiry">>, <<"expires_in: 30 to 3600 seconds">>};
        {_, _, _, bad} -> {error, 400, <<"bad_items">>, <<"items: a list of at most 20">>};
        {{ok, #{participant_id := Payee}}, _, _, _} ->
            Id = al_util:uuid(),
            insert(Id, Payee, Amount, Purpose, Ref, Items, Ttl, Caller, Urls, 5)
    end.

%% A return address for the customer after the hosted payment page: https (http only for this machine, in development).
url(null) -> null;
url(U) when is_binary(U), byte_size(U) =< 500 ->
    case uri_string:parse(U) of
        #{scheme := <<"https">>, host := H} when H =/= <<>> -> U;
        #{scheme := <<"http">>, host := H} when H =:= <<"localhost">>; H =:= <<"127.0.0.1">> -> U;
        _ -> bad
    end;
url(_) -> bad.

insert(_, _, _, _, _, _, _, _, _, 0) -> {error, 503, <<"try_again">>, <<"no free code now">>};
insert(Id, Payee, Amount, Purpose, Ref, Items, Ttl, Caller, {Ok, Back} = Urls, Tries) ->
    Code = << <<(binary:at(?ALPHABET, X band 31))>> || <<X>> <= crypto:strong_rand_bytes(6) >>,
    case al_db:query("INSERT INTO payment_requests (request_id, short_code, payee_id, amount, purpose, ref, items, expires_at, created_by, success_url, cancel_url) "
                     "VALUES ($1::text::uuid, $2, $3::text::uuid, $4, $5, $6, $7::text::jsonb, now() + make_interval(secs => $8), $9, $10, $11)",
                     [Id, Code, Payee, Amount, Purpose, Ref, case Items of null -> null; _ -> jsx:encode(Items) end, Ttl, Caller, Ok, Back]) of
        {ok, 1} -> {ok, 201, find(Id)};
        {error, {error, error, _, unique_violation, _, _}} -> insert(Id, Payee, Amount, Purpose, Ref, Items, Ttl, Caller, Urls, Tries - 1)
    end.

text(B, Max) when is_binary(B) -> case string:trim(B) of <<>> -> null; T when byte_size(T) =< Max -> T; T -> binary:part(T, 0, Max) end;
text(_, _) -> null.

-define(COLS, "r.request_id::text, r.short_code, r.payee_id::text, r.amount::text, r.purpose, r.ref, r.items::text, r.state, "
              "r.expires_at < now(), r.expires_at, r.paid_at, r.operation_id::text, o.tx_hash, r.success_url, r.cancel_url").

find(Id) ->
    case catch al_db:query("SELECT " ?COLS " FROM payment_requests r LEFT JOIN operations o ON o.operation_id = r.operation_id "
                           "WHERE r.request_id = $1::text::uuid", [Id]) of
        {ok, [Row]} -> view(Row);
        _ -> none
    end.

by_code(Code) when is_binary(Code) ->
    case al_db:query("SELECT request_id::text FROM payment_requests WHERE short_code = $1", [string:uppercase(string:trim(Code))]) of
        {ok, [{Id}]} -> find(Id);
        _ -> none
    end;
by_code(_) -> none.

view({Id, Code, Payee, Amt, Purpose, Ref, Items, St, Expired, Exp, PaidAt, Op, Tx, Ok, Back}) ->
    {ok, P} = al_participant:find(Payee),
    State = case {St, Expired} of {<<"open">>, true} -> <<"expired">>; _ -> St end,
    #{request_id => Id, short_code => Code, amount => Amt, purpose => Purpose, ref => Ref,
      items => case Items of null -> null; _ -> jsx:decode(Items, [return_maps]) end,
      payee => #{participant_id => Payee, name => al_participant:name_of(P), type => maps:get(type, P)},
      state => State, expires_at => al_util:ts(Exp), paid_at => al_util:ts(PaidAt), operation_id => Op, tx_hash => Tx,
      success_url => Ok, cancel_url => Back}.

%% A refund counts against what is left unless its operation failed, expired or was cancelled (then the money never
%% moved: the payee may refund again, with a new key).
-define(LIVE_REFUND, "LEFT JOIN operations fo ON fo.operation_id = f.operation_id AND fo.state IN ('failed', 'expired', 'cancelled') "
                     "WHERE fo.operation_id IS NULL AND").

%% A request's refunds, for its payee: each with its state, and the total that counts.
refunds(Id) ->
    {ok, Rows} = al_db:query("SELECT f.refund_key, f.amount::text, f.reason, COALESCE(o.state, 'pending'), f.created_at, o.tx_hash "
                             "FROM payment_request_refunds f LEFT JOIN operations o ON o.operation_id = f.operation_id "
                             "WHERE f.request_id = $1::text::uuid ORDER BY f.created_at", [Id]),
    Dead = [<<"failed">>, <<"expired">>, <<"cancelled">>],
    #{refunded => integer_to_binary(lists:sum([binary_to_integer(A) || {_, A, _, St, _, _} <- Rows, not lists:member(St, Dead)])),
      refunds => [#{key => K, amount => A, reason => R, state => St, at => al_util:ts(At), tx_hash => Tx} || {K, A, R, St, At, Tx} <- Rows]}.

%% A company's requests, newest first (its owner, operators and viewers; a merchant key: its own payee), for refunds
%% and the shop's own records. state: open | paid | expired | cancelled | all (default paid); limit up to 200.
list(Payee, Opts) ->
    State = maps:get(state, Opts, <<"paid">>),
    Limit = maps:get(limit, Opts, 50),
    {Where, Args} = case State of
        <<"all">> -> {"", [Payee, Limit]};
        <<"expired">> -> {" AND r.state = 'open' AND r.expires_at < now()", [Payee, Limit]};
        <<"open">> -> {" AND r.state = 'open' AND r.expires_at >= now()", [Payee, Limit]};
        S -> {" AND r.state = $3", [Payee, Limit, S]}
    end,
    {ok, Rows} = al_db:query("SELECT r.request_id::text, r.short_code, r.amount::text, r.purpose, r.ref, r.state, r.expires_at < now(), "
                             "  r.created_at, r.paid_at, "
                             "  COALESCE((SELECT sum(f.amount) FROM payment_request_refunds f " ?LIVE_REFUND " f.request_id = r.request_id), 0)::text "
                             "FROM payment_requests r WHERE r.payee_id = $1::text::uuid" ++ Where ++
                             " ORDER BY COALESCE(r.paid_at, r.created_at) DESC LIMIT $2", Args),
    #{requests => [#{request_id => Id, short_code => Code, amount => A, purpose => P, ref => Ref,
                     state => case {St, Exp} of {<<"open">>, true} -> <<"expired">>; _ -> St end,
                     created_at => al_util:ts(Cr), paid_at => al_util:ts(Pa), refunded => Rf}
                   || {Id, Code, A, P, Ref, St, Exp, Cr, Pa, Rf} <- Rows]}.

%% The payee (or its operator) withdraws an open request.
cancel(Id, Caller) ->
    case al_db:query("UPDATE payment_requests SET state = 'cancelled' WHERE request_id = $1::text::uuid AND state = 'open' RETURNING request_id",
                     [Id]) of
        {ok, [_]} -> _ = Caller, {ok, 200, find(Id)};
        {ok, []} -> {error, 409, <<"not_open">>, <<"only an open request can be withdrawn">>}
    end.

%% A refund of a paid request, from its payee back to whoever paid it (the caller
%% never learns who). Keyed: the same (request, key) again returns the first; all
%% refunds together never exceed the amount paid. "full" refunds what is left.
refund(Id, B, Caller) ->
    Key = text(maps:get(<<"key">>, B, null), 80),
    Reason = text(maps:get(<<"reason">>, B, null), 200),
    case {Key, al_db:query("SELECT r.state, r.amount::text, r.payee_id::text, r.paid_by::text, "
                           "  COALESCE((SELECT sum(f.amount) FROM payment_request_refunds f " ?LIVE_REFUND " f.request_id = r.request_id), 0)::text "
                           "FROM payment_requests r WHERE r.request_id = $1::text::uuid", [Id])} of
        {null, _} -> {error, 400, <<"key_required">>, <<"a refund key (e.g. full, or the dispense report's key)">>};
        {_, {ok, []}} -> {error, 404, <<"request_not_found">>, <<>>};
        {_, {ok, [{St, _, _, _, _}]}} when St =/= <<"paid">> -> {error, 409, <<"not_paid">>, <<"only a paid request is refunded">>};
        {_, {ok, [{_, Paid, Payee, Payer, Done}]}} ->
            case al_db:query("SELECT amount::text, operation_id::text FROM payment_request_refunds WHERE request_id = $1::text::uuid AND refund_key = $2", [Id, Key]) of
                {ok, [{A, Op}]} -> {ok, 200, #{request_id => Id, key => Key, amount => A, operation_id => Op, result => duplicate}};
                {ok, []} ->
                    Left = binary_to_integer(Paid) - binary_to_integer(Done),
                    Want = case maps:get(<<"amount">>, B, <<"full">>) of
                        <<"full">> -> {ok, Left};
                        V when is_binary(V) -> case catch binary_to_integer(V) of X when is_integer(X), X > 0 -> {ok, X}; _ -> error end;
                        V when is_integer(V), V > 0 -> {ok, V};
                        _ -> error
                    end,
                    case Want of
                        error -> {error, 400, <<"bad_amount">>, <<"amount: µAVER, or full">>};
                        {ok, 0} -> {ok, 200, #{request_id => Id, key => Key, amount => <<"0">>, result => nothing_left}};
                        {ok, N} when N > Left -> {error, 409, <<"more_than_paid">>, <<"refunds would exceed what was paid">>};
                        {ok, N} ->
                            {ok, From} = al_participant:find(Payee), {ok, To} = al_participant:find(Payer),
                            Purpose = iolist_to_binary(["Refund: ", case Reason of null -> <<"payment request">>; R -> R end]),
                            Res = al_operation:start(transfer, From, To, N, Purpose, Caller,
                                fun(Op) -> #{action => transfer, from => maps:get(account, From), to => maps:get(account, To), amount => integer_to_binary(N), ref => Op} end,
                                fun(Q, Op) ->
                                    case Q("INSERT INTO payment_request_refunds (request_id, refund_key, amount, reason, operation_id) "
                                           "VALUES ($1::text::uuid, $2, $3, $4, $5::text::uuid) ON CONFLICT DO NOTHING", [Id, Key, N, Reason, Op]) of
                                        {ok, 1} -> ok;
                                        {ok, 0} -> {error, 409, <<"duplicate">>, <<"this refund is already under way">>}
                                    end
                                end),
                            case Res of
                                {ok, S, View} -> {ok, S, #{request_id => Id, key => Key, amount => integer_to_binary(N), result => created, operation => View}};
                                Err -> Err
                            end
                    end
            end
    end.

%% Inside the payment's own transaction (al_operation:start hook): the
%% request must be open (or its last attempt failed), not expired, for this
%% payee and exactly this amount; then it is held for this payment.
claim(Q, Id, {Payee, Amount}, Op) ->
    case Q("SELECT payee_id::text, amount::text FROM payment_requests WHERE request_id = $1::text::uuid FOR UPDATE", [Id]) of
        {ok, [{Payee, A}]} ->
            case binary_to_integer(A) =:= Amount of
                false -> {error, 409, <<"request_amount_differs">>, <<"pay exactly the amount requested">>};
                true ->
                    case Q("UPDATE payment_requests SET state = 'paying', operation_id = $2::text::uuid WHERE request_id = $1::text::uuid "
                           "AND expires_at > now() AND (state = 'open' OR (state = 'paying' AND operation_id IN "
                           "(SELECT operation_id FROM operations WHERE state IN ('failed', 'expired', 'cancelled'))))", [Id, Op]) of
                        {ok, 1} -> ok;
                        {ok, 0} -> {error, 409, <<"request_not_open">>, <<"this request is paid, being paid, withdrawn or expired">>}
                    end
            end;
        {ok, [_]} -> {error, 409, <<"request_payee_differs">>, <<"this request is for another payee">>};
        {ok, []} -> {error, 404, <<"request_not_found">>, <<"no such payment request">>}
    end.

%% The payment is final (al_operation:finalize): paid, and the payee told.
paid(Q, Op) ->
    case Q("UPDATE payment_requests r SET state = 'paid', paid_at = now(), paid_by = o.participant_id FROM operations o "
           "WHERE r.operation_id = $1::text::uuid AND o.operation_id = r.operation_id AND r.state = 'paying' "
           "RETURNING r.request_id::text, r.payee_id::text, r.ref, r.amount::text", [Op]) of
        {ok, [{Id, Payee, Ref, Amt}]} ->
            {ok, P} = al_participant:find(Payee),
            _ = al_outbox:emit(Q, <<"ledger.payment_request.paid">>, <<"request:", Id/binary>>,
                               [M || M <- [maps:get(merchant_id, P, null)], M =/= null], <<"payments">>,
                               #{request_id => Id, payee_id => Payee, ref => Ref, amount => Amt, operation_id => Op}),
            ok;
        {ok, []} -> ok
    end.

%% The payment failed, expired or was cancelled: the request is open again.
released(Q, Op) ->
    {ok, _} = Q("UPDATE payment_requests SET state = 'open', operation_id = NULL WHERE operation_id = $1::text::uuid AND state = 'paying'", [Op]),
    ok.
