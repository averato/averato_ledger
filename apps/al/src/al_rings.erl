%%%-------------------------------------------------------------------
%%% @doc A person's own view of the Payment Rings (averato_payment_rings
%%% docs/MESSENGER_AND_RINGS.md §7, docs/INVESTMENT_AGENT.md §3b): the
%%% electricity bill, consumption by day, the essential credit line and the
%%% investment headroom, for the signed-in participant only (C3). Amounts in
%%% µAVER (= µkWh) as decimal strings.
%%%
%%% Everything is read from final operations and the journal, as the
%%% Producer desk is (al_producer), and from the chain's own flags:
%%%   * restricted (EnergyMint restricted()): debt from an earlier cycle; no
%%%     new credit and no bridging (a household's deliveries still create AVER,
%%%     C8). In this view `status: blocked' and `blocked: true' mean restricted.
%%%   * supply_stop (EnergyMint blocked()): the producer's relay should stop
%%%     the supply. Never true for a household (owner's decision C8).
%%%
%%% essential_cover/1 is the one place the essential-first figure is
%%% computed (electricity owed now + expected for the rest of the cycle);
%%% every answer that carries it uses it.
%%% @end
%%%-------------------------------------------------------------------
-module(al_rings).

-export([bill/1, consumption/2, essential_credit/1, line/1, headroom/1, essential_cover/1]).

%% The share of a household's balance above its essential cover it may invest per period (P-125, owner ID-1).
-define(INVESTABLE_PCT, 20).

%% This cycle's electricity.
bill(#{energy_role := <<"consumer">>, account := A} = P) ->
    case chain(A) of
        unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
        Chain -> bill(P, Chain)
    end;
bill(_) -> not_a_consumer().

bill(#{account := A} = P, Chain) ->
    Cycle = al_producer:cycle_hours(),
    Now = al_producer:now_hour(),
    Start = (Now div Cycle) * Cycle,
    Debt = al_recon:debt(A),
    #{rest := Rest, this_cycle := ThisCycle} = cover(P, Cycle, Now, Start, Debt),
    %% The chain keeps one debt and the cycle of its oldest unpaid part. Split it for the person: what this cycle's
    %% metered hours added, and what is left from earlier cycles (settlements pay the oldest first).
    Overdue = case maps:get(<<"overdue">>, Chain, null) of
                  O when is_binary(O) -> min(Debt, binary_to_integer(O));     % the contract's own figure (EnergyMint overdue_of)
                  _ -> max(0, Debt - ThisCycle)                               % an older contract: worked out here
              end,
    {ok, [{Settled}]} = al_db:query("SELECT COALESCE(-sum(j.delta), 0)::text FROM journal j JOIN operations o USING (operation_id) "
                                    "WHERE j.ledger_account = 'energy.debt:' || $1 AND o.kind = 'settle' AND o.state = 'final' "
                                    "AND j.delta < 0 AND o.updated_at >= to_timestamp($2)", [A, Start * 3600]),
    Restricted = maps:get(<<"restricted">>, Chain, maps:get(<<"blocked">>, Chain, false)) =:= true,
    Household = maps:get(<<"household">>, Chain, null),
    SupplyStop = Debt > 0 andalso maps:get(<<"blocked">>, Chain, false) =:= true andalso Household =/= true,
    DebtCycle = case maps:get(<<"consumer">>, Chain, null) of
                    #{<<"debt_cycle">> := DC} when Debt > 0 -> int(DC);
                    _ -> null
                end,
    Due = case DebtCycle of
              null -> iso((Start + Cycle) * 3600);
              _ -> iso((DebtCycle + 1) * Cycle * 3600)
          end,
    OverdueFrom = case {Overdue, DebtCycle} of
                      {0, _} -> null;
                      {_, null} -> null;
                      {_, DCy} -> #{cycle_from => iso(DCy * Cycle * 3600), cycle_to => iso((DCy + 1) * Cycle * 3600)}
                  end,
    Producer = case maps:get(producer_id, P, null) of
                   null -> null;
                   PId -> case al_participant:find(PId) of {ok, Pr} -> #{name => al_participant:name_of(Pr)}; none -> null end
               end,
    {ok, 200, #{cycle => iso(Start * 3600), cycle_from => iso(Start * 3600), cycle_to => iso((Start + Cycle) * 3600),
                cycle_hours => Cycle, due => Due,
                owed => integer_to_binary(Debt), expected_rest => integer_to_binary(Rest),
                %% owed = this_cycle + overdue; overdue_cycle: the cycle the oldest unpaid part comes from (null if none)
                this_cycle => integer_to_binary(min(Debt, ThisCycle)), overdue => integer_to_binary(Overdue),
                overdue_cycle => OverdueFrom,
                essential_cover => integer_to_binary(Debt + Rest),
                settled => integer_to_binary(binary_to_integer(Settled)),
                status => if Debt =:= 0 -> <<"settled">>; Restricted -> <<"blocked">>; true -> <<"open">> end,
                blocked => Restricted, household => Household, supply_stop => SupplyStop,
                producer => Producer, meter => maps:get(meter_key, P, null)}}.

%% Consumption by UTC day over the last Days days: what the meter read, the part matched with the producer's output
%% in the same hour (the only part that became AVER and debt), and the rest.
consumption(#{energy_role := <<"consumer">>, participant_id := Id, account := A}, Days) ->
    From = (al_producer:now_hour() div 24 - Days + 1) * 24,
    {ok, Rows} = al_db:query("SELECT r.hour / 24 AS day, sum(r.amount)::text, "
                             "COALESCE(sum(j.delta), 0)::text FROM meter_readings r "
                             "LEFT JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account = 'energy.debt:' || $2 "
                             "WHERE r.participant_id = $1::text::uuid AND r.kind = 'consumption' AND r.hour >= $3 "
                             "GROUP BY 1 ORDER BY 1", [Id, A, From]),
    {ok, 200, #{days => [begin
                             Read = binary_to_integer(R), Matched = min(Read, binary_to_integer(M)),
                             #{day => iso_day(D), kwh => kwh(Matched), kwh_matched => kwh(Matched), kwh_unmatched => kwh(Read - Matched)}
                         end || {D, R, M} <- Rows]}};
consumption(_, _) -> not_a_consumer().

%% The household's essential credit line (S-13, P-118): interest-free, used only for electricity. `days' says what it
%% covers: its limit in days of the household's own consumption over the last 30 days.
essential_credit(P) ->
    case al_operation:line_of(P) of
        #{<<"kind">> := <<"essential">>, <<"limit">> := L, <<"drawn">> := D} ->
            Daily = daily_use(P),
            {ok, 200, #{limit => bin(L), drawn => bin(D), room => integer_to_binary(max(0, int(L) - int(D))),
                        days => case Daily of 0 -> null; _ -> int(L) div Daily end, only_for => <<"electricity">>}};
        unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
        _ -> {error, 404, <<"no_essential_credit">>, <<"no essential credit line is open for this participant">>}
    end.

