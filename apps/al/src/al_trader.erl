%%%-------------------------------------------------------------------
%%% @doc The electricity trader (migration 0033; the energy desk, owner 23 Dec 2026).
%%% A trader is a company a platform admin registers, with its licence
%%% reference. Its owner and operators link customers to meters (the
%%% regulated step, person ↔ meter: al_operation:set_consumer with trader_id),
%%% and each customer remembers the trader that serves it. The trader sees:
%%%   * customers: each with its meter, supplier (the producer its energy is
%%%     matched with), this cycle's use, the bill in halves, credit line and
%%%     status (the same view as the producer's, al_producer:consumer_rows/1);
%%%   * energy: its customers' metered use per hour or day, and how much of it
%%%     was matched with producers inside Averato City (it created AVER) and
%%%     how much came from the grid;
%%%   * meters: each customer's meter, with missing hours;
%%%   * exports: customers and energy, JSON or CSV.
%%% Energy in µkWh (= µAVER); hours since 1970 UTC.
%%% @end
%%%-------------------------------------------------------------------
-module(al_trader).

-export([register/2, is_trader/1, view/1, customers/1, energy/4, meters/1, export/4]).

%% A platform admin registers a company as a trader.
register(B, Caller) ->
    Lic = case maps:get(<<"licence_ref">>, B, <<>>) of L when is_binary(L), byte_size(L) =< 200 -> L; _ -> bad end,
    case {al_participant:find(maps:get(<<"participant_id">>, B, <<>>)), Lic} of
        {none, _} -> {error, 404, <<"participant_not_found">>, <<"no such participant">>};
        {_, bad} -> {error, 400, <<"bad_licence">>, <<"licence_ref: text of at most 200 characters">>};
        {{ok, #{type := T}}, _} when T =/= <<"company">> -> {error, 400, <<"not_a_company">>, <<"a trader is a licensed company">>};
        {{ok, #{participant_id := Id}}, _} ->
            ok = al_db:tx(fun(Q) ->
                {ok, _} = Q("INSERT INTO energy_traders (participant_id, licence_ref, registered_by) VALUES ($1::text::uuid, $2, $3) "
                            "ON CONFLICT (participant_id) DO UPDATE SET licence_ref = EXCLUDED.licence_ref", [Id, Lic, Caller]),
                al_audit:log(Q, Caller, <<"energy.trader">>, Id, null, #{licence_ref => Lic})
            end),
            {ok, 200, view(Id)}
    end.

is_trader(Id) when is_binary(Id) ->
    case catch al_db:query("SELECT 1 FROM energy_traders WHERE participant_id = $1::text::uuid", [Id]) of
        {ok, [_]} -> true;
        _ -> false
    end;
is_trader(_) -> false.

view(Id) ->
    {ok, [{Lic, At}]} = al_db:query("SELECT licence_ref, created_at FROM energy_traders WHERE participant_id = $1::text::uuid", [Id]),
    {ok, [{N}]} = al_db:query("SELECT count(*) FROM participants WHERE trader_id = $1::text::uuid AND energy_role = 'consumer'", [Id]),
    {ok, P} = al_participant:find(Id),
    #{participant_id => Id, name => al_participant:name_of(P), licence_ref => Lic, since => al_util:ts(At), customers => N,
      producer => maps:get(energy_role, P) =:= <<"producer">>}.

customer_ids(T) ->
    {ok, Rows} = al_db:query("SELECT participant_id::text FROM participants WHERE trader_id = $1::text::uuid "
                             "AND energy_role = 'consumer' ORDER BY created_at", [T]),
    Rows.

%% Each customer, as the producer's view shows it, plus who supplies its energy.
customers(T) ->
    Rows = al_producer:consumer_rows(customer_ids(T)),
    [R#{supplier => supplier(Id)} || #{participant_id := Id} = R <- Rows].

supplier(Id) ->
    case al_db:query("SELECT producer_id::text FROM participants WHERE participant_id = $1::text::uuid", [Id]) of
        {ok, [{P}]} when P =/= null -> {ok, Pp} = al_participant:find(P), #{participant_id => P, name => al_participant:name_of(Pp)};
        _ -> null
    end.

meters(T) -> [begin {ok, C} = al_participant:find(Id), al_producer:meter(C, <<"consumption">>) end || {Id} <- customer_ids(T)].

%% The customers' energy: metered (all they used), matched (with a producer inside Averato City: it created AVER, and
%% is owed to that producer) and from the grid (the rest), per hour or day.
energy(T, From, To, Step) ->
    {ok, Met} = al_db:query("SELECT r.hour, sum(r.amount)::text FROM meter_readings r JOIN participants c ON c.participant_id = r.participant_id "
                            "WHERE r.kind = 'consumption' AND c.trader_id = $1::text::uuid AND r.hour BETWEEN $2 AND $3 GROUP BY r.hour",
                            [T, From, To]),
    {ok, Mat} = al_db:query("SELECT r.hour, sum(j.delta)::text FROM meter_readings r JOIN participants c ON c.participant_id = r.participant_id "
                            "JOIN journal j ON j.operation_id = r.operation_id AND j.ledger_account LIKE 'energy.debt:%' "
                            "WHERE r.kind = 'consumption' AND c.trader_id = $1::text::uuid AND r.hour BETWEEN $2 AND $3 GROUP BY r.hour",
                            [T, From, To]),
    Key = fun(H) -> case Step of hour -> H; day -> H div 24 end end,
    Empty = fun(K) -> (case Step of hour -> #{hour => K, start => al_producer:iso(K * 3600)};
                                    day -> #{day => K, start => al_producer:iso(K * 86400)} end)#{metered => 0, matched => 0} end,
    Add = fun(Rows, F, Acc) ->
              lists:foldl(fun({H, A}, M) -> K = Key(H),
                                  maps:update_with(K, fun(R) -> R#{F := maps:get(F, R) + binary_to_integer(A)} end,
                                                   (Empty(K))#{F := binary_to_integer(A)}, M) end, Acc, Rows)
          end,
    Series = [R#{grid => max(0, Me - Ma)} || #{metered := Me, matched := Ma} = R <- [V || {_, V} <- lists:sort(maps:to_list(Add(Mat, matched, Add(Met, metered, #{}))))]],
    Sum = fun(F) -> lists:sum([maps:get(F, R) || R <- Series]) end,
    #{step => Step, from => From, to => To, series => [strings(R) || R <- Series],
      totals => strings(#{metered => Sum(metered), matched => Sum(matched), grid => Sum(grid)})}.

%% For the trader's accountant: `customers' (now) or `energy' (hourly, for the period), JSON or CSV.
export(T, <<"customers">>, _, Format) ->
    Rows = [#{participant_id => Id, name => N, household => H, supplier => case S of null -> <<>>; #{name := Sn} -> Sn end,
              metered_this_cycle => M, this_cycle => Tc, overdue => O, debt => D, status => St}
            || #{participant_id := Id, name := N, household := H, supplier := S, metered_this_cycle := M, this_cycle := Tc,
                 overdue := O, debt := D, status := St} <- customers(T)],
    out(Format, [participant_id, name, household, supplier, metered_this_cycle, this_cycle, overdue, debt, status], Rows);
export(T, <<"energy">>, {From, To}, Format) ->
    #{series := S} = energy(T, From, To, hour),
    out(Format, [start, metered, matched, grid], S);
export(_, _, _, _) -> {error, 404, <<"no_such_export">>, <<"customers or energy">>}.

out(json, _, Rows) -> {ok, json, Rows};
out(csv, Cols, Rows) ->
    Cell = fun(null) -> <<>>;
              (V) when is_binary(V) -> [$", binary:replace(V, <<"\"">>, <<"\"\"">>, [global]), $"];
              (V) when is_integer(V) -> integer_to_binary(V);
              (V) when is_atom(V) -> atom_to_binary(V) end,
    Lines = [lists:join(",", [atom_to_binary(C) || C <- Cols])
             | [lists:join(",", [Cell(maps:get(C, R, null)) || C <- Cols]) || R <- Rows]],
    {ok, csv, iolist_to_binary([lists:join("\r\n", Lines), "\r\n"])}.

strings(M) -> maps:map(fun(K, V) when is_integer(V), K =/= hour, K =/= day -> integer_to_binary(V); (_, V) -> V end, M).
