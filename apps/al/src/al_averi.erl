%%%-------------------------------------------------------------------
%%% @doc AVERi, the investment token (docs/AVERATO_LEDGER_SPEC.md §7b),
%%% kept apart from AVER in every way: its own contract, keys, journal
%%% accounts (averi:<account>:<project>, averi.issued:<project>) and
%%% reconciliation.
%%%   * the euro price of a kWh: set by a platform admin, with its source,
%%%     until decision D16 names one (every change is kept);
%%%   * projects: the Investment Platform's projects, each with its own
%%%     company (ДПК), which receives the euros directly (D20);
%%%   * investors: verified by the Investment Platform (identity check and
%%%     investor test) before they may hold AVERi;
%%%   * a purchase is priced when ordered (1 AVERi = 1 MWh: 1 000 µAVERi per kWh, kWh = euros / price),
%%%     and issued only when Averato Payments confirms that exactly those
%%%     euros reached the project's company;
%%%   * VClaw retires AVERi when it enters the shares in the book of
%%%     partners, or on a refund (D21); each entry once.
%%% @end
%%%-------------------------------------------------------------------
-module(al_averi).


%% 1 AVERi = 1 MWh (owner, 13 Dec 2026; rings spec OD-10): 1 kWh = 0.001 AVERi = 1 000 µAVERi.
-define(MICRO_AVERI_PER_KWH, 1000).
-export([set_price/2, price/0, set_project/2, verify_investor/2, purchase/2, paid/3, cancel/2, retire/2,
         find_purchase/1, holdings/1, reconcile/0, kwh_for/2]).

%%--------------------------------------------------------------------
%% The price of a kWh

