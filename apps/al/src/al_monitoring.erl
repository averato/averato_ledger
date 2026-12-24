%%%-------------------------------------------------------------------
%%% @doc The Ledger's health, for TechUpgrade's monitoring
%%% (for the operators of meters and machines): `service.monitoring' or a platform
%%% admin. Technical facts only, no participant's data beyond the meters'
%%% own state: the chain (height, finality, the supply invariant), open
%%% operations, the last reconciliation, every meter's last hour and lag,
%%% the last day's readings, and the event outbox.
%%% @end
%%%-------------------------------------------------------------------
-module(al_monitoring).

-export([status/0]).

status() ->
    Chain = case al_gateway:get("/v1/chain") of
        {ok, M} -> maps:with([<<"network">>, <<"height">>, <<"finalized_height">>, <<"epoch_finality">>, <<"invariant_ok">>,
                              <<"supply">>, <<"minted">>, <<"settled">>], M);
        {error, S, C, _} -> #{error => C, status => S}
    end,
    {ok, Open} = al_db:query("SELECT state, count(*), COALESCE(max(extract(epoch FROM now() - updated_at))::bigint, 0) FROM operations "
                             "WHERE state IN ('awaiting_signature', 'submitted', 'included') GROUP BY state", []),
    {ok, Rec} = al_db:query("SELECT ok, height, created_at FROM reconciliations ORDER BY reconciliation_id DESC LIMIT 1", []),
    Now = erlang:system_time(second) div 3600,
    {ok, Meters} = al_db:query("SELECT p.participant_id::text, COALESCE(p.display_name, p.external_id), p.energy_role, p.meter_key, max(r.hour) "
                               "FROM participants p LEFT JOIN meter_readings r ON r.participant_id = p.participant_id "
                               "WHERE p.energy_role IS NOT NULL GROUP BY 1, 2, 3, 4 ORDER BY 2", []),
    {ok, Day} = al_db:query("SELECT r.kind, o.state, count(*) FROM meter_readings r JOIN operations o USING (operation_id) "
                            "WHERE r.created_at > now() - interval '24 hours' GROUP BY 1, 2", []),
    {ok, [{Outbox}]} = al_db:query("SELECT COALESCE(max(event_id), 0) FROM outbox", []),
    {ok, Hooks} = al_db:query("SELECT count(*) FILTER (WHERE active), count(*) FILTER (WHERE active AND failures > 0), "
                              "COALESCE(min(last_event_id) FILTER (WHERE active), 0) FROM webhook_subscriptions", []),
    [{Active, Failing, Behind}] = Hooks,
    #{at => al_util:ts(calendar:universal_time()),
      chain => Chain,
      open_operations => [#{state => St, count => N, oldest_s => Age} || {St, N, Age} <- Open],
      last_reconciliation => case Rec of [{Ok, H, At}] -> #{ok => Ok, height => H, at => al_util:ts(At)}; [] -> null end,
      meters => [#{participant_id => Id, name => Ext, role => Role, meter_key => Key, last_hour => Last,
                   lag_hours => case Last of null -> null; _ -> Now - 1 - Last end} || {Id, Ext, Role, Key, Last} <- Meters],
      readings_24h => [#{kind => K, state => St, count => N} || {K, St, N} <- Day],
      outbox => #{last_event_id => Outbox, webhooks_active => Active, webhooks_failing => Failing,
                  slowest_webhook_behind => Outbox - Behind}}.
