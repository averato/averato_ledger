%%%-------------------------------------------------------------------
%%% @doc Buying AVER from a licensed producer, and selling it back
%%% (docs/AVERATO_LEDGER_SPEC.md §7a; D14, D15, D17, D18). Producers are
%%% the ecosystem's gate to euros; euros never move inside it.
%%%   * One price for both directions: the price of a kWh (an admin's until
%%%     D16) less the discount (`exchange_discount_pct', 5 %, D15).
%%%   * Buying: the buyer orders AVER from a producer; Averato Payments asks
%%%     for the euros, paid straight to the producer; when they are paid the
%%%     producer's sales account (an agent the producer funds, within limits
%%%     it signed) pays the AVER out.
%%%   * Selling back: the seller signs its AVER into AverEscrow and says
%%%     where the euros go (seen by the seller and the producer only); the
%%%     producer pays and may say so; the seller confirms the euros arrived,
%%%     which releases the AVER to the producer. The producer may decline;
%%%     after the deadline (7 days) anyone returns it; the admin settles
%%%     disputes. A sale's state is read from its operations on the chain.
%%% @end
%%%-------------------------------------------------------------------
-module(al_exchange).

-export([received/2, price/0, producers/0, sales_account/2, buy/2, sell/2, paid/2, deliver/2,
         mark_paid/2, confirm/2, decline/2, resolve/3, expire/0, find/1, list/1]).

%%--------------------------------------------------------------------
%% Price

%% The price of 1 AVER (= 1 kWh) in euros, as text with 6 decimals; null
%% before an admin sets the price of a kWh.
price() ->
    case al_averi:price() of
        null -> null;
        #{price_id := Id, eur_per_kwh := P, source := S} ->
            D = discount(),
            {ok, Micro} = micro(P),
            #{price_id => Id, eur_per_kwh => P, discount_pct => D, source => S,
              eur_per_aver => fixed6(Micro * (100 - D) div 100)}
    end.

discount() -> application:get_env(al, exchange_discount_pct, 5).

%% Euros (in cents, rounded half up) for Amt µAVER at Micro µ€ per kWh less D %.
cents(Amt, Micro, D) ->
    Num = Amt * Micro * (100 - D), Den = 100 * 10000000000,
    (2 * Num + Den) div (2 * Den).

%%--------------------------------------------------------------------
%% Producers and their sales accounts

%% The producers one can buy from: those with a sales account.
producers() ->
    {ok, Rows} = al_db:query("SELECT producer_id::text, account_id::text FROM sales_accounts ORDER BY created_at", []),
    [begin
         {ok, P} = al_participant:find(Pid), {ok, #{account := SA}} = al_participant:find(Sid),
         #{producer_id => Pid, name => al_participant:name_of(P), available => integer_to_binary(available(SA, Sid))}
     end || {Pid, Sid} <- Rows].

%% A producer opens its sales account (an agent it owns; it then funds it
%% and signs its limits with its own wallet, like any agent).
sales_account(B, Caller) ->
    case al_participant:find(maps:get(<<"producer_id">>, B, <<>>)) of
        {ok, #{energy_role := <<"producer">>, participant_id := Pid} = P} ->
            case al_db:query("SELECT account_id::text FROM sales_accounts WHERE producer_id = $1::text::uuid", [Pid]) of
                {ok, [{Sid}]} -> {ok, 200, sales_view(Pid, Sid)};
                {ok, []} ->
                    case al_participant:create(#{<<"type">> => <<"agent">>, <<"owner_id">> => Pid,
                                                 <<"external_id">> => <<"sales:", Pid/binary>>,
                                                 <<"display_name">> => <<(al_participant:name_of(P))/binary, " (AVER sales)">>}, Caller) of
                        {ok, _, #{participant_id := Sid}} ->
                            {ok, 1} = al_db:query("INSERT INTO sales_accounts (producer_id, account_id) VALUES ($1::text::uuid, $2::text::uuid)",
                                                  [Pid, Sid]),
                            {ok, 201, sales_view(Pid, Sid)};
                        Err -> Err
                    end
            end;
        {ok, _} -> {error, 400, <<"not_a_producer">>, <<"only a registered producer sells AVER">>};
        none -> {error, 404, <<"participant_not_found">>, <<"no such participant">>}
    end.

sales_view(Pid, Sid) ->
    {ok, #{account := A} = S} = al_participant:find(Sid),
    #{producer_id => Pid, sales_account => S, available => integer_to_binary(available(A, Sid))}.

%% Final balance less what is already on its way out.
available(Account, Id) ->
    {ok, [{Out}]} = al_db:query("SELECT COALESCE(sum(amount), 0)::text FROM operations WHERE participant_id = $1::text::uuid "
                                "AND state IN ('awaiting_signature', 'submitted', 'included') AND amount IS NOT NULL", [Id]),
    al_recon:balance(Account) - binary_to_integer(Out).

%%--------------------------------------------------------------------
%% Buying

buy(B, Caller) ->
    with_order_parties(B, fun(Buyer, Producer, Amt, #{price_id := PriceId, eur_per_kwh := P}) ->
        case al_db:query("SELECT account_id::text FROM sales_accounts WHERE producer_id = $1::text::uuid", [maps:get(participant_id, Producer)]) of
            {ok, []} -> {error, 409, <<"producer_not_selling">>, <<"this producer has no AVER sales account">>};
            {ok, [{Sid}]} ->
                {ok, #{account := SA}} = al_participant:find(Sid),
                D = discount(), {ok, Micro} = micro(P),
                Cents = cents(Amt, Micro, D),
                case {available(SA, Sid) >= Amt, Cents > 0, maps:get(merchant_id, Producer)} of
                    {false, _, _} -> {error, 409, <<"producer_sold_out">>, <<"the producer's sales account does not hold that much AVER now">>};
                    {_, false, _} -> {error, 400, <<"amount_too_small">>, <<"less than one cent">>};
                    {_, _, null} -> {error, 409, <<"producer_not_in_payments">>, <<"the producer has no Core id for Averato Payments">>};
                    {true, true, M} ->
                        Id = al_util:uuid(), Eur = cents_text(Cents),
                        Request = case al_payments:enabled() of
                            false -> {ok, #{request_id => null, reference => null, pay_to => null}};
                            true -> al_payments:create_request(Id, M, Eur, <<"aver_purchase">>,
                                                               <<"AVER from ", (al_participant:name_of(Producer))/binary>>)
                        end,
                        case Request of
                            {ok, #{request_id := R, reference := Ref, pay_to := PayTo}} ->
                                {ok, 1} = al_db:query(
                                    "INSERT INTO exchange_orders (order_id, kind, participant_id, producer_id, amount, eur_amount, price_id, "
                                    "discount_pct, state, payment_ref, payment_reference, pay_to, caller) VALUES ($1::text::uuid, 'buy', "
                                    "$2::text::uuid, $3::text::uuid, $4, $5::text::numeric, $6, $7, 'awaiting_payment', $8, $9, $10::text::jsonb, $11)",
                                    [Id, maps:get(participant_id, Buyer), maps:get(participant_id, Producer), Amt, Eur, PriceId, D, R, Ref,
                                     json(PayTo), Caller]),
                                {ok, 201, find(Id)};
                            Err -> Err
                        end
                end
        end
    end).

%% Averato Payments confirms the euros reached the producer: exactly the amount.
paid(Id, EurPaid) ->
    case find(Id) of
        #{kind := <<"buy">>, state := <<"awaiting_payment">>, eur_amount := Eur} ->
            case cents_of(EurPaid) =:= cents_of(Eur) of
                false -> {error, 409, <<"amount_mismatch">>, <<"the euros paid differ from the order">>};
                true ->
                    {ok, 1} = al_db:query("UPDATE exchange_orders SET state = 'paid', updated_at = now() WHERE order_id = $1::text::uuid", [Id]),
                    case deliver(Id, <<"service:payments">>) of {ok, _, _} -> ok; E -> E end
            end;
        #{} -> ok;                                          % already handled
        none -> {error, 404, <<"not_found">>, <<"no such order">>}
    end.

%% Where Averato Payments is not connected (the test city), nothing else
%% can say a buyer's euros arrived: the producer says so itself, and the
%% sales account then pays the AVER out. Where it is connected, only
%% Averato Payments does (`paid/2').
received(Id, Caller) ->
    case {al_payments:enabled(), find(Id)} of
        {true, _} -> {error, 409, <<"payments_confirm">>, <<"Averato Payments confirms the euros here">>};
        {false, #{kind := <<"buy">>, state := <<"awaiting_payment">>}} ->
            {ok, 1} = al_db:query("UPDATE exchange_orders SET state = 'paid', updated_at = now() WHERE order_id = $1::text::uuid", [Id]),
            al_db:tx(fun(Q) -> ok = al_audit:log(Q, Caller, <<"exchange.producer_received">>, Id, null, null) end),
            deliver(Id, Caller);
        {false, #{}} -> {error, 409, <<"not_awaiting_payment">>, <<"only a purchase waiting for its euros">>};
        {false, none} -> {error, 404, <<"not_found">>, <<"no such order">>}
    end.

%% The sales account pays the AVER out (again after a failure, by an admin).
deliver(Id, Caller) ->
    case find(Id) of
        #{kind := <<"buy">>, state := <<"paid">>, participant_id := BuyerId, producer_id := Pid, amount := Amt} ->
            {ok, [{Sid}]} = al_db:query("SELECT account_id::text FROM sales_accounts WHERE producer_id = $1::text::uuid", [Pid]),
            {ok, Sales} = al_participant:find(Sid), {ok, Buyer} = al_participant:find(BuyerId),
            A = binary_to_integer(Amt),
            R = al_operation:start(exchange_delivery, Sales, Buyer, A, <<"AVER bought, order ", Id/binary>>, Caller,
                                   fun(_) -> #{action => transfer, from => maps:get(account, Sales), to => maps:get(account, Buyer),
                                               amount => Amt, ref => Id} end,
                                   fun(Q, Op) -> {ok, 1} = Q("UPDATE exchange_orders SET state = 'delivered', operation_id = $2::text::uuid, "
                                                             "error = NULL, updated_at = now() WHERE order_id = $1::text::uuid", [Id, Op]), ok end),
            case R of
                {ok, _, _} -> {ok, 200, find(Id)};
                {error, _, Code, _} = E ->
                    {ok, _} = al_db:query("UPDATE exchange_orders SET error = $2, updated_at = now() WHERE order_id = $1::text::uuid", [Id, Code]),
                    E
            end;
        #{} -> {error, 409, <<"not_deliverable">>, <<"only a paid purchase is delivered">>};
        none -> {error, 404, <<"not_found">>, <<"no such order">>}
    end.

%%--------------------------------------------------------------------
%% Selling back

sell(B, Caller) ->
    Payout = maps:get(<<"payout">>, B, null),
    case is_map(Payout) andalso is_binary(maps:get(<<"iban">>, Payout, null)) andalso is_binary(maps:get(<<"holder">>, Payout, null)) of
        false -> {error, 400, <<"payout_required">>, <<"payout: {iban, holder} where the producer sends the euros">>};
        true ->
            with_order_parties(B, fun(Seller, Producer, Amt, #{price_id := PriceId, eur_per_kwh := P}) ->
                D = discount(), {ok, Micro} = micro(P),
                Eur = cents_text(cents(Amt, Micro, D)), Id = al_util:uuid(),
                Clean = maps:with([<<"iban">>, <<"holder">>, <<"bic">>], Payout),
                al_operation:start(sell, Seller, Producer, Amt, <<"AVER sold back to ", (al_participant:name_of(Producer))/binary>>, Caller,
                    fun(_) -> #{action => sell, from => maps:get(account, Seller), to => maps:get(account, Producer),
                                amount => integer_to_binary(Amt), ref => Id} end,
                    fun(Q, Op) ->
                        {ok, 1} = Q("INSERT INTO exchange_orders (order_id, kind, participant_id, producer_id, amount, eur_amount, price_id, "
                                    "discount_pct, state, payout, operation_id, caller) VALUES ($1::text::uuid, 'sell', $2::text::uuid, "
                                    "$3::text::uuid, $4, $5::text::numeric, $6, $7, 'open', $8::text::jsonb, $9::text::uuid, $10)",
                                    [Id, maps:get(participant_id, Seller), maps:get(participant_id, Producer), Amt, Eur, PriceId, D,
                                     jsx:encode(Clean), Op, Caller]),
                        ok
                    end)
            end)
    end.

%% The producer says it sent the euros (the seller is told; nothing moves).
mark_paid(Id, Caller) ->
    case find(Id) of
        #{kind := <<"sell">>, state := <<"held">>} ->
            {ok, 1} = al_db:query("UPDATE exchange_orders SET producer_paid_at = now(), updated_at = now() WHERE order_id = $1::text::uuid", [Id]),
            al_db:tx(fun(Q) ->
                ok = al_audit:log(Q, Caller, <<"exchange.producer_paid">>, Id, null, null),
                _ = al_outbox:emit(Q, <<"ledger.exchange.producer_paid">>, <<"order:", Id/binary>>, merchants(Id), null, #{order_id => Id}),
                ok
            end),
            {ok, 200, find(Id)};
        #{} -> {error, 409, <<"not_held">>, <<"only a sale held in escrow">>};
        none -> {error, 404, <<"not_found">>, <<"no such order">>}
    end.

%% The seller confirms the euros arrived: the AVER is released to the producer.
confirm(Id, Caller) -> escrow_step(Id, Caller, release).

%% The producer declines: the AVER returns to the seller.
decline(Id, Caller) -> escrow_step(Id, Caller, refund).

escrow_step(Id, Caller, Step) ->
    case find(Id) of
        #{kind := <<"sell">>, state := <<"held">>, participant_id := SellerId, producer_id := Pid, amount := Amt} ->
            {ok, Seller} = al_participant:find(SellerId), {ok, Producer} = al_participant:find(Pid),
            {Kind, Actor, Other, Col} = case Step of
                release -> {escrow_release, Seller, Producer, <<"release_operation_id">>};
                refund -> {escrow_refund, Producer, Seller, <<"refund_operation_id">>}
            end,
            R = al_operation:start(Kind, Actor, Other, binary_to_integer(Amt), <<"Sale back, order ", Id/binary>>, Caller,
                    fun(_) -> #{action => Kind, from => maps:get(account, Actor), ref => Id} end,
                    fun(Q, Op) -> {ok, 1} = Q(["UPDATE exchange_orders SET ", Col, " = $2::text::uuid, updated_at = now() "
                                              "WHERE order_id = $1::text::uuid"], [Id, Op]), ok end),
            %% The operation (with the text the wallet signs), and its order.
            case R of
                {ok, S, OpView} -> {ok, S, OpView#{order_id => Id}};
                E -> E
            end;
        #{} -> {error, 409, <<"not_held">>, <<"only a sale held in escrow">>};
        none -> {error, 404, <<"not_found">>, <<"no such order">>}
    end.

%% A dispute: the admin (2 of 3) decides who gets the AVER.
resolve(Id, To, Caller) when To =:= <<"producer">>; To =:= <<"seller">> ->
    case find(Id) of
        #{kind := <<"sell">>, state := <<"held">>, participant_id := SellerId, producer_id := Pid, amount := Amt} ->
            case al_gateway:post("/v1/escrow/resolve", #{ref => Id, to => To}) of
                {ok, Outcome} ->
                    {Kind, Who, Col} = case To of
                        <<"producer">> -> {<<"escrow_release">>, SellerId, <<"release_operation_id">>};
                        <<"seller">> -> {<<"escrow_refund">>, Pid, <<"refund_operation_id">>}
                    end,
                    Op = record(Kind, Who, case To of <<"producer">> -> Pid; _ -> SellerId end, Amt, Id, Col, Caller, <<"exchange.resolve">>),
                    al_operation:outcome(Op, Outcome),
                    {ok, 200, find(Id)};
                Err -> Err
            end;
        #{} -> {error, 409, <<"not_held">>, <<"only a sale held in escrow">>};
        none -> {error, 404, <<"not_found">>, <<"no such order">>}
    end;
resolve(_, _, _) -> {error, 400, <<"bad_resolution">>, <<"to: producer or seller">>}.

%% Sales held past the deadline go back to their sellers (called by al_follower).
expire() ->
    Hold = application:get_env(al, escrow_hold_s, 7 * 24 * 3600),
    {ok, Rows} = al_db:query("SELECT e.order_id::text FROM exchange_orders e JOIN operations o ON o.operation_id = e.operation_id "
                             "WHERE e.kind = 'sell' AND o.state = 'final' AND e.release_operation_id IS NULL AND e.refund_operation_id IS NULL "
                             "AND o.updated_at < now() - make_interval(secs => $1) LIMIT 20", [Hold + 60]),
    [case al_gateway:post("/v1/escrow/refund-expired", #{ref => Id}) of
         {ok, Outcome} ->
             #{participant_id := S, producer_id := P, amount := Amt} = find(Id),
             Op = record(<<"escrow_refund">>, P, S, Amt, Id, <<"refund_operation_id">>, <<"system:escrow">>, <<"exchange.expired">>),
             al_operation:outcome(Op, Outcome);
         _ -> ok
     end || {Id} <- Rows],
    length(Rows).

record(Kind, Who, Counter, Amt, Id, Col, Caller, Action) ->
    Op = al_util:uuid(),
    al_db:tx(fun(Q) ->
        {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, counterparty_id, amount, purpose, state, caller) "
                    "VALUES ($1::text::uuid, $2, $3::text::uuid, $4::text::uuid, $5::text::numeric, $6, 'submitted', $7)",
                    [Op, Kind, Who, Counter, Amt, <<"Sale back, order ", Id/binary>>, Caller]),
        {ok, 1} = Q(["UPDATE exchange_orders SET ", Col, " = $2::text::uuid, updated_at = now() WHERE order_id = $1::text::uuid"], [Id, Op]),
        ok = al_audit:log(Q, Caller, Action, Id, null, #{operation_id => Op}),
        ok
    end),
    Op.

%%--------------------------------------------------------------------
%% Reading

-define(COLS, "e.order_id::text, e.kind, e.participant_id::text, e.producer_id::text, e.amount::text, e.eur_amount::text, "
              "k.eur_per_kwh::text, e.discount_pct, e.state, e.payment_reference, e.pay_to::text, e.payout::text, e.producer_paid_at, "
              "e.error, e.created_at, d.state, d.tx_hash, r.state, f.state").

find(Id) ->
    case catch al_db:query("SELECT " ?COLS " FROM exchange_orders e JOIN kwh_prices k USING (price_id) "
                           "LEFT JOIN operations d ON d.operation_id = e.operation_id "
                           "LEFT JOIN operations r ON r.operation_id = e.release_operation_id "
                           "LEFT JOIN operations f ON f.operation_id = e.refund_operation_id WHERE e.order_id = $1::text::uuid", [Id]) of
        {ok, [Row]} -> view(Row);
        _ -> none
    end.

%% Orders where the participant buys or sells, or is the producer.
list(#{participant_id := P}) ->
    {ok, Rows} = al_db:query("SELECT " ?COLS " FROM exchange_orders e JOIN kwh_prices k USING (price_id) "
                             "LEFT JOIN operations d ON d.operation_id = e.operation_id "
                             "LEFT JOIN operations r ON r.operation_id = e.release_operation_id "
                             "LEFT JOIN operations f ON f.operation_id = e.refund_operation_id "
                             "WHERE e.participant_id = $1::text::uuid OR e.producer_id = $1::text::uuid ORDER BY e.created_at DESC LIMIT 200", [P]),
    [view(R) || R <- Rows].

view({Id, Kind, Part, Prod, Amt, Eur, Price, D, St, Ref, PayTo, Payout, PaidAt, Err, At, Dep, Tx, Rel, Ref2}) ->
    name_of(Part, Prod, #{order_id => Id, kind => Kind, participant_id => Part, producer_id => Prod, amount => Amt, eur_amount => Eur,
      eur_per_kwh => Price, discount_pct => D,
      state => case Kind of <<"buy">> -> St; <<"sell">> -> sell_state(Dep, Rel, Ref2) end,
      payment_reference => Ref, pay_to => dec(PayTo), payout => dec(Payout), producer_paid_at => al_util:ts(PaidAt),
      error => Err, created_at => al_util:ts(At), deposit_tx => Tx}).

%% A sale's state, read from its operations on the chain.
sell_state(_, <<"final">>, _) -> <<"released">>;
sell_state(_, _, <<"final">>) -> <<"refunded">>;
sell_state(<<"awaiting_signature">>, _, _) -> <<"awaiting_signature">>;
sell_state(D, _, _) when D =:= <<"submitted">>; D =:= <<"included">> -> <<"depositing">>;
sell_state(<<"final">>, R, _) when R =:= <<"submitted">>; R =:= <<"included">>; R =:= <<"awaiting_signature">> -> <<"releasing">>;
sell_state(<<"final">>, _, F) when F =:= <<"submitted">>; F =:= <<"included">>; F =:= <<"awaiting_signature">> -> <<"refunding">>;
sell_state(<<"final">>, _, _) -> <<"held">>;
sell_state(_, _, _) -> <<"cancelled">>.

name_of(Part, Prod, M) ->
    N = fun(Id) -> case al_participant:find(Id) of {ok, P} -> al_participant:name_of(P); none -> null end end,
    M#{participant_name => N(Part), producer_name => N(Prod)}.

merchants(Id) ->
    case find(Id) of
        #{participant_id := A, producer_id := B} ->
            [M || X <- [A, B], {ok, #{merchant_id := M}} <- [al_participant:find(X)], M =/= null];
        none -> []
    end.

%%--------------------------------------------------------------------
%% Helpers

with_order_parties(B, Fun) ->
    case {al_participant:find(maps:get(<<"participant_id">>, B, <<>>)), al_participant:find(maps:get(<<"producer_id">>, B, <<>>)),
          amount(maps:get(<<"amount">>, B, null)), price()} of
        {none, _, _, _} -> {error, 404, <<"participant_not_found">>, <<"no such participant">>};
        {_, none, _, _} -> {error, 404, <<"producer_not_found">>, <<"no such producer">>};
        {_, {ok, #{energy_role := R}}, _, _} when R =/= <<"producer">> -> {error, 400, <<"not_a_producer">>, <<"AVER is bought from and sold to licensed producers">>};
        {_, _, error, _} -> {error, 400, <<"bad_amount">>, <<"amount: a positive integer of µAVER">>};
        {_, _, _, null} -> {error, 409, <<"no_kwh_price">>, <<"no price of a kWh has been set yet">>};
        {{ok, #{participant_id := Same}}, {ok, #{participant_id := Same}}, _, _} -> {error, 400, <<"same_account">>, <<"a producer does not trade with itself">>};
        {{ok, P}, {ok, Producer}, {ok, Amt}, Price} -> Fun(P, Producer, Amt, Price)
    end.

amount(N) when is_integer(N), N > 0 -> {ok, N};
amount(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N > 0 -> {ok, N}; _ -> error end;
amount(_) -> error.

micro(P) ->
    [I, F] = case binary:split(P, <<".">>) of [X] -> [X, <<"0">>]; L -> L end,
    {ok, binary_to_integer(I) * 1000000 + binary_to_integer(binary:part(<<F/binary, "000000">>, 0, 6))}.

cents_of(B) when is_binary(B) ->
    [I, F] = case binary:split(B, <<".">>) of [X] -> [X, <<"00">>]; L -> L end,
    binary_to_integer(I) * 100 + binary_to_integer(binary:part(<<F/binary, "00">>, 0, 2)).

cents_text(C) -> iolist_to_binary(io_lib:format("~B.~2..0B", [C div 100, C rem 100])).
fixed6(M) -> iolist_to_binary(io_lib:format("~B.~6..0B", [M div 1000000, M rem 1000000])).
json(null) -> null;
json(M) -> jsx:encode(M).
dec(null) -> null;
dec(J) -> jsx:decode(J, [return_maps]).
