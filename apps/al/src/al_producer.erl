%%%-------------------------------------------------------------------
%%% @doc What the Producer desk shows (docs/AVERATO_PRODUCER_DESK.md §3, §8):
%%% a producer's energy, its meters, its consumers and exports. Everything
%%% is read from final operations and the journal, so it agrees with the
%%% reconciliation. Energy in µkWh (= µAVER); hours since 1970 UTC.
%%%   * energy: per hour or day, produced, delivered inside the ecosystem
%%%     (the matched part that created AVER) and unused;
%%%   * meters: the producer's and its consumers' meters, with the last
%%%     hour received and the hours missing from the last two days;
%%%   * consumers: delivered this cycle, open debt, due date, status
%%%     (settled, open, blocked);
%%%   * exports: energy and account movements, as JSON or CSV.
%%% @end
%%%-------------------------------------------------------------------
-module(al_producer).

-export([energy/4, meters/1, meter/2, consumers/1, consumer_rows/1, export/4, now_hour/0, cycle_hours/0, iso/1]).

-define(GAP_WINDOW, 48).        % hours checked for missing readings

now_hour() -> erlang:system_time(second) div 3600.

%% [#{hour, start, produced, delivered, unused}] for hours From..To, by
%% hour or by day.
energy(P, From, To, Step) ->
    {ok, Prod} = al_db:query("SELECT r.hour, r.amount::text FROM meter_readings r JOIN operations o USING (operation_id) "
                             "WHERE r.kind = 'production' AND r.participant_id = $1::text::uuid AND o.state = 'final' "
                             "AND r.hour BETWEEN $2 AND $3", [P, From, To]),
    {ok, Del} = al_db:query("SELECT r.hour, sum(j.delta)::text FROM meter_readings r "
                            "JOIN participants c ON c.participant_id = r.participant_id "
                            "JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account LIKE 'energy.debt:%' "
                            "WHERE r.kind = 'consumption' AND c.producer_id = $1::text::uuid AND r.hour BETWEEN $2 AND $3 "
                            "GROUP BY r.hour", [P, From, To]),
    Key = fun(H) -> case Step of hour -> H; day -> H div 24 end end,
    Add = fun(Rows, Field, Acc) ->
              lists:foldl(fun({H, A}, M) ->
                                  K = Key(H),
                                  maps:update_with(K, fun(R) -> R#{Field := maps:get(Field, R) + binary_to_integer(A)} end,
                                                   (empty(K, Step))#{Field := binary_to_integer(A)}, M)
                          end, Acc, Rows)
          end,
    %% in time order (by the hour or day key; sorting the maps themselves would order them by their first field)
    Series = [V || {_, V} <- lists:sort(maps:to_list(Add(Del, delivered, Add(Prod, produced, #{}))))],
    Rows = [R#{unused => max(0, Pr - D)} || #{produced := Pr, delivered := D} = R <- Series],
    Sum = fun(F) -> lists:sum([maps:get(F, R) || R <- Rows]) end,
    #{step => Step, from => From, to => To, series => [strings(R) || R <- Rows],
      totals => strings(#{produced => Sum(produced), delivered => Sum(delivered), unused => Sum(unused)})}.

empty(K, hour) -> #{hour => K, start => iso(K * 3600), produced => 0, delivered => 0};
empty(K, day) -> #{day => K, start => iso(K * 86400), produced => 0, delivered => 0}.

%% The producer's meter and its consumers' meters.
meters(#{participant_id := P} = Prod) ->
    {ok, Cons} = al_db:query("SELECT participant_id::text FROM participants WHERE producer_id = $1::text::uuid "
                             "AND energy_role = 'consumer' ORDER BY created_at", [P]),
    [meter(Prod, <<"production">>) | [begin {ok, C} = al_participant:find(Id), meter(C, <<"consumption">>) end || {Id} <- Cons]].

meter(#{participant_id := Id, meter_key := Key} = Pt, Kind) ->
    Now = now_hour(),
    From = Now - ?GAP_WINDOW, To = Now - 2,               % the last full hours, allowing for delivery delay
    {ok, [{Last}]} = al_db:query("SELECT max(hour) FROM meter_readings WHERE participant_id = $1::text::uuid AND kind = $2", [Id, Kind]),
    {ok, Got} = al_db:query("SELECT hour FROM meter_readings WHERE participant_id = $1::text::uuid AND kind = $2 "
                            "AND hour BETWEEN $3 AND $4", [Id, Kind, From, To]),
    Seen = [H || {H} <- Got],
    %% A meter is expected from its first reading on.
    First = case al_db:query("SELECT min(hour) FROM meter_readings WHERE participant_id = $1::text::uuid AND kind = $2", [Id, Kind]) of
                {ok, [{null}]} -> null;
                {ok, [{F}]} -> F
            end,
    Missing = case First of
                  null -> [];
                  _ -> [H || H <- lists:seq(max(From, First), To), not lists:member(H, Seen)]
              end,
    #{participant_id => Id, name => al_participant:name_of(Pt), kind => Kind, meter_key => Key,
      last_hour => Last, last_start => case Last of null -> null; _ -> iso(Last * 3600) end,
      missing_hours => length(Missing), missing => [#{hour => H, start => iso(H * 3600)} || H <- Missing]}.

%% Each consumer the producer supplies, with its debt and status.
consumers(#{participant_id := P}) ->
    {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE producer_id = $1::text::uuid "
                             "AND energy_role = 'consumer' ORDER BY created_at", [P]),
    consumer_rows(Rows).

%% The same view for any list of consumers ([{Id}]): a producer's, or a trader's customers (al_trader).
consumer_rows(Rows) ->
    Cycle = cycle_hours(),
    Start = (now_hour() div Cycle) * Cycle,
    %% each consumer's chain flags read at once (one light call each, all in parallel): this list is polled often
    Flags = pmap(fun({Id}) -> {ok, #{account := A0}} = al_participant:find(Id),
                              case al_gateway:get("/v1/energy/consumers/" ++ binary_to_list(A0)) of {ok, M} -> M; _ -> #{} end
                 end, Rows),
    [begin
         {ok, #{account := A} = C} = al_participant:find(Id),
         {ok, [{Del}]} = al_db:query("SELECT COALESCE(sum(j.delta), 0)::text FROM meter_readings r "
                                     "JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account = 'energy.debt:' || $2 "
                                     "WHERE r.participant_id = $1::text::uuid AND r.kind = 'consumption' AND r.hour >= $3",
                                     [Id, A, Start]),
         %% everything its meter measured this cycle; what was matched with this producer is delivered_this_cycle, the
         %% rest came from the grid (billed by the consumer's usual supplier)
         {ok, [{Met}]} = al_db:query("SELECT COALESCE(sum(amount), 0)::text FROM meter_readings "
                                     "WHERE participant_id = $1::text::uuid AND kind = 'consumption' AND hour >= $2", [Id, Start]),
         Debt = al_recon:debt(A),
         Chain = maps:get(Id, Flags, #{}),
         Blocked = maps:get(<<"blocked">>, Chain, null),
         %% C8: restricted (no new credit, no bridging) applies to everyone; blocked (supply stopped, deliveries refused) never to a household
         Restricted = maps:get(<<"restricted">>, Chain, Blocked),
         Due = case maps:get(<<"consumer">>, Chain, null) of
                   #{<<"debt_cycle">> := DC} when Debt > 0 -> iso((binary_to_integer(DC) + 1) * Cycle * 3600);
                   _ -> null
               end,
         Household = maps:get(<<"household">>, Chain, false) =:= true,
         %% the bill in two halves: what this cycle's use added, and what is left from earlier cycles (with its cycle)
         {DebtCycle, Overdue} = case maps:get(<<"consumer">>, Chain, null) of
                                    #{<<"debt_cycle">> := DC0} when Debt > 0 ->
                                        DCy = binary_to_integer(DC0),
                                        {DCy, case maps:get(<<"overdue">>, Chain, null) of
                                                  O when is_binary(O) -> min(Debt, binary_to_integer(O));   % the contract's own figure
                                                  _ -> case DCy < Start div Cycle of true -> max(0, Debt - binary_to_integer(Del)); false -> 0 end
                                              end};
                                    _ -> {null, 0}
                                end,
         #{participant_id => Id, name => al_participant:name_of(C), account => A, delivered_this_cycle => integer_to_binary(binary_to_integer(Del)),
           debt => integer_to_binary(Debt), due => Due,
           metered_this_cycle => integer_to_binary(binary_to_integer(Met)),
           this_cycle => integer_to_binary(Debt - Overdue), overdue => integer_to_binary(Overdue), overdue_cycle => DebtCycle,
           %% settled | open | restricted (debt from an earlier cycle: no new credit, no bridging; a household's
           %% electricity keeps flowing and still creates AVER for its producer, C8) | blocked (its supply may be stopped: never a household)
           status => if Debt =:= 0 -> <<"settled">>;
                        Blocked =:= true, not Household -> <<"blocked">>;
                        Restricted =:= true -> <<"restricted">>;
                        true -> <<"open">> end,
           household => Household,
           line => maps:get(<<"line">>, Chain, null),
           registered_by => registered_by(Id),
           stop_supply => Debt > 0 andalso Blocked =:= true andalso not Household}
     end || {Id} <- Rows].

%% Who linked this consumer to its meter: the regulated energy trader, a platform admin, or a service (the newest).
registered_by(Id) ->
    case al_db:query("SELECT t.participant_id::text FROM participants c JOIN energy_traders t ON t.participant_id = c.trader_id "
                     "WHERE c.participant_id = $1::text::uuid", [Id]) of
        {ok, [{T}]} -> {ok, Tp} = al_participant:find(T), #{who => <<"energy_trader">>, trader_id => T, name => al_participant:name_of(Tp)};
        _ -> registered_by_audit(Id)
    end.
registered_by_audit(Id) ->
    case al_db:query("SELECT actor FROM audit_log WHERE action = 'energy.consumer' AND subject = $1 ORDER BY audit_id DESC LIMIT 1", [Id]) of
        {ok, [{<<"service:energy-trader">>}]} -> #{who => <<"energy_trader">>, actor => <<"service:energy-trader">>};
        {ok, [{<<"admin:", _/binary>> = Ac}]} -> #{who => <<"admin">>, actor => Ac};
        {ok, [{Ac}]} -> #{who => <<"service">>, actor => Ac};
        _ -> null
    end.

%% Exports for the accountant: `energy' (hourly) or `movements' (the
%% producer's journal lines), JSON or CSV.
export(Prod, <<"energy">>, {From, To}, Format) ->
    #{series := S} = energy(maps:get(participant_id, Prod), From, To, hour),
    out(Format, [<<"hour_start">>, <<"produced_ukwh">>, <<"delivered_ukwh">>, <<"unused_ukwh">>],
        [[St, Pr, D, U] || #{start := St, produced := Pr, delivered := D, unused := U} <- S]);
export(#{account := A}, <<"movements">>, {From, To}, Format) ->
    {ok, Rows} = al_db:query("SELECT j.created_at, o.kind, j.ledger_account, j.delta::text, o.purpose, o.tx_hash, o.height "
                             "FROM journal j JOIN operations o USING (operation_id) WHERE j.ledger_account IN ($1, 'energy.debt:' || $1) "
                             "AND j.created_at >= to_timestamp($2 * 3600) AND j.created_at < to_timestamp(($3 + 1) * 3600) "
                             "ORDER BY j.line_id", [A, From, To]),
    out(Format, [<<"at">>, <<"kind">>, <<"account">>, <<"delta_uaver">>, <<"purpose">>, <<"tx_hash">>, <<"block">>],
        [[al_util:ts(At), K, Acc, D, null_empty(P), null_empty(H), case Ht of null -> <<>>; _ -> integer_to_binary(Ht) end]
         || {At, K, Acc, D, P, H, Ht} <- Rows]);
export(_, _, _, _) -> {error, 404, <<"unknown_export">>, <<"exports: energy, movements">>}.

out(json, Header, Rows) -> {ok, json, [maps:from_list(lists:zip(Header, R)) || R <- Rows]};
out(csv, Header, Rows) ->
    Line = fun(Cells) -> [lists:join(",", [csv(C) || C <- Cells]), "\r\n"] end,
    {ok, csv, iolist_to_binary([Line(Header) | [Line(R) || R <- Rows]])}.

csv(B) when is_binary(B) ->
    case binary:match(B, [<<",">>, <<"\"">>, <<"\n">>]) of
        nomatch -> B;
        _ -> [$", binary:replace(B, <<"\"">>, <<"\"\"">>, [global]), $"]
    end.

%% The billing cycle, from the deployment (no chain call); cached for the node's life, as it never changes.
cycle_hours() ->
    case persistent_term:get({?MODULE, cycle_hours}, undefined) of
        undefined -> case read_cycle_hours() of
                         {ok, C} -> persistent_term:put({?MODULE, cycle_hours}, C), C;   % only a real answer is kept
                         {fallback, C} -> C
                     end;
        C -> C
    end.

read_cycle_hours() ->
    case al_gateway:get("/v1/chain/contracts") of
        {ok, #{<<"cycle_hours">> := C}} when is_integer(C), C > 0 -> {ok, C};
        _ -> case al_gateway:get("/v1/chain") of
                 {ok, #{<<"cycle_hours">> := C}} when is_integer(C), C > 0 -> {ok, C};
                 _ -> {fallback, read_cycle_hours_from_status()}
             end
    end.

read_cycle_hours_from_status() ->
    case al_gateway:get("/v1/chain") of
        {ok, #{<<"cycle_hours">> := C}} when is_integer(C), C > 0 -> C;
        _ -> 720
    end.

pmap(Fun, Rows) ->
    Self = self(),
    Refs = [{Id, spawn_monitor(fun() -> Self ! {pmap, self(), Fun(Row)} end)} || Row = {Id} <- Rows],
    maps:from_list([receive {pmap, Pid, R} -> erlang:demonitor(Ref, [flush]), {Id, R};
                            {'DOWN', Ref, process, Pid, _} -> {Id, #{}}
                    after 30000 -> erlang:demonitor(Ref, [flush]), {Id, #{}} end
                    || {Id, {Pid, Ref}} <- Refs]).

%% Amounts as decimal strings (they can exceed what JSON numbers carry safely); hours stay numbers.
strings(M) -> maps:map(fun(K, V) when is_integer(V), K =/= hour, K =/= day -> integer_to_binary(V); (_, V) -> V end, M).
null_empty(null) -> <<>>;
null_empty(B) -> B.
iso(Seconds) -> list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{offset, "Z"}])).
