%%%-------------------------------------------------------------------
%%% @doc Recurring payroll (P-3, owner 20 Dec 2026). A firm saves its payroll once (who, how much, the day of the
%%% month). On that day the Ledger makes the month's payroll run and tells the firm (ledger.payroll.due); nothing is
%%% paid without approval. Approving makes a bulk payment (al_bulk) from the saved payroll: the firm signs the batch,
%%% the Ledger then prepares its funding at once for the second signature, and BulkPay pays everyone together. A run
%%% can be skipped; an approval whose signature lapsed can be approved again.
%%% @end
%%%-------------------------------------------------------------------
-module(al_payroll).
-export([create/3, update/3, list/1, runs/1, approve/3, skip/3, due/0, on_batch/4]).

-define(TZ, "Europe/Sofia").

create(#{participant_id := PId} = P, B, Caller) ->
    case fields(B, #{}) of
        {error, E} -> E;
        {ok, #{name := N, day := D, items := Is}} ->
            Id = al_util:uuid(),
            {ok, 1} = al_db:query("INSERT INTO payroll_schedules (schedule_id, payer_id, name, items, day_of_month, created_by) "
                                  "VALUES ($1::text::uuid, $2::text::uuid, $3, $4::text::jsonb, $5, $6)",
                                  [Id, PId, N, jsx:encode(Is), D, Caller]),
            {ok, 201, schedule(P, Id)};
        {ok, _} -> {error, 400, <<"incomplete">>, <<"name, day_of_month and items are required">>}
    end.

update(P, #{<<"schedule_id">> := Id} = B, _Caller) ->
    case schedule(P, Id) of
        none -> {error, 404, <<"no_payroll">>, <<"no such payroll">>};
        Old ->
            case fields(B, #{name => maps:get(name, Old), day => maps:get(day_of_month, Old), items => maps:get(items, Old)}) of
                {error, E} -> E;
                {ok, #{name := N, day := D, items := Is}} ->
                    Active = case maps:get(<<"active">>, B, maps:get(active, Old)) of A when is_boolean(A) -> A; _ -> maps:get(active, Old) end,
                    {ok, 1} = al_db:query("UPDATE payroll_schedules SET name = $2, day_of_month = $3, items = $4::text::jsonb, active = $5, "
                                          "updated_at = now() WHERE schedule_id = $1::text::uuid",
                                          [Id, N, D, jsx:encode(Is), Active]),
                    {ok, 200, schedule(P, Id)}
            end
    end.

list(#{participant_id := PId} = P) ->
    {ok, Rows} = al_db:query("SELECT schedule_id::text FROM payroll_schedules WHERE payer_id = $1::text::uuid ORDER BY created_at", [PId]),
    {ok, 200, #{payrolls => [schedule(P, Id) || {Id} <- Rows]}}.

runs(#{participant_id := PId}) ->
    {ok, Rows} = al_db:query(
        "SELECT r.run_id::text, r.schedule_id::text, s.name, r.month, r.state, r.batch_id, b.state, r.created_at "
        "FROM payroll_runs r JOIN payroll_schedules s USING (schedule_id) LEFT JOIN bulk_batches b ON b.batch_id = r.batch_id "
        "WHERE s.payer_id = $1::text::uuid ORDER BY (r.state = 'due') DESC, r.created_at DESC LIMIT 50", [PId]),
    {ok, 200, #{runs => [#{run_id => R, schedule_id => S, name => N, month => M, state => St, batch_id => Bt, batch_state => BS,
                           created_at => al_util:ts(At)} || {R, S, N, M, St, Bt, BS, At} <- Rows]}}.

%% The firm approves the month's run: a bulk payment from the saved payroll (its first signature).
approve(#{participant_id := PId} = P, #{<<"run_id">> := RunId}, Caller) ->
    case run(PId, RunId) of
        none -> {error, 404, <<"no_run">>, <<"no such payroll run">>};
        #{state := S} when S =:= <<"paid">>; S =:= <<"skipped">> -> {error, 409, <<"not_approvable">>, <<"this run is ", S/binary>>};
        #{batch_state := BS} when BS =/= null, BS =/= <<"preparing">>, BS =/= <<"cancelled">> ->
            {error, 409, <<"already_approved">>, <<"its bulk payment is ", BS/binary, "; continue it there">>};
        #{batch_id := Old, batch_state := <<"preparing">>} when Old =/= null ->
            case lapsed(Old) of
                true -> make_batch(P, RunId, Caller);
                false -> {error, 409, <<"awaiting_signature">>, <<"the approval is waiting for your signature">>}
            end;
        #{} -> make_batch(P, RunId, Caller)
    end.

make_batch(P, RunId, Caller) ->
    {ok, [{Name, Month, Items}]} = al_db:query("SELECT s.name, r.month, s.items::text FROM payroll_runs r JOIN payroll_schedules s USING (schedule_id) "
                                               "WHERE r.run_id = $1::text::uuid", [RunId]),
    B = #{<<"purpose">> => <<Name/binary, ", ", (month_name(Month))/binary>>, <<"items">> => jsx:decode(Items, [return_maps]),
          payroll_run => RunId},
    case al_bulk:create(P, B, Caller) of
        {ok, S, #{batch_id := Batch} = V} ->
            {ok, _} = al_db:query("UPDATE payroll_runs SET state = 'approved', batch_id = $2, approved_by = $3, updated_at = now() "
                                  "WHERE run_id = $1::text::uuid", [RunId, Batch, Caller]),
            {ok, S, V#{run_id => RunId}};
        Err -> Err
    end.

skip(#{participant_id := PId}, #{<<"run_id">> := RunId}, _Caller) ->
    case run(PId, RunId) of
        #{state := <<"due">>} ->
            {ok, _} = al_db:query("UPDATE payroll_runs SET state = 'skipped', updated_at = now() WHERE run_id = $1::text::uuid", [RunId]),
            {ok, 200, #{run_id => RunId, state => <<"skipped">>}};
        #{batch_state := BS} when BS =:= null; BS =:= <<"cancelled">> ->
            {ok, _} = al_db:query("UPDATE payroll_runs SET state = 'skipped', updated_at = now() WHERE run_id = $1::text::uuid", [RunId]),
            {ok, 200, #{run_id => RunId, state => <<"skipped">>}};
        #{state := S} -> {error, 409, <<"not_skippable">>, <<"this run is ", S/binary, "; cancel its bulk payment first">>};
        none -> {error, 404, <<"no_run">>, <<"no such payroll run">>}
    end.

%% Each active payroll whose day has come this month (Bulgarian time) and has no run yet: the run, and the firm told.
%% A payroll saved after this month's day starts next month.
due() ->
    {ok, Rows} = al_db:query(
        "SELECT s.schedule_id::text, s.payer_id::text, s.name, to_char(now() AT TIME ZONE '" ?TZ "', 'YYYY-MM') "
        "FROM payroll_schedules s WHERE s.active "
        "  AND extract(day FROM now() AT TIME ZONE '" ?TZ "') >= s.day_of_month "
        "  AND s.created_at < (date_trunc('month', now() AT TIME ZONE '" ?TZ "') + make_interval(days => s.day_of_month - 1)) AT TIME ZONE '" ?TZ "' "
        "  AND NOT EXISTS (SELECT 1 FROM payroll_runs r WHERE r.schedule_id = s.schedule_id "
        "                  AND r.month = to_char(now() AT TIME ZONE '" ?TZ "', 'YYYY-MM'))", []),
    [al_db:tx(fun(Q) ->
         Run = al_util:uuid(),
         case Q("INSERT INTO payroll_runs (run_id, schedule_id, month) VALUES ($1::text::uuid, $2::text::uuid, $3) "
                "ON CONFLICT DO NOTHING", [Run, S, M]) of
             {ok, 1} ->
                 {ok, P} = al_participant:find(Payer),
                 _ = al_outbox:emit(Q, <<"ledger.payroll.due">>, <<"payroll:", S/binary>>,
                                    [X || X <- [maps:get(merchant_id, P, null)], X =/= null], <<"payments">>,
                                    #{run_id => Run, schedule_id => S, payer_id => Payer, name => N, month => M}),
                 ok;
             _ -> ok
         end
     end) || {S, Payer, N, M} <- Rows],
    length(Rows).

%% From al_bulk, when a payroll's batch changes on the chain: prepared → its funding prepared at once (the second
%% signature); paid → the run is paid.
on_batch(_Q, prepared, RunId, Batch) ->
    {ok, [{PId, By}]} = al_db:query("SELECT b.payer_id::text, r.approved_by FROM bulk_batches b JOIN payroll_runs r ON r.run_id = b.payroll_run "
                                    "WHERE b.batch_id = $1", [Batch]),
    {ok, P} = al_participant:find(PId),
    %% for whoever approved it: only that caller may sign an operation (al_operation:may/2)
    spawn(fun() -> timer:sleep(300), al_bulk:fund(P, #{<<"batch_id">> => Batch}, By) end),
    _ = RunId, ok;
on_batch(Q, paid, RunId, _) ->
    {ok, _} = Q("UPDATE payroll_runs SET state = 'paid', updated_at = now() WHERE run_id = $1::text::uuid", [RunId]), ok;
on_batch(_, _, _, _) -> ok.

%% -- helpers ---------------------------------------------------------------------------------------------------------

fields(B, Acc0) ->
    Steps = [{<<"name">>, name, fun(N) when is_binary(N), byte_size(N) >= 1, byte_size(N) =< 80 -> {ok, N}; (_) -> bad end,
              <<"bad_name">>, <<"name: 1 to 80 characters, e.g. \"Wages\"">>},
             {<<"day_of_month">>, day, fun(D) when is_integer(D), D >= 1, D =< 28 -> {ok, D}; (_) -> bad end,
              <<"bad_day">>, <<"day_of_month: 1 to 28">>},
             {<<"items">>, items, fun(L) -> case al_bulk:items(L) of {ok, Is} -> {ok, [al_bulk:enc(I) || I <- Is]}; {error, _} -> bad end end,
              <<"bad_items">>, <<"items: 1 to 100 payees, each once, {participant_id or account, amount in µAVER}">>}],
    lists:foldl(fun(_, {error, _} = E) -> E;
                   ({K, F, Check, Code, Msg}, {ok, Acc}) ->
                       case maps:find(K, B) of
                           error -> {ok, Acc};
                           {ok, V} -> case Check(V) of {ok, X} -> {ok, Acc#{F => X}}; bad -> {error, {error, 400, Code, Msg}} end
                       end
                end, {ok, Acc0}, Steps).

schedule(#{participant_id := PId}, Id) ->
    case catch al_db:query("SELECT schedule_id::text, name, items::text, day_of_month, active, created_at FROM payroll_schedules "
                           "WHERE schedule_id = $1::text::uuid AND payer_id = $2::text::uuid", [Id, PId]) of
        {ok, [{S, N, Is, D, A, At}]} ->
            Items = jsx:decode(Is, [return_maps]),
            #{schedule_id => S, name => N, items => Items, day_of_month => D, active => A, created_at => al_util:ts(At),
              payees => length(Items),
              total => integer_to_binary(lists:sum([binary_to_integer(X) || #{<<"amount">> := X} <- Items]))};
        _ -> none
    end.

run(PId, RunId) ->
    case catch al_db:query("SELECT r.state, r.batch_id, b.state FROM payroll_runs r JOIN payroll_schedules s USING (schedule_id) "
                           "LEFT JOIN bulk_batches b ON b.batch_id = r.batch_id "
                           "WHERE r.run_id = $1::text::uuid AND s.payer_id = $2::text::uuid", [RunId, PId]) of
        {ok, [{S, B, BS}]} -> #{state => S, batch_id => B, batch_state => BS};
        _ -> none
    end.

%% The batch's own signature was never given (its operation expired or was cancelled).
lapsed(Batch) ->
    {ok, Rows} = al_db:query("SELECT o.state FROM bulk_batches b JOIN operations o ON o.operation_id = b.prepare_op WHERE b.batch_id = $1", [Batch]),
    case Rows of [{S}] -> S =:= <<"expired">> orelse S =:= <<"cancelled">> orelse S =:= <<"failed">>; _ -> true end.

month_name(<<Y:4/binary, "-", Mo:2/binary>>) ->
    Names = {"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"},
    iolist_to_binary([element(binary_to_integer(Mo), Names), " ", Y]).