%% The participant's credit line, whichever kind (a firm's or a household's essential one): interest-free, no fee, no
%% schedule (OD-2). An essential line is used only for electricity, through settlements.
line(P) ->
    case al_operation:line_of(P) of
        #{<<"kind">> := K, <<"limit">> := L, <<"drawn">> := D} ->
            {ok, 200, #{kind => K, limit => bin(L), drawn => bin(D), room => integer_to_binary(max(0, int(L) - int(D))),
                        interest_free => true, fee => <<"0">>,
                        only_for => case K of <<"essential">> -> <<"electricity">>; _ -> null end}};
        unavailable -> {error, 503, <<"CHAIN_UNAVAILABLE">>, <<"the chain did not answer; try again">>};
        _ -> {error, 404, <<"no_credit_line">>, <<"no credit line is open for this participant">>}
    end.

%% How much the person may invest now (I-6). No IT exists yet, so used_this_period is 0.
headroom(#{account := A} = P) ->
    Balance = al_recon:balance(A),
    Cover = case maps:get(energy_role, P, null) of <<"consumer">> -> essential_cover(P); _ -> 0 end,
    CreditDrawn = max(0, al_recon:sum_of(<<"credit:", A/binary>>)), Used = 0,
    Headroom = max(0, max(0, Balance - Cover - CreditDrawn) * ?INVESTABLE_PCT div 100 - Used),
    {{Y, Mo, _}, _} = calendar:universal_time(),
    {ok, 200, #{balance => integer_to_binary(Balance), essential_cover => integer_to_binary(Cover),
                credit_drawn => integer_to_binary(CreditDrawn), investable_pct => ?INVESTABLE_PCT,
                period => iolist_to_binary(io_lib:format("~4..0b-~2..0b", [Y, Mo])),
                used_this_period => integer_to_binary(Used), headroom => integer_to_binary(Headroom)}}.

%% The essential-first figure: electricity owed now + expected for the rest of the cycle. The one place it is computed.
essential_cover(#{account := A} = P) ->
    Cycle = al_producer:cycle_hours(),
    Now = al_producer:now_hour(),
    Debt = al_recon:debt(A),
    #{rest := Rest} = cover(P, Cycle, Now, (Now div Cycle) * Cycle, Debt),
    Debt + Rest.

%% What is still expected this cycle: the cycle's matched consumption so far, per hour reported, times the hours left.
cover(#{participant_id := Id, account := A}, Cycle, Now, Start, _Debt) ->
    {ok, [{Del, Hours}]} = al_db:query("SELECT COALESCE(sum(j.delta), 0)::text, count(DISTINCT r.hour) FROM meter_readings r "
                                       "JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account = 'energy.debt:' || $2 "
                                       "WHERE r.participant_id = $1::text::uuid AND r.kind = 'consumption' AND r.hour >= $3",
                                       [Id, A, Start]),
    Left = max(0, Start + Cycle - Now - 1),
    Rest = case Hours of 0 -> 0; _ -> binary_to_integer(Del) * Left div Hours end,
    #{rest => Rest, this_cycle => binary_to_integer(Del)}.

daily_use(P) -> al_operation:daily_use(P).

bin(B) when is_binary(B) -> B;
bin(I) when is_integer(I) -> integer_to_binary(I).

chain(A) -> case al_gateway:get("/v1/accounts/" ++ binary_to_list(A)) of {ok, M} -> M; _ -> unavailable end.

not_a_consumer() -> {error, 404, <<"not_a_consumer">>, <<"no electricity is metered for this participant">>}.

int(B) when is_binary(B) -> binary_to_integer(B);
int(I) when is_integer(I) -> I.

iso(Seconds) -> list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}])).
iso_day(D) -> {Date, _} = calendar:system_time_to_universal_time(D * 86400, second),
              {Y, M, Dd} = Date, iolist_to_binary(io_lib:format("~4..0b-~2..0b-~2..0b", [Y, M, Dd])).
kwh(Micro) -> iolist_to_binary(io_lib:format("~b.~6..0b", [Micro div 1000000, Micro rem 1000000])).
