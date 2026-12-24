%%%-------------------------------------------------------------------
%%% @doc The Ledger's API v1 (docs/AVERATO_LEDGER_SPEC.md §10). Callers carry
%%% Core JWTs: companies act for their own participants; business-unit
%%% services for the participants they name; `service.meters' alone submits
%%% meter readings; platform admins register producers and consumers. Every
%%% POST needs an Idempotency-Key. Amounts are integers of µAVER (= µkWh).
%%% @end
%%%-------------------------------------------------------------------
-module(al_api).

-export([autosettle_view/1, autosettle_set/1, autosettle_line/1]).
-export([bulk_create/1, support_open/1, support_mine/1, support_case/1, support_write/1, support_close/1, support_queue/1, support_queue_case/1, support_key_create/1, support_keys/1, support_person_add/1, support_person_remove/1, company_open/1, company_verify/1, support_key_revoke/1, support_reply/1, support_state/1, recovery_view/1, recovery_status/1, recovery_contacts/1, recovery_cancel/1, recovery_ask/1, recovery_confirm/1, key_change/1, firm_signers/1, account_move/1, report_create/1, report_list/1, report_return/1, report_decline/1, risk_flags/1, risk_review/1, admin_reports/1, admin_report_close/1, payroll_create/1, payroll_list/1, payroll_update/1, payroll_runs/1, payroll_approve/1, payroll_skip/1, bulk_list/1, bulk_view/1, bulk_fund/1, bulk_cancel/1]).
-export([offline_open/1, offline_fund/1, offline_release_request/1, offline_release/1, offline_purse/1, offline_redeem/1, offline_redeemed/1,
         ring_create/1, ring_view/1, ring_rename/1, ring_admit/1, ring_member_state/1, ring_members/1, votes_propose/1, votes_list/1, votes_get/1, votes_prepare/1, votes_cast/1,
         sessions_open/1, sessions_pay/1, sessions_voucher/1, sessions_reclaim/1, sessions_cancel/1, sessions_close/1, sessions_list/1,
         credit_line_view/1, agents_pay/1, rings_bring_out/1, rings_holders/1, chain_contracts/1, rings_balances/1, agents_mine/1, agents_ceiling/1, agents_topup/1, agents_bring_back/1,
         energy_bill/1, energy_consumption/1, essential_credit/1, investment_headroom/1, credit_line/1, credit_draw/1, credit_repay/1,
         health/1, correction/1, status/1, status_page/1, status_js/1, status_css/1, incident_open/1, incident_update/1, create_participant/1, participant/1, my_participants/1, activity/1, statements/1, statement/1, set_name/1, citizen_challenge/1, citizen_session/1, verify_own_signature/1, wallet_link_challenge/1, wallet_link/1, balance/1, entries/1,
         set_producer/1, set_consumer/1, reading/1, transfer/1, settle/1, limits/1,
         policy/1, propose_rule/1, credit/1, charge/1,
         kwh_price/1, set_kwh_price/1, averi_project/1, averi_investor/1, averi_purchase/1, averi_purchase_get/1,
         averi_paid/1, averi_cancel/1, averi_retire/1, averi_holdings/1,
         operation/1, sign/1, cancel/1, events/1, payment_request_create/1, payment_request/1, checkout/1, merchant_key_create/1, merchant_keys/1, merchant_key_revoke/1, payment_request_by_code/1,
         payment_request_cancel/1, payment_request_refund/1, payment_requests/1, set_trader/1, trader/1, trader_customers/1, trader_energy/1, trader_meters/1, trader_export/1, desk_start/1, desk_collect/1, desk_show/1, desk_decide/1, attestation_create/1, attestations_mine/1, market_step/1, market_deal/1, agent_challenge/1, agent_open/1, attestation_revoke/1, attestation_issuer/1, exchange_price/1, exchange_producers/1, sales_account/1, buy/1, sell/1,
         exchange_orders/1, exchange_order/1, exchange_action/1, exchange_deliver/1, monitoring/1, reconciliations/1, admin_participants/1, subscribe/1, unsubscribe/1, rotate/1, subscriptions/1, members/1, member_add/1, member_remove/1,
         producer_energy/1, producer_meters/1, producer_consumers/1, producer_export/1, admin_chain/1, reconcile/1, admin_audit/1]).

health(_) -> al_util:json(200, #{status => ok}).

%% The public status page (P-13).
status(_) -> al_util:json(200, al_status:public()).
status_page(_) -> {status, 200, #{<<"content-type">> => <<"text/html; charset=utf-8">>, <<"cache-control">> => <<"no-cache">>}, al_status:page("index.html")}.
status_js(_) -> {status, 200, #{<<"content-type">> => <<"text/javascript; charset=utf-8">>, <<"cache-control">> => <<"no-cache">>}, al_status:page("status.js")}.
status_css(_) -> {status, 200, #{<<"content-type">> => <<"text/css; charset=utf-8">>, <<"cache-control">> => <<"no-cache">>}, al_status:page("status.css")}.
correction(#{auth_data := C} = Req) ->
    admin_post(Req, C, fun(B) -> reply(al_recon:correct(maps:get(<<"reason">>, B, null), maps:get(<<"lines">>, B, null), al_auth:caller(C))) end).
incident_open(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_status:incident(B, al_auth:caller(C))) end).
incident_update(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    admin_post(Req, C, fun(B) -> reply(al_status:update(binary_to_integer(Id), B, al_auth:caller(C))) end).

%%--------------------------------------------------------------------
%% Participants and balances

create_participant(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        Allowed = admin_or_service(C) orelse own_agent(C, B),
        case Allowed of
            true -> reply(al_participant:create(B#{<<"merchant_id">> => merchant_for(C, B)}, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

participant(Req) -> with_visible(Req, fun(P) -> al_util:json(200, P) end).

%% Correct a participant's full name: an admin, a service, or the company itself.
set_name(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) ->
        case al_participant:find(Id) of
            {ok, P} -> case may_act(C, P) of
                           true -> reply(al_participant:set_name(Id, B, al_auth:caller(C)));
                           false -> forbidden()
                       end;
            none -> not_found()
        end
    end).

%% Citizens: a one-time sign-in text for their wallet, then a session for
%% its signature (al_citizen). Public: there is no token yet.
citizen_challenge(Req) -> reply(al_citizen:challenge(al_util:body(Req))).
citizen_session(Req) -> reply(al_citizen:session(al_util:body(Req))).

%% Whether the caller's own wallet signed a text (a person's session only; never a desk's).
verify_own_signature(#{auth_data := C} = Req) ->
    case {al_auth:citizen(C), al_auth:desk_company(C)} of
        {P, undefined} when P =/= undefined ->
            B = al_util:body(Req),
            reply(al_citizen:verify_own(P, maps:get(<<"message">>, B, null), maps:get(<<"signature">>, B, null)));
        _ -> forbidden()
    end.

%% A platform service opens a person's account with the person's wallet
%% signature (al_citizen:link): services only.
wallet_link_challenge(#{auth_data := C} = Req) ->
    case al_auth:service(C) of
        undefined -> forbidden();
        _ -> post(Req, fun(B) -> reply(al_citizen:link_challenge(B, al_auth:caller(C))) end)
    end.
wallet_link(#{auth_data := C} = Req) ->
    case al_auth:service(C) of
        undefined -> forbidden();
        _ -> post(Req, fun(B) -> reply(al_citizen:link(B, al_auth:caller(C))) end)
    end.

%% A company user's own participants (its company account, its agents,
%% machines), or a citizen's own account: what the portal starts from.
my_participants(#{auth_data := C}) ->
    case {al_auth:citizen(C), al_auth:merchant_id(C)} of
        {P, _} when P =/= undefined ->
            al_util:json(200, #{participants => [X#{previous_accounts => al_recovery:previous(P)} || {ok, X} <- [al_participant:find(P)]],
                                companies => [Co#{verified => maps:get(verified, al_company:view(Id)),
                                                     %% for the energy desk's sign-in: only a producer or trader can open one
                                                     producer => energy_role_of(Id) =:= <<"producer">>, trader => al_trader:is_trader(Id)}
                                              || #{participant_id := Id} = Co <- al_members:companies(P)]});
        {_, undefined} -> al_util:json(200, #{participants => []});
        {_, M} ->
            {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE merchant_id = $1::text::uuid ORDER BY created_at", [M]),
            al_util:json(200, #{participants => [P || {Id} <- Rows, {ok, P} <- [al_participant:find(Id)]]})
    end.

energy_role_of(Id) -> case al_participant:find(Id) of {ok, #{energy_role := R}} -> R; _ -> null end.

balance(Req) ->
    with_visible(Req, fun(#{account := A, energy_role := R} = P) ->
        {ok, [{Pending}]} = al_db:query("SELECT COALESCE(sum(amount), 0)::text FROM operations WHERE participant_id = $1::text::uuid "
                                        "AND kind IN ('transfer', 'settle', 'credit', 'charge', 'sell', 'exchange_delivery') "
                                        "AND state IN ('awaiting_signature', 'submitted', 'included')",
                                        [maps:get(participant_id, P)]),
        al_util:json(200, maps:merge(#{participant_id => maps:get(participant_id, P), account => A,
                                       available => integer_to_binary(al_recon:balance(A)), pending_out => Pending},
                                     case R of <<"consumer">> -> #{energy_debt => integer_to_binary(al_recon:debt(A))}; _ -> #{} end))
    end).

entries(Req) ->
    with_visible(Req, fun(#{account := A}) ->
        Limit = min(max(al_util:int_qs(Req, <<"limit">>, 50), 1), 500),
        After = al_util:int_qs(Req, <<"after">>, 0),
        {ok, Rows} = al_db:query("SELECT j.line_id, j.ledger_account, j.delta::text, o.operation_id::text, o.kind, o.purpose, o.tx_hash, "
                                 "o.height, j.created_at FROM journal j JOIN operations o USING (operation_id) "
                                 "WHERE j.ledger_account IN ($1, 'energy.debt:' || $1) AND j.line_id > $2 ORDER BY j.line_id LIMIT $3",
                                 [A, After, Limit]),
        al_util:json(200, #{entries => [#{line_id => L, ledger_account => Acc, delta => D, operation_id => Op, kind => K, purpose => Pu,
                                          tx_hash => H, height => Ht, at => al_util:ts(At)}
                                        || {L, Acc, D, Op, K, Pu, H, Ht, At} <- Rows]})
    end).

%% Everything that happened, or still has to, to a participant's AVER and
%% AVERi (docs/AVERATO_TRANSACTIONS_INTERFACE.md §6).
activity(#{auth_data := C} = Req) ->
    with_visible(Req, fun(P) ->
        F = maps:from_list([{K, V} || K <- [from, to, kind, state, q, before],
                                       V <- [al_util:qs(Req, atom_to_binary(K))], V =/= undefined]),
        Limit = al_util:int_qs(Req, <<"limit">>, 50),
        al_util:json(200, al_activity:list(P, F#{limit => Limit}, may_act(C, P)))
    end).

%% Monthly statements (P-4): the months, and one month as JSON, CSV or PDF.
statements(Req) -> with_visible(Req, fun(P) -> al_util:json(200, al_statement:months(P)) end).

statement(#{bindings := #{<<"month">> := M}} = Req) ->
    with_visible(Req, fun(P) ->
        case al_statement:month(P, M) of
            {ok, S} ->
                File = <<"averato-statement-", M/binary>>,
                case al_util:qs(Req, <<"format">>) of
                    <<"csv">> -> download(<<"text/csv; charset=utf-8">>, <<File/binary, ".csv">>, al_statement:csv(S));
                    <<"pdf">> -> download(<<"application/pdf">>, <<File/binary, ".pdf">>, al_statement:pdf(S));
                    _ -> al_util:json(200, S#{lines := [L#{amount := integer_to_binary(A), balance := integer_to_binary(B),
                                                           energy_debt_change := integer_to_binary(D)}
                                                        || #{amount := A, balance := B, energy_debt_change := D} = L <- maps:get(lines, S)],
                                              opening_balance := integer_to_binary(maps:get(opening_balance, S)),
                                              closing_balance := integer_to_binary(maps:get(closing_balance, S)),
                                              received := integer_to_binary(maps:get(received, S)),
                                              paid := integer_to_binary(maps:get(paid, S)),
                                              energy_owed_opening := integer_to_binary(maps:get(energy_owed_opening, S)),
                                              energy_owed_closing := integer_to_binary(maps:get(energy_owed_closing, S))})
                end;
            Err -> reply(Err)
        end
    end).

download(Type, Name, Body) ->
    {status, 200, #{<<"content-type">> => Type, <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, "\"">>,
                    <<"cache-control">> => <<"private, no-store">>}, Body}.

%%--------------------------------------------------------------------
%% Energy

set_producer(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_operation:set_producer(B, al_auth:caller(C))) end).
%% A consumer and its meter: a platform admin, or the regulated energy trader that links a person to a meter (owner,
%% 19 Dec 2026: Averato Energy Trading, role service.energy-trader). Producers stay the admin's.
set_consumer(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        Trader = maps:get(<<"trader_id">>, B, null),
        Allowed = case Trader of
            null -> al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"energy-trader">>;
            _ ->
                %% a registered trader's owner or operator (from its Messenger, or its desk opened for that trader)
                al_trader:is_trader(Trader) andalso
                    (al_auth:is_admin(C) orelse
                     (lists:member(al_auth:desk_company(C), [undefined, Trader]) andalso al_auth:citizen(C) =/= undefined andalso
                      lists:member(al_members:role(al_auth:citizen(C), Trader), [owner, operator])))
        end,
        case Allowed of
            true -> reply(al_operation:set_consumer(B, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

%% Electricity traders (al_trader, migration 0033): registered by a platform admin; seen by their own members.
set_trader(#{auth_data := C} = Req) ->
    case al_auth:is_admin(C) of
        true -> post(Req, fun(B) -> reply(al_trader:register(B, al_auth:caller(C))) end);
        false -> forbidden()
    end.

with_trader(Req, Fun) ->
    with_visible(Req, fun(#{participant_id := Id}) ->
        case al_trader:is_trader(Id) of
            true -> Fun(Id);
            false -> al_util:problem(404, not_a_trader, <<"this participant is not a registered trader">>)
        end
    end).

trader(Req) -> with_trader(Req, fun(T) -> al_util:json(200, al_trader:view(T)) end).
trader_customers(Req) -> with_trader(Req, fun(T) -> al_util:json(200, #{customers => al_trader:customers(T)}) end).
trader_meters(Req) -> with_trader(Req, fun(T) -> al_util:json(200, #{meters => al_trader:meters(T)}) end).
trader_energy(Req) ->
    with_trader(Req, fun(T) ->
        {From, To} = hours(Req),
        Step = case al_util:qs(Req, <<"step">>) of <<"day">> -> day; _ -> hour end,
        al_util:json(200, (al_trader:energy(T, From, To, Step))#{participant_id => T})
    end).
trader_export(#{bindings := #{<<"name">> := Name}} = Req) ->
    with_trader(Req, fun(T) ->
        Format = case al_util:qs(Req, <<"format">>) of <<"csv">> -> csv; _ -> json end,
        case al_trader:export(T, Name, hours(Req), Format) of
            {ok, json, Rows} -> al_util:json(200, #{export => Name, rows => Rows});
            {ok, csv, Csv} ->
                {status, 200, #{<<"content-type">> => <<"text/csv; charset=utf-8">>,
                                <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, ".csv\"">>}, Csv};
            Err -> reply(Err)
        end
    end).

%% Signing in to the energy desk with the Messenger (al_desk): the desk starts and collects (no account); a member
%% sees and decides from its own Messenger session (never from a desk session).
desk_start(_Req) -> reply(al_desk:start()).
desk_collect(#{bindings := #{<<"id">> := Id}} = Req) -> reply(al_desk:collect(Id, maps:get(<<"secret">>, al_util:body(Req), null))).
desk_show(#{auth_data := C, bindings := #{<<"id">> := Id}}) ->
    case al_auth:citizen(C) =/= undefined andalso al_auth:desk_company(C) =:= undefined of
        true -> reply(al_desk:show(Id));
        false -> forbidden()
    end.
desk_decide(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    case al_auth:citizen(C) =/= undefined andalso al_auth:desk_company(C) =:= undefined of
        true -> post(Req, fun(B) -> reply(al_desk:decide(Id, al_auth:citizen(C), maps:get(<<"participant_id">>, B, null),
                                                         maps:get(<<"approve">>, B, false) =:= true)) end);
        false -> forbidden()
    end.

reading(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        case al_auth:service(C) =:= <<"meters">> orelse al_auth:is_admin(C) of
            true -> reply(al_operation:reading(B, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

%%--------------------------------------------------------------------
%% Payments

transfer(#{auth_data := C} = Req) -> acting(Req, C, <<"from">>, fun(B) -> al_operation:transfer(B, al_auth:caller(C)) end).
%% A citizen settles its own debt: the participant comes from its session when the body names none. The answer also
%% says what comes from the person's money and what is drawn from the essential credit line (none until that line
%% exists), the figures the signed text names (averato_payment_rings docs/OPERATION_TEXTS.md).
settle(#{auth_data := C} = Req) ->
    post(Req, fun(B0) ->
        B = case {maps:is_key(<<"participant_id">>, B0), al_auth:citizen(C)} of
                {false, Own} when Own =/= undefined -> B0#{<<"participant_id">> => Own};
                _ -> B0
            end,
        case al_participant:find(maps:get(<<"participant_id">>, B, <<>>)) of
            {ok, P} -> case may_act(C, P) of
                           true -> reply(al_operation:settle(B, al_auth:caller(C)));
                           false -> forbidden()
                       end;
            none -> reply(al_operation:settle(B, al_auth:caller(C)))
        end
    end).

%% Interest-free credit lines (TR-033 to TR-035): opened by the admin; drawn by a firm, repaid by the member.
credit_line(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_operation:set_line(B, al_auth:caller(C))) end).
credit_draw(#{auth_data := C} = Req) -> acting(Req, C, <<"participant_id">>, fun(B) -> al_operation:credit_draw(B, al_auth:caller(C)) end).
credit_repay(#{auth_data := C} = Req) -> acting(Req, C, <<"participant_id">>, fun(B) -> al_operation:credit_repay(B, al_auth:caller(C)) end).

%%--------------------------------------------------------------------
%% A person's own view of the rings (al_rings): its own participant for a citizen, or ?participant_id= for an
%% admin, a service or the company itself.

energy_bill(Req) -> own_view(Req, fun al_rings:bill/1).

%% The Agent Ring (al_agents): the person's own view and operations; ?participant_id= / participant_id for a company
%% or an admin.
rings_balances(Req) -> own_view(Req, fun al_agents:balances/1).

%% This chain's contract addresses (public: they are on the chain), so a phone can tell which contract a prepared
%% transaction calls. AverToken and AgentToken share function ids for transfer, transfer_call and set_limits; only
%% the address says whether AVER or AT moves.
chain_contracts(_Req) ->
    case al_gateway:get("/v1/chain/contracts") of
        {ok, C} -> al_util:json(200, C);
        _ -> al_util:problem(503, gateway, <<"the chain is not reachable">>)
    end.
agents_mine(Req) -> own_view(Req, fun al_agents:mine/1).
agents_ceiling(Req) -> own_op(Req, fun al_agents:set_ceiling/3).
agents_topup(Req) -> own_op(Req, fun al_agents:topup/3).
agents_bring_back(Req) -> own_op(Req, fun al_agents:bring_back/3).
agents_pay(Req) -> own_op(Req, fun al_agents:pay/3).
rings_bring_out(Req) -> own_op(Req, fun al_agents:bring_out/3).

%%--------------------------------------------------------------------
%% Voting in the Consumer Ring (al_vote): admins keep the register and open proposals; a person votes, with its own
%% wallet, from its own session; a ballot is shown only to the ring's members, never to an operator.
%% The ring's creator (recorded once by an admin) admits and verifies members from its own session (owner, 16 Dec).
ring_create(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_vote:create_ring(B, al_auth:caller(C))) end).
ring_view(#{auth_data := C}) ->
    case {al_vote:ring(), al_auth:citizen(C) =/= undefined orelse admin_or_service(C)} of
        {_, false} -> forbidden();
        {none, true} -> al_util:problem(404, no_ring, <<"this ring has no creator recorded yet">>);
        {R, true} -> al_util:json(200, R)
    end.
%% The ring's name: its creator (at most once in 30 days) or a platform admin; the number never changes.
ring_rename(#{auth_data := C} = Req) ->
    case {al_auth:citizen(C), al_auth:is_admin(C)} of
        {undefined, true} -> post(Req, fun(B) -> reply(al_vote:rename_ring(B, admin, al_auth:caller(C))) end);
        {undefined, false} -> forbidden();
        {Me, _} -> post(Req, fun(B) -> reply(al_vote:rename_ring(B, {creator, Me}, <<"citizen:", Me/binary>>)) end)
    end.
ring_admit(#{auth_data := C} = Req) -> as_creator(Req, C, fun(B, Me) -> al_vote:admit(B, Me) end).
ring_member_state(#{auth_data := C} = Req) -> as_creator(Req, C, fun(B, Me) -> al_vote:set_member(B, Me) end).
ring_members(#{auth_data := C}) ->
    case al_auth:citizen(C) =/= undefined andalso al_vote:member_of(al_auth:citizen(C)) of
        true -> reply(al_vote:members(C));
        false -> forbidden()
    end.

%% Offline payments (al_offline): the owner's purse from its own session (or acting as its company); a note redeemed
%% by any authenticated caller holding it.
%% Bulk payments and payroll (P-3): the payer's own batch, its funding and cancellation; a payout follows by itself.
bulk_create(Req) -> own_op(Req, fun al_bulk:create/3).
bulk_list(Req) -> own_view(Req, fun al_bulk:list/1).
bulk_view(#{bindings := #{<<"id">> := Id}} = Req) -> own_view(Req, fun(P) -> al_bulk:view(P, Id) end).
bulk_fund(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_bulk:fund(P, B#{<<"batch_id">> => Id}, C) end).
bulk_cancel(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_bulk:cancel(P, B#{<<"batch_id">> => Id}, C) end).
payroll_create(Req) -> own_op(Req, fun al_payroll:create/3).
%% Account security (al_recovery): recovery through trusted contacts, the person's own key change, a company's signers.
recovery_view(Req) -> own_view(Req, fun al_recovery:view/1).
recovery_status(#{bindings := #{<<"wallet">> := W}}) -> reply(al_recovery:public_status(W)).
recovery_contacts(Req) -> own_op(Req, fun al_recovery:set_contacts/3).
recovery_cancel(Req) -> own_op(Req, fun al_recovery:cancel/3).
recovery_ask(Req) -> own_op(Req, fun al_recovery:ask/3).
recovery_confirm(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_recovery:confirm(P, B#{<<"request_id">> => Id}, C) end).
key_change(Req) -> own_op(Req, fun al_recovery:change_key/3).
firm_signers(#{auth_data := C} = Req) -> managing(Req, C, fun(P, B) -> al_recovery:set_signers(P, B, al_auth:caller(C)) end).
account_move(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> admin_post(Req, C, fun(_) -> reply(al_recovery:move(Id, al_auth:caller(C))) end).
report_create(Req) -> own_op(Req, fun al_payment_report:create/3).
%% Customer support (al_support): the person's own cases; support's queue.
support_open(Req) -> own_op(Req, fun al_support:open/3).
support_mine(Req) -> own_view(Req, fun al_support:mine/1).
support_case(#{bindings := #{<<"id">> := Id}} = Req) -> own_view(Req, fun(P) -> al_support:view(P, Id) end).
support_write(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_support:write(P, B#{<<"case_id">> => Id}, C) end).
support_close(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_support:close(P, B#{<<"case_id">> => Id}, C) end).
support_queue(#{auth_data := C} = Req) -> supporting(C, fun() -> reply(al_support:queue(al_util:qs(Req, <<"state">>))) end).
support_queue_case(#{auth_data := C, bindings := #{<<"id">> := Id}}) -> supporting(C, fun() -> reply(al_support:case_for_support(Id, al_auth:caller(C))) end).
support_reply(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) -> supporting(C, fun() -> reply(al_support:reply(Id, B, al_auth:caller(C))) end) end).
support_state(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) -> supporting(C, fun() -> reply(al_support:set_state(Id, B, al_auth:caller(C))) end) end).
supporting(C, Fun) -> case al_auth:is_support(C) of true -> Fun(); false -> forbidden() end.
%% A person opens its own company (al_company, P-10); a platform admin verifies it.
company_open(#{auth_data := C} = Req) ->
    case al_auth:citizen(C) of
        undefined -> forbidden();
        Me -> post(Req, fun(B) -> {ok, P} = al_participant:find(Me), reply(al_company:open(P, B, al_auth:caller(C))) end)
    end.
company_verify(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> admin_post(Req, C, fun(_) -> reply(al_company:verify(Id, al_auth:caller(C))) end).
support_person_add(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_support:add_person(maps:get(<<"participant_id">>, B, <<>>), al_auth:caller(C))) end).
support_person_remove(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> admin_post(Req, C, fun(_) -> reply(al_support:remove_person(Id, al_auth:caller(C))) end).
support_key_create(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_support_key:create(B, al_auth:caller(C))) end).
support_keys(#{auth_data := C}) -> admin(C, fun() -> reply(al_support_key:list()) end).
support_key_revoke(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> admin_post(Req, C, fun(_) -> reply(al_support_key:revoke(Id, al_auth:caller(C))) end).
report_list(Req) -> own_view(Req, fun al_payment_report:list/1).
report_return(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_payment_report:return(P, B#{<<"report_id">> => Id}, C) end).
report_decline(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_payment_report:decline(P, B#{<<"report_id">> => Id}, C) end).
risk_flags(#{auth_data := C} = Req) -> admin(C, fun() -> reply(al_risk:list(al_util:qs(Req, <<"state">>))) end).
risk_review(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    admin_post(Req, C, fun(B) -> reply(al_risk:review(binary_to_integer(Id), B, al_auth:caller(C))) end).
admin_reports(#{auth_data := C} = Req) -> admin(C, fun() -> reply(al_payment_report:admin_list(al_util:qs(Req, <<"state">>))) end).
admin_report_close(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    admin_post(Req, C, fun(B) -> reply(al_payment_report:close(Id, B, al_auth:caller(C))) end).
payroll_list(Req) -> own_view(Req, fun al_payroll:list/1).
payroll_update(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_payroll:update(P, B#{<<"schedule_id">> => Id}, C) end).
payroll_runs(Req) -> own_view(Req, fun al_payroll:runs/1).
payroll_approve(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_payroll:approve(P, B#{<<"run_id">> => Id}, C) end).
payroll_skip(#{bindings := #{<<"id">> := Id}} = Req) -> own_op(Req, fun(P, B, C) -> al_payroll:skip(P, B#{<<"run_id">> => Id}, C) end).

%% Automatic bill settlement (P-2): the consumer's own instruction and line choice, and the chain's view of them.
autosettle_view(Req) -> own_view(Req, fun al_autosettle:view/1).
autosettle_set(Req) -> own_op(Req, fun al_autosettle:set/3).
autosettle_line(Req) -> own_op(Req, fun al_autosettle:line/3).
offline_open(Req) -> own_op(Req, fun al_offline:open/3).
offline_fund(Req) -> own_op(Req, fun al_offline:fund/3).
offline_release_request(Req) -> own_op(Req, fun al_offline:release_request/3).
offline_release(Req) -> own_op(Req, fun al_offline:release/3).
offline_purse(Req) -> own_view(Req, fun al_offline:view/1).
offline_redeemed(Req) -> own_op(Req, fun al_offline:redeemed/3).
offline_redeem(#{auth_data := C} = Req) -> post(Req, fun(B) -> reply(al_offline:redeem(B, al_auth:caller(C))) end).

%% Only the ring's creator, from its own (wallet-signed) session, admits members or changes their state.
as_creator(Req, C, Fun) ->
    case {al_auth:citizen(C), al_vote:creator()} of
        {undefined, _} -> forbidden();
        {Me, Me} -> post(Req, fun(B) -> reply(Fun(B, Me)) end);
        _ -> al_util:problem(403, not_the_creator, <<"only the ring's creator admits and verifies its members">>)
    end.
votes_propose(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_vote:propose(B, al_auth:caller(C))) end).
votes_list(#{auth_data := C}) -> with_voter(C, fun(Who) -> reply(al_vote:list(Who)) end).
votes_get(#{auth_data := C, bindings := #{<<"id">> := Id}}) -> with_voter(C, fun(Who) -> reply(al_vote:get(Id, Who)) end).
votes_prepare(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> as_citizen(Req, C, fun(P, B) -> al_vote:prepare(Id, P, B) end).
votes_cast(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) -> as_citizen(Req, C, fun(P, B) -> al_vote:cast(Id, P, B) end).

%% A citizen sees as a member (its own register entries); an admin or a service as an operator (no ballots).
with_voter(C, Fun) ->
    case {al_auth:citizen(C), admin_or_service(C)} of
        {undefined, true} -> Fun(operator);
        {undefined, false} -> forbidden();
        {Pid, _} -> Fun({member, Pid})
    end.

%% Only a person's own session casts its ballot (an agent or an operator never votes for anyone, GV-06).
as_citizen(Req, C, Fun) ->
    case al_auth:citizen(C) of
        undefined -> forbidden();
        Pid -> post(Req, fun(B) -> case al_participant:find(Pid) of {ok, P} -> reply(Fun(P, B)); none -> not_found() end end)
    end.
%% Metered compute sessions in AT (al_sessions): the principal (or an own-key agent itself) opens, pays, gets a voucher
%% for a Ledger-held agent, reclaims or cancels; the provider closes; anyone of them lists its own.
sessions_open(Req) -> own_op(Req, fun al_sessions:open/3).
sessions_pay(Req) -> own_op(Req, fun al_sessions:pay/3).
sessions_voucher(Req) -> own_op(Req, fun al_sessions:voucher/3).
sessions_reclaim(Req) -> own_op(Req, fun al_sessions:reclaim/3).
sessions_cancel(Req) -> own_op(Req, fun al_sessions:cancel/3).
sessions_close(Req) -> own_op(Req, fun al_sessions:close/3).
sessions_list(Req) -> own_view(Req, fun(P) -> al_sessions:list(P, al_util:qs(Req, <<"agent_id">>)) end).
rings_holders(#{auth_data := C} = Req) ->
    admin_post(Req, C, fun(B) ->
        case al_participant:find(maps:get(<<"participant_id">>, B, <<>>)) of
            {ok, P} -> reply(al_agents:allow_holder(P, maps:get(<<"allowed">>, B, true)));
            none -> al_util:problem(404, participant_not_found, <<"no such participant">>)
        end
    end).

own_op(#{auth_data := C} = Req, Fun) ->
    post(Req, fun(B) ->
        Id = case al_auth:citizen(C) of undefined -> maps:get(<<"participant_id">>, B, undefined); Own -> for_company(Own, maps:get(<<"participant_id">>, B, undefined)) end,
        case Id =/= undefined andalso al_participant:find(Id) of
            {ok, P} -> case may_act(C, P) of true -> reply(Fun(P, B, al_auth:caller(C))); false -> forbidden() end;
            _ -> not_found()
        end
    end).
energy_consumption(Req) ->
    Days = min(max(al_util:int_qs(Req, <<"days">>, 30), 1), 400),
    own_view(Req, fun(P) -> al_rings:consumption(P, Days) end).
essential_credit(Req) -> own_view(Req, fun al_rings:essential_credit/1).
credit_line_view(Req) -> own_view(Req, fun al_rings:line/1).
investment_headroom(Req) -> own_view(Req, fun al_rings:headroom/1).

own_view(#{auth_data := C} = Req, Fun) ->
    Id = case al_auth:citizen(C) of
             undefined -> al_util:qs(Req, <<"participant_id">>);
             Own -> for_company(Own, al_util:qs(Req, <<"participant_id">>))
         end,
    case Id =/= undefined andalso al_participant:find(Id) of
        {ok, P} -> case admin_or_service(C) orelse own(C, P) of true -> reply(Fun(P)); false -> not_found() end;
        _ -> not_found()
    end.

%% An agent's limits are set by its owner company.
limits(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        case al_participant:find(maps:get(<<"participant_id">>, B, <<>>)) of
            {ok, #{owner_id := O}} when O =/= null ->
                {ok, Owner} = al_participant:find(O),
                case may_act(C, Owner) of
                    true -> reply(al_operation:limits(B, al_auth:caller(C)));
                    false -> forbidden()
                end;
            _ -> reply(al_operation:limits(B, al_auth:caller(C)))
        end
    end).

%%--------------------------------------------------------------------
%% The policy (spec §8)

policy(_) -> al_util:json(200, #{rules => al_policy:list()}).

propose_rule(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_policy:propose(B, al_auth:caller(C))) end).

%% A credit from a funded pool, applied by the rule's source service.
credit(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        case admin_or_service(C) of
            true -> reply(al_policy:credit(B, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

%% A charge: the participant pays the rule's beneficiary.
charge(#{auth_data := C} = Req) -> acting(Req, C, <<"participant_id">>, fun(B) -> al_policy:charge(B, al_auth:caller(C)) end).

%%--------------------------------------------------------------------
%% AVERi (spec §7b)

kwh_price(_) -> al_util:json(200, #{price => al_averi:price()}).

set_kwh_price(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_averi:set_price(B, al_auth:caller(C))) end).

averi_project(#{auth_data := C} = Req) -> admin_post(Req, C, fun(B) -> reply(al_averi:set_project(B, al_auth:caller(C))) end).

%% The Investment Platform (identity check and investor test done) or an admin.
averi_investor(#{auth_data := C} = Req) ->
    post(Req, fun(B) -> investment_or_admin(C, fun() -> reply(al_averi:verify_investor(B, al_auth:caller(C))) end) end).

%% The Investment Platform for its investor, a company for itself, or an admin.
averi_purchase(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        Allowed = al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"investment">> orelse
                  case al_participant:find(maps:get(<<"investor_id">>, B, <<>>)) of
                      {ok, P} -> own(C, P) andalso al_auth:can_write(C);
                      none -> false
                  end,
        case Allowed of true -> reply(al_averi:purchase(B, al_auth:caller(C))); false -> forbidden() end
    end).

averi_purchase_get(#{auth_data := C, bindings := #{<<"id">> := Id}}) ->
    case al_averi:find_purchase(Id) of
        none -> not_found();
        #{investor_id := Inv} = P ->
            Visible = al_auth:is_admin(C) orelse lists:member(al_auth:service(C), [<<"investment">>, <<"payments">>]) orelse
                      case al_participant:find(Inv) of {ok, Pm} -> own(C, Pm); none -> false end,
            case Visible of true -> al_util:json(200, P); false -> not_found() end
    end.

%% Averato Payments (or an admin) confirms the euros reached the project's company.
averi_paid(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) ->
        case al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"payments">> of
            true -> reply(al_averi:paid(Id, B, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

averi_cancel(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(_) -> investment_or_admin(C, fun() -> reply(al_averi:cancel(Id, al_auth:caller(C))) end) end).

%% VClaw has entered the shares in the book of partners (or refunded): VClaw
%% itself, or the Investment Platform on VClaw's issue_close there.
averi_retire(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        case al_auth:is_vclaw(C) orelse al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"investment">> of
            true -> reply(al_averi:retire(B, al_auth:caller(C)));
            false -> forbidden()
        end
    end).

averi_holdings(Req) -> with_visible(Req, fun(P) -> al_util:json(200, al_averi:holdings(P)) end).

investment_or_admin(C, Fun) ->
    case al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"investment">> of
        true -> Fun();
        false -> forbidden()
    end.

operation(#{auth_data := C, bindings := #{<<"id">> := Id}}) ->
    case al_operation:find(Id) of
        {ok, #{caller := Caller, participant_id := P} = O} ->
            Visible = al_auth:is_admin(C) orelse al_auth:caller(C) =:= Caller orelse
                      case al_participant:find(P) of {ok, Pm} -> may_act(C, Pm); _ -> false end,
            case Visible of
                true -> al_util:json(200, maps:without([gateway_op, caller], O));
                false -> not_found()
            end;
        none -> not_found()
    end.

sign(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) -> reply(al_operation:sign(Id, maps:get(<<"signature">>, B, null), signer(C, Id))) end).

%% Who signs: the caller that prepared it; for a company signed by several members (FirmAuth), any member who may act
%% for it adds its own signature (the gateway checks each against the company's signers).
signer(C, Op) ->
    case {al_auth:citizen(C), al_operation:find(Op)} of
        {Cit, {ok, #{participant_id := PId}}} when Cit =/= undefined ->
            case al_participant:find(PId) of
                {ok, #{type := <<"company">>} = P} -> case may_act(C, P) of true -> {member, al_auth:caller(C)}; false -> who(C) end;
                _ -> who(C)
            end;
        _ -> who(C)
    end.

cancel(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(_) -> reply(al_operation:cancel(Id, who(C))) end).

%%--------------------------------------------------------------------
%% Events and administration

events(#{auth_data := C} = Req) ->
    Viewer = case {al_auth:is_admin(C), al_auth:service(C), al_auth:merchant_id(C)} of
        _ when is_map_key(<<"support_ai">>, C) -> {service, <<"support">>};    % the support eAgent: support's events only
        {true, _, _} -> admin;
        {_, S, _} when S =/= undefined -> {service, S};
        {_, _, M} when M =/= undefined -> {merchant, M};
        _ -> none
    end,
    case Viewer of
        none -> forbidden();
        _ -> al_util:json(200, #{events => al_outbox:feed(Viewer, al_util:int_qs(Req, <<"after">>, 0), al_util:int_qs(Req, <<"limit">>, 100))})
    end.

%% Webhook subscriptions to the events the caller may see (as in Averato
%% Payments): signed X-Averato-Signature, in order, at least once.
subscribe(#{auth_data := C} = Req) ->
    post(Req, fun(B) ->
        case {maps:get(<<"url">>, B, null), owner_of(C, maps:get(<<"payee_id">>, B, undefined))} of
            {_, none} -> forbidden();
            {U, Owner} when is_binary(U) ->
                Secret = binary:encode_hex(crypto:strong_rand_bytes(24), lowercase),
                Types = case is_map_key(<<"checkout_payee">>, C) of        % a merchant key: payment requests only
                            true -> [<<"ledger.payment_request.paid">>];
                            false -> maps:get(<<"event_types">>, B, [])
                        end,
                {ok, [{Id}]} = al_db:query("INSERT INTO webhook_subscriptions (owner, url, event_types, secret, last_event_id) "
                                           "VALUES ($1, $2, $3, $4, COALESCE((SELECT max(event_id) FROM outbox), 0)) RETURNING subscription_id",
                                           [Owner, U, Types, Secret]),
                al_util:json(201, #{subscription_id => Id, secret => Secret,
                                    note => <<"the secret is shown once; verify X-Averato-Signature with it">>});
            _ -> al_util:problem(400, url_required, <<"url is required">>)
        end
    end).

unsubscribe(#{bindings := #{<<"id">> := IdB}, auth_data := C} = Req) ->
    case catch al_db:query("UPDATE webhook_subscriptions SET active = false WHERE subscription_id = $1 AND owner = $2",
                           [binary_to_integer(IdB), owner_of(C, al_util:qs(Req, <<"payee_id">>))]) of
        {ok, 1} -> al_util:json(200, #{deleted => true});
        _ -> not_found()
    end.

%% The caller's webhook subscriptions (never their secrets).
subscriptions(#{auth_data := C} = Req) ->
    case owner_of(C, al_util:qs(Req, <<"payee_id">>)) of
        none -> forbidden();
        Owner ->
            {ok, Rows} = al_db:query("SELECT subscription_id, url, array_to_string(event_types, ','), active, failures, created_at "
                                     "FROM webhook_subscriptions WHERE owner = $1 ORDER BY subscription_id", [Owner]),
            al_util:json(200, #{subscriptions => [#{subscription_id => Id, url => U, event_types => [T || T <- binary:split(Ts, <<",">>, [global]), T =/= <<>>],
                                                    active => A, failures => F, created_at => al_util:ts(At)} || {Id, U, Ts, A, F, At} <- Rows]})
    end.

rotate(#{bindings := #{<<"id">> := IdB}, auth_data := C} = Req) ->
    post(Req, fun(B) ->
        Secret = binary:encode_hex(crypto:strong_rand_bytes(24), lowercase),
        case catch al_db:query("UPDATE webhook_subscriptions SET secret = $3 WHERE subscription_id = $1 AND owner = $2",
                               [binary_to_integer(IdB), owner_of(C, maps:get(<<"payee_id">>, B, undefined)), Secret]) of
            {ok, 1} -> al_util:json(200, #{secret => Secret});
            _ -> not_found()
        end
    end).

owner_of(#{<<"checkout_merchant">> := M}) -> <<"merchant:", M/binary>>;    % a merchant key: its company's events
owner_of(C) -> owner_of(C, undefined).

%% A person who owns a company acts for it by naming one of its payees (payee_id).
owner_of(#{<<"checkout_merchant">> := M}, _) -> <<"merchant:", M/binary>>;
owner_of(#{<<"support_ai">> := true}, _) -> <<"service:support">>;           % the support eAgent: support's events
owner_of(C, PayeeId) when PayeeId =/= undefined ->
    case {al_auth:citizen(C), al_participant:find(PayeeId)} of
        {Cit, {ok, #{merchant_id := M} = P}} when Cit =/= undefined, M =/= null ->
            case may_manage(C, P) of true -> <<"merchant:", M/binary>>; false -> none end;
        {undefined, _} -> owner_of(C);
        _ -> none
    end;
owner_of(C, undefined) ->
    case {al_auth:is_admin(C), al_auth:service(C), al_auth:merchant_id(C)} of
        {true, _, _} -> <<"admin">>;
        {_, S, _} when S =/= undefined -> <<"service:", S/binary>>;
        {_, _, M} when M =/= undefined -> <<"merchant:", M/binary>>;
        _ -> none
    end.

%%--------------------------------------------------------------------
%% The Producer desk (docs/AVERATO_PRODUCER_DESK.md §8)

%% ?from=&to= as dates (YYYY-MM-DD, UTC, inclusive) or hours; default the last day.
producer_energy(Req) ->
    with_producer(Req, fun(P) ->
        {From, To} = hours(Req),
        Step = case al_util:qs(Req, <<"step">>) of <<"day">> -> day; _ -> hour end,
        al_util:json(200, (al_producer:energy(maps:get(participant_id, P), From, To, Step))#{participant_id => maps:get(participant_id, P)})
    end).

producer_meters(Req) -> with_producer(Req, fun(P) -> al_util:json(200, #{meters => al_producer:meters(P)}) end).

producer_consumers(Req) -> with_producer(Req, fun(P) -> al_util:json(200, #{consumers => al_producer:consumers(P)}) end).

producer_export(#{bindings := #{<<"name">> := Name}} = Req) ->
    with_producer(Req, fun(P) ->
        Format = case al_util:qs(Req, <<"format">>) of <<"csv">> -> csv; _ -> json end,
        case al_producer:export(P, Name, hours(Req), Format) of
            {ok, json, Rows} -> al_util:json(200, #{export => Name, rows => Rows});
            {ok, csv, Csv} ->
                {status, 200, #{<<"content-type">> => <<"text/csv; charset=utf-8">>,
                                <<"content-disposition">> => <<"attachment; filename=\"", Name/binary, ".csv\"">>}, Csv};
            Err -> reply(Err)
        end
    end).

with_producer(Req, Fun) ->
    with_visible(Req, fun(#{energy_role := <<"producer">>} = P) -> Fun(P);
                         (_) -> al_util:problem(404, not_a_producer, <<"this participant is not a registered producer">>) end).

hours(Req) ->
    Now = al_producer:now_hour(),
    H = fun(K, Default, End) ->
            case al_util:qs(Req, K) of
                undefined -> Default;
                V -> case re:run(V, "^(\\d{4})-(\\d{2})-(\\d{2})$", [{capture, all_but_first, list}]) of
                         {match, [Y, Mo, D]} ->
                             Days = calendar:date_to_gregorian_days(list_to_integer(Y), list_to_integer(Mo), list_to_integer(D))
                                    - calendar:date_to_gregorian_days(1970, 1, 1),
                             Days * 24 + case End of true -> 23; false -> 0 end;
                         nomatch -> case catch binary_to_integer(V) of N when is_integer(N) -> N; _ -> Default end
                     end
            end
        end,
    {H(<<"from">>, Now - 24, false), H(<<"to">>, Now, true)}.

%%--------------------------------------------------------------------
%% Buying AVER from producers and selling it back (spec §7a, al_exchange)

exchange_price(_) -> al_util:json(200, #{price => al_exchange:price()}).

exchange_producers(_) -> al_util:json(200, #{producers => al_exchange:producers()}).

sales_account(#{auth_data := C} = Req) -> acting(Req, C, <<"producer_id">>, fun(B) -> al_exchange:sales_account(B, al_auth:caller(C)) end).
buy(#{auth_data := C} = Req) -> acting(Req, C, <<"participant_id">>, fun(B) -> al_exchange:buy(B, al_auth:caller(C)) end).
sell(#{auth_data := C} = Req) -> acting(Req, C, <<"participant_id">>, fun(B) -> al_exchange:sell(B, al_auth:caller(C)) end).

%% ?participant_id=: the orders where it buys, sells or is the producer.
exchange_orders(#{auth_data := C} = Req) ->
    case al_participant:find(case al_util:qs(Req, <<"participant_id">>) of undefined -> <<>>; V -> V end) of
        {ok, P} -> case admin_or_service(C) orelse own(C, P) of
                       true -> al_util:json(200, #{orders => al_exchange:list(P)});
                       false -> not_found()
                   end;
        none -> not_found()
    end.

exchange_order(#{auth_data := C, bindings := #{<<"id">> := Id}}) ->
    case al_exchange:find(Id) of
        #{participant_id := A, producer_id := B} = O ->
            case admin_or_service(C) orelse lists:any(fun(X) -> case al_participant:find(X) of {ok, P} -> own(C, P); none -> false end end, [A, B]) of
                true -> al_util:json(200, O);
                false -> not_found()
            end;
        none -> not_found()
    end.

%% paid and decline by the producer; confirm by the seller; resolve by an admin.
exchange_action(#{auth_data := C, bindings := #{<<"id">> := Id, <<"action">> := Action}} = Req) ->
    post(Req, fun(B) ->
        case al_exchange:find(Id) of
            none -> not_found();
            #{participant_id := Seller, producer_id := Producer} ->
                Acts = fun(Who) -> case al_participant:find(Who) of {ok, P} -> may_act(C, P); none -> false end end,
                case Action of
                    <<"paid">> -> when_true(Acts(Producer), fun() -> reply(al_exchange:mark_paid(Id, al_auth:caller(C))) end);
                    <<"decline">> -> when_true(Acts(Producer), fun() -> reply(al_exchange:decline(Id, al_auth:caller(C))) end);
                    <<"received">> -> when_true(Acts(Producer), fun() -> reply(al_exchange:received(Id, al_auth:caller(C))) end);
                    <<"confirm">> -> when_true(Acts(Seller), fun() -> reply(al_exchange:confirm(Id, al_auth:caller(C))) end);
                    <<"resolve">> -> admin(C, fun() -> reply(al_exchange:resolve(Id, maps:get(<<"to">>, B, null), al_auth:caller(C))) end);
                    _ -> not_found()
                end
        end
    end).

%% An admin delivers a paid purchase again (e.g. after refilling the sales account).
exchange_deliver(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    admin_post(Req, C, fun(_) -> reply(al_exchange:deliver(Id, al_auth:caller(C))) end).

when_true(true, Fun) -> Fun();
when_true(false, _) -> forbidden().

%%--------------------------------------------------------------------
%% Payment requests (al_payment_request): asked by the payee (its own
%% account, or a service for a machine's), read by anyone signed in (the
%% payer's app), withdrawn by the payee.

payment_request_create(#{auth_data := C} = Req) ->
    case al_auth:checkout_payee(C) of
        undefined -> acting(Req, C, <<"payee_id">>, fun(B) -> al_payment_request:create(B, al_auth:caller(C)) end);
        Payee -> post(Req, fun(B) ->                          % a merchant key: its own payee only
                     case maps:get(<<"payee_id">>, B, Payee) of
                         Payee -> reply(al_payment_request:create(B#{<<"payee_id">> => Payee}, al_auth:caller(C)));
                         _ -> forbidden()
                     end
                 end)
    end.

payment_request(#{auth_data := C, bindings := #{<<"id">> := Id}}) -> request_view(C, al_payment_request:find(Id)).

payment_request_by_code(#{auth_data := C, bindings := #{<<"code">> := Code}}) -> request_view(C, al_payment_request:by_code(Code)).

request_view(_, none) -> not_found();
request_view(C, #{request_id := Id, payee := #{participant_id := P}} = R) ->
    case al_auth:checkout_payee(C) of
        Other when Other =/= undefined, Other =/= P -> not_found();
        Mine ->
            %% The payee's own side (its members, its merchant key) also sees what was refunded, and each refund.
            Payee = Mine =:= P orelse case al_participant:find(P) of {ok, Pp} -> admin_or_service(C) orelse own(C, Pp); _ -> false end,
            al_util:json(200, case Payee of true -> maps:merge(R, al_payment_request:refunds(Id)); false -> R end)
    end.

%% A payee's requests, newest first (al_payment_request:list/2): GET /v1/payment-requests?participant_id=…&state=paid&limit=50.
%% A merchant key lists only its own payee's.
payment_requests(#{auth_data := C} = Req) ->
    Opts = #{state => case al_util:qs(Req, <<"state">>) of undefined -> <<"paid">>; S -> S end,
             limit => max(1, min(200, al_util:int_qs(Req, <<"limit">>, 50)))},
    case lists:member(maps:get(state, Opts), [<<"open">>, <<"paid">>, <<"expired">>, <<"cancelled">>, <<"paying">>, <<"all">>]) of
        false -> al_util:problem(400, bad_state, <<"state: open, paid, expired, cancelled, paying or all">>);
        true ->
            case al_auth:checkout_payee(C) of
                undefined -> own_view(Req, fun(#{participant_id := P}) -> {ok, 200, al_payment_request:list(P, Opts)} end);
                P -> al_util:json(200, al_payment_request:list(P, Opts))
            end
    end.

%% The hosted payment page's view of a request (P-9): public, by its unguessable id; what the customer sees before
%% paying, and where to return after.
checkout(#{bindings := #{<<"id">> := Id}}) ->
    case al_payment_request:find(Id) of
        none -> not_found();
        #{state := S, success_url := Ok} = R ->
            al_util:json(200, (maps:with([request_id, short_code, amount, purpose, items, state, expires_at, paid_at, cancel_url], R))#{
                payee => maps:with([name, type], maps:get(payee, R)),
                success_url => case S of <<"paid">> -> Ok; _ -> null end})
    end.

%% Merchant keys (al_merchant_key, P-9): the company's owner or operator, for one of its payees.
merchant_key_create(#{auth_data := C} = Req) ->
    managing(Req, C, fun(P, B) -> al_merchant_key:create(P, B#{caller => al_auth:caller(C)}) end).

merchant_keys(#{auth_data := C} = Req) ->
    case al_participant:find(case al_util:qs(Req, <<"payee_id">>) of undefined -> <<>>; Id -> Id end) of
        {ok, P} -> case may_manage(C, P) of true -> reply(al_merchant_key:list(P)); false -> forbidden() end;
        none -> not_found()
    end.

merchant_key_revoke(#{auth_data := C, bindings := #{<<"id">> := K}} = Req) ->
    managing(Req, C, fun(P, _) -> al_merchant_key:revoke(P, K, al_auth:caller(C)) end).

%% A POST for the company named by payee_id (or participant_id), by whoever may manage it.
managing(Req, C, Fun) ->
    post(Req, fun(B) ->
        case al_participant:find(maps:get(<<"payee_id">>, B, maps:get(<<"participant_id">>, B, <<>>))) of
            {ok, P} -> case may_manage(C, P) of true -> reply(Fun(P, B)); false -> forbidden() end;
            none -> not_found()
        end
    end).

%% Company members (al_members): seen by its members, managed by its owners or an admin.
members(#{auth_data := C, bindings := #{<<"id">> := Id}}) ->
    case al_participant:find(Id) of
        {ok, P} -> case admin_or_service(C) orelse own(C, P) of true -> reply(al_members:list(P)); false -> not_found() end;
        none -> not_found()
    end.

member_add(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    managing(Req, C, fun(P, B) -> al_members:add(P, B, al_auth:caller(C)) end, Id).

member_remove(#{auth_data := C, bindings := #{<<"id">> := Id, <<"person">> := Person}} = Req) ->
    managing(Req, C, fun(P, _) -> al_members:remove(P, Person, al_auth:caller(C)) end, Id).

managing(Req, C, Fun, Id) ->
    post(Req, fun(B) ->
        case al_participant:find(Id) of
            {ok, P} -> case may_manage(C, P) of true -> reply(Fun(P, B)); false -> forbidden() end;
            none -> not_found()
        end
    end).

%% A refund of a paid request: by its payee (or a service acting for it, e.g. Averato Vending
%% for a machine's account); to whoever paid, whom the caller never learns.
payment_request_refund(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(B) ->
        case al_payment_request:find(Id) of
            none -> not_found();
            #{payee := #{participant_id := P}} ->
                case al_participant:find(P) of
                    {ok, Pp} -> case may_act(C, Pp) of true -> reply(al_payment_request:refund(Id, B, al_auth:caller(C))); false -> forbidden() end;
                    none -> not_found()
                end
        end
    end).

payment_request_cancel(#{auth_data := C, bindings := #{<<"id">> := Id}} = Req) ->
    post(Req, fun(_) ->
        case al_payment_request:find(Id) of
            none -> not_found();
            #{payee := #{participant_id := P}} ->
                case al_participant:find(P) of
                    {ok, Pp} -> case may_act(C, Pp) orelse al_auth:checkout_payee(C) =:= P of
                                    true -> reply(al_payment_request:cancel(Id, al_auth:caller(C)));
                                    false -> forbidden()
                                end;
                    none -> not_found()
                end
        end
    end).

%% Technical health for TechUpgrade's monitoring (service.monitoring) and admins.
monitoring(#{auth_data := C}) ->
    case al_auth:is_admin(C) orelse al_auth:service(C) =:= <<"monitoring">> of
        true -> al_util:json(200, al_monitoring:status());
        false -> forbidden()
    end.

admin_chain(#{auth_data := C}) ->
    admin(C, fun() ->
        case al_gateway:get("/v1/chain") of
            {ok, Chain} -> al_util:json(200, Chain#{<<"ledger_issued">> => integer_to_binary(al_recon:issued()),
                                                   <<"averi">> => al_averi:reconcile()});
            Err -> reply(Err)
        end
    end).

reconcile(#{auth_data := C} = Req) -> admin_post(Req, C, fun(_) -> al_util:json(200, al_recon:run(al_auth:caller(C))) end).

%% The last reconciliations, newest first.
reconciliations(#{auth_data := C} = Req) ->
    admin(C, fun() ->
        {ok, Rows} = al_db:query("SELECT reconciliation_id, ok, height, differences::text, created_at FROM reconciliations "
                                 "ORDER BY reconciliation_id DESC LIMIT $1", [min(max(al_util:int_qs(Req, <<"limit">>, 20), 1), 200)]),
        al_util:json(200, #{reconciliations => [#{reconciliation_id => Id, ok => Ok, height => H, at => al_util:ts(At),
                                                  differences => jsx:decode(D, [return_maps])} || {Id, Ok, H, D, At} <- Rows]})
    end).

%% Participants, for the operator: ?type=, ?energy_role=, ?q= (external id or account).
admin_participants(#{auth_data := C} = Req) ->
    admin(C, fun() ->
        Q = case al_util:qs(Req, <<"q">>) of undefined -> null; V -> <<"%", V/binary, "%">> end,
        {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE ($1::text IS NULL OR type = $1) "
                                 "AND ($2::text IS NULL OR energy_role = $2) AND ($3::text IS NULL OR external_id ILIKE $3 OR account ILIKE $3) "
                                 "ORDER BY created_at DESC LIMIT 200",
                                 [nullable(al_util:qs(Req, <<"type">>)), nullable(al_util:qs(Req, <<"energy_role">>)), Q]),
        al_util:json(200, #{participants => [P || {Id} <- Rows, {ok, P} <- [al_participant:find(Id)]]})
    end).

nullable(undefined) -> null;
nullable(V) -> V.

admin_audit(#{auth_data := C}) ->
    admin(C, fun() ->
        case al_audit:verify() of
            ok -> al_util:json(200, #{ok => true});
            {broken, Id} -> al_util:json(200, #{ok => false, broken_at => Id})
        end
    end).

%%--------------------------------------------------------------------
%% Helpers

post(Req, Fun) -> al_idem:wrap(Req, fun() -> Fun(al_util:body(Req)) end).

admin_post(Req, C, Fun) -> post(Req, fun(B) -> admin(C, fun() -> Fun(B) end) end).

admin(C, Fun) ->
    case al_auth:is_admin(C) of
        true -> Fun();
        false -> forbidden()
    end.

%% A POST acting for the participant named by Field; a citizen who names none acts for itself (as /settlements does).
acting(Req, C, Field, Fun) ->
    post(Req, fun(B0) ->
        B = case {maps:is_key(Field, B0), al_auth:citizen(C)} of
                {false, Own} when Own =/= undefined -> B0#{Field => Own};
                _ -> B0
            end,
        case al_participant:find(maps:get(Field, B, <<>>)) of
            {ok, P} -> case may_act(C, P) of true -> reply(Fun(B)); false -> forbidden() end;
            none -> reply(Fun(B))                              % reports participant_not_found
        end
    end).

with_visible(#{auth_data := C, bindings := #{<<"id">> := Id}}, Fun) ->
    case al_participant:find(Id) of
        {ok, P} -> case admin_or_service(C) orelse own(C, P) of true -> Fun(P); false -> not_found() end;
        none -> not_found()
    end.

may_act(C, #{participant_id := Id} = P) ->
    admin_or_service(C) orelse
        case al_auth:citizen(C) of
            undefined -> own(C, P) andalso al_auth:can_write(C);
            Cit -> Cit =:= Id orelse owned_by(Id, Cit) orelse lists:member(al_members:role(Cit, Id), [owner, operator])
        end.
%% A person acts for itself; for a company only as one of its members (al_members). Any other participant_id is
%% ignored, as before (C3).
for_company(Own, For) when is_binary(For), For =/= Own ->
    case al_members:role(Own, For) of none -> Own; _ -> For end;
for_company(Own, _) -> Own.

%% The company's own setup (merchant keys, webhooks, members): an admin, the company's owner in the portal, or a person
%% who is one of its owners (al_members).
may_manage(C, #{participant_id := Id} = P) ->
    al_auth:is_admin(C) orelse
        case al_auth:citizen(C) of
            undefined -> own(C, P) andalso al_auth:is_owner(C);
            Cit -> al_members:role(Cit, Id) =:= owner
        end.
%% Its own: a company user's company, or a citizen's own account.
own(C, #{participant_id := Id, merchant_id := M}) ->
    case al_auth:citizen(C) of
        undefined -> M =/= null andalso al_auth:merchant_id(C) =:= M;
        Citizen -> Citizen =:= Id orelse owned_by(Id, Citizen) orelse al_members:role(Citizen, Id) =/= none
    end.
%% A person acts for their own agent: prepares its steps (only the agent's key signs them).
owned_by(Id, Owner) -> case al_participant:find(Id) of {ok, #{owner_id := Owner}} -> true; _ -> false end.
admin_or_service(C) -> al_auth:is_admin(C) orelse al_auth:service(C) =/= undefined.

%% A company user may create agents and machines for its own company.
own_agent(C, B) ->
    lists:member(maps:get(<<"type">>, B, null), [<<"agent">>, <<"machine">>]) andalso al_auth:can_write(C) andalso
        case al_participant:find(maps:get(<<"owner_id">>, B, <<>>)) of
            {ok, O} -> own(C, O);
            none -> false
        end.

merchant_for(C, B) ->
    case al_auth:merchant_id(C) of
        undefined -> maps:get(<<"merchant_id">>, B, null);
        M -> M
    end.

who(C) ->
    case al_auth:is_admin(C) of
        true -> admin;
        false -> {caller, al_auth:caller(C)}
    end.

reply({ok, Status, Body}) -> al_util:json(Status, Body);
reply({error, S, Code, Detail}) -> al_util:problem(S, Code, Detail).

forbidden() -> al_util:problem(403, forbidden, <<"not allowed for this caller">>).
not_found() -> al_util:problem(404, not_found, <<"not found">>).

%% The marketplace (al_market): a party acts for its own account, signed by its wallet.
market_step(#{auth_data := C, bindings := #{<<"step">> := S}} = Req) ->
    acting(Req, C, <<"participant_id">>, fun(B) -> al_market:act(S, B, al_auth:caller(C)) end).
market_deal(#{bindings := #{<<"ref">> := R}}) -> reply(al_market:deal(R)).

%% A person's own agent (al_agent_account): only a citizen, for their own account.
agent_challenge(#{auth_data := C} = Req) ->
    case al_auth:citizen(C) of
        undefined -> forbidden();
        Me -> post(Req, fun(B) -> reply(al_agent_account:challenge(Me, B)) end)
    end.
agent_open(#{auth_data := C} = Req) ->
    case al_auth:citizen(C) of
        undefined -> forbidden();
        Me -> post(Req, fun(B) -> reply(al_agent_account:open(Me, B, al_auth:caller(C))) end)
    end.

%% Operator attestations (al_attest): only a citizen, for its own account.
attestation_create(#{auth_data := C} = Req) ->
    case al_auth:citizen(C) of undefined -> forbidden(); P -> post(Req, fun(B) -> reply(al_attest:request(P, B)) end) end.
attestations_mine(#{auth_data := C}) ->
    case al_auth:citizen(C) of undefined -> forbidden(); P -> reply(al_attest:mine(P)) end.
attestation_revoke(#{auth_data := C, bindings := #{<<"sha">> := Sha}} = Req) ->
    case al_auth:citizen(C) of undefined -> forbidden(); P -> post(Req, fun(_) -> reply(al_attest:revoke(P, Sha)) end) end.
attestation_issuer(_) ->
    case al_attest:issuer() of
        {ok, I} -> al_util:json(200, I#{<<"what">> => <<"ledger-participant">>, <<"mirrors">> => [list_to_binary(M) || M <- al_attest:mirrors()]});
        _ -> al_util:problem(503, issuer_unavailable, <<"the key process is not reachable">>)
    end.