set_price(B, Caller) ->
    case {micro(maps:get(<<"eur_per_kwh">>, B, null)), maps:get(<<"source">>, B, null)} of
        {{ok, Micro}, Src} when is_binary(Src), Src =/= <<>> ->
            Price = micro_to_bin(Micro),
            al_db:tx(fun(Q) ->
                {ok, [{Id}]} = Q("INSERT INTO kwh_prices (eur_per_kwh, source, set_by) VALUES ($1::text::numeric, $2, $3) RETURNING price_id",
                                 [Price, Src, Caller]),
                _ = al_outbox:emit(Q, <<"ledger.kwh_price.set">>, <<"kwh_price:", (integer_to_binary(Id))/binary>>, [], null,
                                   #{price_id => Id, eur_per_kwh => Price, source => Src}),
                ok = al_audit:log(Q, Caller, <<"kwh_price.set">>, integer_to_binary(Id), null, #{eur_per_kwh => Price, source => Src}),
                ok
            end),
            {ok, 201, price()};
        _ -> {error, 400, <<"bad_price">>, <<"eur_per_kwh (a positive number, at most 6 decimals) and its source are needed">>}
    end.

price() ->
    case al_db:query("SELECT price_id, eur_per_kwh::text, source, set_by, valid_from FROM kwh_prices ORDER BY price_id DESC LIMIT 1", []) of
        {ok, [{Id, P, S, By, At}]} -> #{price_id => Id, eur_per_kwh => P, source => S, set_by => By, valid_from => al_util:ts(At)};
        {ok, []} -> null
    end.

%%--------------------------------------------------------------------
%% Projects and investors

set_project(B, Caller) ->
    Project = maps:get(<<"project_id">>, B, null), Active = maps:get(<<"active">>, B, true),
    case {valid_project_id(Project), al_participant:find(maps:get(<<"company_id">>, B, <<>>)), is_boolean(Active)} of
        {true, {ok, #{type := <<"company">>, account := A, participant_id := CId}}, true} ->
            chain(averi_project, CId, "/v1/averi/projects", #{project => Project, company => A, active => Active}, Caller,
                  fun(Q) -> Q("INSERT INTO averi_projects (project_id, company_id, active) VALUES ($1, $2::text::uuid, $3) "
                              "ON CONFLICT (project_id) DO UPDATE SET company_id = EXCLUDED.company_id, active = EXCLUDED.active",
                              [Project, CId, Active]) end);
        {false, _, _} -> {error, 400, <<"bad_project_id">>, <<"project_id: 1-64 characters of letters, digits, . - _">>};
        _ -> {error, 400, <<"bad_project">>, <<"company_id must be the project's company participant; active true or false">>}
    end.

verify_investor(B, Caller) ->
    case al_participant:find(maps:get(<<"participant_id">>, B, <<>>)) of
        {ok, #{type := T, account := A, participant_id := Id}} when T =:= <<"person">>; T =:= <<"company">>; T =:= <<"investor">> ->
            chain(averi_investor, Id, "/v1/averi/investors", #{account => A}, Caller,
                  fun(Q) -> Q("INSERT INTO averi_investors (participant_id, verified_by) VALUES ($1::text::uuid, $2) "
                              "ON CONFLICT DO NOTHING", [Id, Caller]) end);
        {ok, _} -> {error, 400, <<"not_an_investor_type">>, <<"investors are persons, companies or investor accounts">>};
        none -> {error, 404, <<"participant_not_found">>, <<"no such participant">>}
    end.

%%--------------------------------------------------------------------
%% Purchases

%% Priced now, at the price in force; paid later through Averato Payments.
purchase(B, Caller) ->
    Inv = maps:get(<<"investor_id">>, B, <<>>), Project = maps:get(<<"project_id">>, B, null),
    case {cents(maps:get(<<"eur_amount">>, B, null)), investor(Inv), project(Project), price()} of
        {error, _, _, _} -> {error, 400, <<"bad_amount">>, <<"eur_amount: a positive amount of euros, at most 2 decimals">>};
        {_, none, _, _} -> {error, 403, <<"investor_not_verified">>, <<"the investor must be verified by the Investment Platform first">>};
        {_, _, none, _} -> {error, 404, <<"unknown_project">>, <<"no such AVERi project">>};
        {_, _, {ok, #{active := false}}, _} -> {error, 409, <<"project_inactive">>, <<"this project takes no investments now">>};
        {_, _, _, null} -> {error, 409, <<"no_kwh_price">>, <<"no price of a kWh has been set yet">>};
        {{ok, Cents}, {ok, _}, {ok, #{company_id := Company}}, #{price_id := PriceId, eur_per_kwh := P}} ->
            {ok, Micro} = micro(P),
            case kwh_for(Cents, Micro) of
                0 -> {error, 400, <<"amount_too_small">>, <<"less than 1 kWh at the current price">>};
                Kwh ->
                    Id = al_util:uuid(),
                    {ok, C} = al_participant:find(Company),
                    Eur = cents_to_bin(Cents),
                    %% With Averato Payments: the payment request to the project's company first.
                    Request = case al_payments:enabled() of
                        false -> {ok, #{request_id => null, reference => null, pay_to => null}};
                        true ->
                            case maps:get(merchant_id, C) of
                                null -> {error, 409, <<"project_company_not_in_payments">>, <<"the project's company has no Core id for Averato Payments">>};
                                M -> al_payments:create_request(Id, M, Eur, Project)
                            end
                    end,
                    case Request of
                        {ok, #{request_id := RId, reference := RRef, pay_to := PayTo}} ->
                            {ok, 1} = al_db:query("INSERT INTO averi_purchases (purchase_id, investor_id, project_id, eur_amount, price_id, amount, caller, "
                                                  "payment_ref, payment_reference, pay_to) VALUES ($1::text::uuid, $2::text::uuid, $3, $4::text::numeric, "
                                                  "$5, $6, $7, $8, $9, $10::text::jsonb)",
                                                  [Id, Inv, Project, Eur, PriceId, Kwh * ?MICRO_AVERI_PER_KWH, Caller, RId, RRef,
                                                   case PayTo of null -> null; _ -> jsx:encode(PayTo) end]),
                            {ok, 201, (find_purchase(Id))#{company => #{company_id => Company, merchant_id => maps:get(merchant_id, C)}}};
                        Err -> Err
                    end
            end
    end.

%% Averato Payments confirms the euros reached the project's company:
%% exactly the amount ordered, once per payment.
paid(Id, B, Caller) ->
    Ref = maps:get(<<"payment_ref">>, B, null),
    case {find_purchase(Id), cents(maps:get(<<"eur_paid">>, B, null)), is_binary(Ref)} of
        {none, _, _} -> {error, 404, <<"not_found">>, <<"no such purchase">>};
        {_, _, false} -> {error, 400, <<"payment_ref_required">>, <<"Averato Payments' payment reference is needed">>};
        {#{state := <<"awaiting_payment">>, payment_ref := Stored}, _, true} when Stored =/= null, Stored =/= Ref ->
            {error, 409, <<"payment_ref_mismatch">>, <<"this purchase is paid through its own payment request">>};
        {#{state := <<"awaiting_payment">>, eur_amount := Eur}, {ok, Paid}, true} ->
            case cents(Eur) of
                {ok, Paid} ->
                    case al_db:query("UPDATE averi_purchases SET state = 'paid', payment_ref = $2, paid_at = now() "
                                     "WHERE purchase_id = $1::text::uuid AND state = 'awaiting_payment'", [Id, Ref]) of
                        {ok, 1} -> issue(Id, Caller);
                        {error, _} -> {error, 409, <<"payment_ref_used">>, <<"this payment was already used for another purchase">>}
                    end;
                _ -> {error, 409, <<"amount_mismatch">>, <<"the euros paid differ from the euros ordered">>}
            end;
        {#{state := <<"paid">>, operation_id := null}, _, true} -> issue(Id, Caller);       % retry after a chain error
        {#{state := S}, _, _} when S =:= <<"issued">>; S =:= <<"paid">> -> {ok, 200, find_purchase(Id)};
        {_, error, _} -> {error, 400, <<"bad_amount">>, <<"eur_paid: the euros received">>};
        {#{state := S}, _, _} -> {error, 409, <<"not_payable">>, <<"this purchase is ", S/binary>>}
    end.

%% An order not paid (e.g. a subscription that lapsed when the issue closed):
%% its payment request in Averato Payments is cancelled too.
cancel(Id, Caller) ->
    case find_purchase(Id) of
        none -> {error, 404, <<"not_found">>, <<"no such purchase">>};
        #{state := <<"awaiting_payment">>, payment_ref := Ref} ->
            Cancelled = case {Ref, al_payments:enabled()} of
                {null, _} -> ok;
                {_, false} -> ok;
                {_, true} -> case al_payments:cancel_request(Ref) of {ok, _} -> ok; Err -> Err end
            end,
            case Cancelled of
                ok ->
                    {ok, 1} = al_db:query("UPDATE averi_purchases SET state = 'cancelled' WHERE purchase_id = $1::text::uuid "
                                          "AND state = 'awaiting_payment'", [Id]),
                    al_db:tx(fun(Q) -> ok = al_audit:log(Q, Caller, <<"averi.purchase.cancel">>, Id, null, null) end),
                    {ok, 200, find_purchase(Id)};
                E -> E
            end;
        #{state := S} -> {error, 409, <<"not_cancellable">>, <<"this purchase is ", S/binary>>}
    end.

issue(Id, Caller) ->
    #{investor_id := Inv, project_id := Project, amount := Amt} = find_purchase(Id),
    {ok, #{account := A}} = al_participant:find(Inv),
    case al_gateway:post("/v1/averi/issue", #{investor => A, project => Project, amount => Amt, ref => Id}) of
        {ok, Outcome} ->
            Op = record_op(averi_issue, Inv, binary_to_integer(Amt), Caller,
                           fun(Q, OpId) -> Q("UPDATE averi_purchases SET state = 'issued', operation_id = $2::text::uuid "
                                             "WHERE purchase_id = $1::text::uuid", [Id, OpId]) end),
            al_operation:outcome(Op, Outcome),
            {ok, 200, find_purchase(Id)};
        Err -> Err                                          % stays 'paid': the same call issues it later
    end.

find_purchase(Id) ->
    case catch al_db:query("SELECT p.purchase_id::text, p.investor_id::text, p.project_id, p.eur_amount::text, k.eur_per_kwh::text, "
                           "p.amount::text, p.state, p.payment_ref, p.operation_id::text, o.state, p.created_at, p.paid_at, "
                           "p.payment_reference, p.pay_to::text "
                           "FROM averi_purchases p JOIN kwh_prices k USING (price_id) LEFT JOIN operations o USING (operation_id) "
                           "WHERE p.purchase_id = $1::text::uuid", [Id]) of
        {ok, [{P, Inv, Pr, Eur, Price, Amt, St, Ref, Op, OpSt, C, Pd, PRef, PayTo}]} ->
            #{purchase_id => P, investor_id => Inv, project_id => Pr, eur_amount => Eur, eur_per_kwh => Price, amount => Amt,
              averi => averi(binary_to_integer(Amt)), state => St, payment_ref => Ref, operation_id => Op, operation_state => OpSt,
              created_at => al_util:ts(C), paid_at => al_util:ts(Pd), payment_reference => PRef,
              pay_to => case PayTo of null -> null; _ -> jsx:decode(PayTo, [return_maps]) end};
        _ -> none
    end.

%%--------------------------------------------------------------------
%% Retiring (VClaw)

retire(B, Caller) ->
    Inv = maps:get(<<"investor_id">>, B, <<>>), Project = maps:get(<<"project_id">>, B, null),
    Reason = maps:get(<<"reason">>, B, null), BookRef = maps:get(<<"book_ref">>, B, null),
    case {al_participant:find(Inv), project(Project), lists:member(Reason, [<<"shares">>, <<"refund">>]), is_binary(BookRef),
          pos(maps:get(<<"amount">>, B, null))} of
        {{ok, #{account := A, participant_id := PId}}, {ok, _}, true, true, {ok, Amt}} ->
            case al_db:query("SELECT 1 FROM averi_retirements WHERE book_ref = $1", [BookRef]) of
                {ok, [_]} -> {error, 409, <<"book_ref_used">>, <<"this entry already retired AVERi">>};
                {ok, []} ->
                    case al_gateway:post("/v1/averi/retire", #{investor => A, project => Project, amount => integer_to_binary(Amt),
                                                               reason => Reason, ref => BookRef}) of
                        {ok, Outcome} ->
                            Op = record_op(averi_retire, PId, Amt, Caller,
                                           fun(Q, OpId) -> Q("INSERT INTO averi_retirements (book_ref, investor_id, project_id, amount, reason, operation_id) "
                                                             "VALUES ($1, $2::text::uuid, $3, $4, $5, $6::text::uuid)",
                                                             [BookRef, PId, Project, Amt, Reason, OpId]) end),
                            al_operation:outcome(Op, Outcome),
                            {ok, 200, al_operation:view(Op)};
                        Err -> Err
                    end
            end;
        {none, _, _, _, _} -> {error, 404, <<"participant_not_found">>, <<"no such investor">>};
        {_, none, _, _, _} -> {error, 404, <<"unknown_project">>, <<"no such AVERi project">>};
        _ -> {error, 400, <<"bad_retirement">>, <<"amount (µAVERi), reason (shares or refund) and book_ref are needed">>}
    end.

%%--------------------------------------------------------------------
%% Holdings and reconciliation

%% Per project: the journal's final balance and the chain's.
holdings(#{participant_id := PId, account := A}) ->
    {ok, Rows} = al_db:query("SELECT substring(ledger_account FROM length($1) + 1), sum(delta)::text FROM journal "
                             "WHERE ledger_account LIKE $1 || '%' GROUP BY 1 ORDER BY 1", [<<"averi:", A/binary, ":">>]),
    #{participant_id => PId, account => A,
      projects => [#{project_id => P, amount => Amt, averi => averi(binary_to_integer(Amt))} || {P, Amt} <- Rows, Amt =/= <<"0">>]}.

%% AVERi's own books: -journal(averi.issued:*) against the token's supply,
%% and the token's own invariant.
reconcile() ->
    {ok, [{S}]} = al_db:query("SELECT COALESCE(-sum(delta), 0)::text FROM journal WHERE ledger_account LIKE 'averi.issued:%'", []),
    case al_gateway:get("/v1/averi") of
        {ok, #{<<"supply">> := Supply, <<"invariant_ok">> := Inv}} ->
            #{ok => S =:= Supply andalso Inv, ledger_outstanding => S, chain_supply => Supply, invariant_ok => Inv};
        {error, _, C, _} -> #{ok => false, error => C}
    end.

%%--------------------------------------------------------------------
%% Helpers

%% µAVERi = kWh = euros / (euros per kWh), rounded half up:
%% cents/100 / (micro/1e6) = cents * 10000 / micro.
kwh_for(Cents, Micro) -> (Cents * 10000 * 2 + Micro) div (Micro * 2).

chain(Kind, PId, Path, Body, Caller, Update) ->
    case al_gateway:post(Path, Body) of
        {ok, Outcome} ->
            Op = record_op(Kind, PId, null, Caller, fun(Q, _) -> Update(Q) end),
            al_operation:outcome(Op, Outcome),
            {ok, 200, al_operation:view(Op)};
        Err -> Err
    end.

record_op(Kind, PId, Amt, Caller, Also) ->
    Op = al_util:uuid(),
    al_db:tx(fun(Q) ->
        {ok, 1} = Q("INSERT INTO operations (operation_id, kind, participant_id, amount, state, caller) "
                    "VALUES ($1::text::uuid, $2, $3::text::uuid, $4, 'submitted', $5)", [Op, atom_to_binary(Kind), PId, Amt, Caller]),
        {ok, _} = Also(Q, Op),
        ok = al_audit:log(Q, Caller, <<"averi.", (atom_to_binary(Kind))/binary>>, Op, null, #{participant_id => PId}),
        ok
    end),
    Op.

investor(Id) ->
    case catch al_db:query("SELECT 1 FROM averi_investors WHERE participant_id = $1::text::uuid", [Id]) of
        {ok, [_]} -> {ok, Id};
        _ -> none
    end.

project(Id) when is_binary(Id) ->
    case al_db:query("SELECT company_id::text, active FROM averi_projects WHERE project_id = $1", [Id]) of
        {ok, [{C, A}]} -> {ok, #{company_id => C, active => A}};
        {ok, []} -> none
    end;
project(_) -> none.

valid_project_id(P) when is_binary(P), byte_size(P) >= 1, byte_size(P) =< 64 -> re:run(P, "^[A-Za-z0-9._-]+$") =/= nomatch;
valid_project_id(_) -> false.

%% Euros as integer cents; a price as integer micro-euros per kWh.
cents(N) when is_integer(N), N > 0 -> {ok, N * 100};
cents(B) when is_binary(B) -> fixed(B, 2);
cents(F) when is_float(F), F > 0 -> fixed(float_to_binary(F, [{decimals, 2}]), 2);
cents(_) -> error.

micro(N) when is_integer(N), N > 0 -> {ok, N * 1000000};
micro(B) when is_binary(B) -> fixed(B, 6);
micro(F) when is_float(F), F > 0 -> fixed(float_to_binary(F, [{decimals, 6}]), 6);
micro(_) -> error.

fixed(B, Places) ->
    case re:run(B, "^(\\d{1,12})(?:\\.(\\d{1," ++ integer_to_list(Places) ++ "}))?$", [{capture, all_but_first, binary}]) of
        {match, [I]} -> positive(binary_to_integer(I) * pow10(Places));
        {match, [I, F]} -> positive(binary_to_integer(I) * pow10(Places) + binary_to_integer(F) * pow10(Places - byte_size(F)));
        nomatch -> error
    end.

positive(N) when N > 0 -> {ok, N};
positive(_) -> error.

pow10(0) -> 1;
pow10(N) -> 10 * pow10(N - 1).

pos(N) when is_integer(N), N > 0 -> {ok, N};
pos(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N > 0 -> {ok, N}; _ -> error end;
pos(_) -> error.

micro_to_bin(M) -> iolist_to_binary(io_lib:format("~B.~6..0B", [M div 1000000, M rem 1000000])).
cents_to_bin(C) -> iolist_to_binary(io_lib:format("~B.~2..0B", [C div 100, C rem 100])).
averi(Micro) -> iolist_to_binary(io_lib:format("~B.~6..0B", [Micro div 1000000, Micro rem 1000000])).
