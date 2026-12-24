%%% End-to-end over HTTP: the Ledger against a real database
%%% (averato_ledger_test), a real aver-gateway and the development node
%%% (aver-devnet) with freshly deployed v0.6 contracts. The cases build on
%%% each other, in order: an energy producer, a consumer with an agent,
%%% readings, payments signed by wallets, settlement, reconciliation.
%%% Needs: aver-devnet on 127.0.0.1:3013, aver-compiler on :3080, node.
-module(al_SUITE).

-compile([export_all, nowarn_export_all]).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(GW_PORT, "8148").
-define(H, 240).                                  % an hour in the contracts' cycle 10 (cycle = 24 h here)

all() -> [{group, flow}].
groups() ->
    [{flow, [sequence], [health_is_public, participants, energy_registration, meter_readings,
                         company_pays_with_its_wallet, consumer_settles, agent_within_limits,
                         reconciliation_and_audit, events_by_company,
                         geogame_pool_funded_by_a_food_producer, rules_and_their_checks, credits_from_the_pool,
                         an_agent_pays_a_charge, reconciled_again,
                         averi_price_projects_and_investors, averi_bought_at_a_locked_price, averi_retired_by_vclaw,
                         averi_cancelled_lapsed_and_unroutable, averi_kept_apart_from_aver,
                         producer_desk, rings_citizen_view, webhook_subscriptions, unsigned_lost_and_halted, activity_feed,
                         techupgrade_feeds_and_status, citizen_signs_in_with_the_wallet, buy_from_a_producer_and_sell_back, a_service_opens_a_persons_account_with_their_signature,
                         payment_requests_paid_once, merchant_checkout, company_members, an_operator_key_attested_and_revoked,
                         a_market_deal_with_no_admin, a_persons_agent_with_its_own_key, a_machine_refunds_what_did_not_come_out,
                         interest_free_credit_lines, the_agent_ring, voting_in_the_consumer_ring, offline_payments, bulk_payments, recurring_payroll, public_status, risk_flags_and_reports, customer_support, company_self_service, the_energy_desk, account_security]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(inets),
    %% averato_ledger/, from this file's own path (apps/al/test/al_SUITE.erl).
    Root = filename:dirname(filename:dirname(filename:dirname(filename:dirname(?FILE)))),
    ct:pal("root: ~s", [Root]),
    %% Outside the monorepo, point these at checkouts of averato_gateway, averato_contracts (its tests' .devnet) and
    %% averato_pq (built by its build.sh): AL_GATEWAY_DIR, AL_DEVNET_KEYS, AL_PQ_DIR.
    Gw = env_or("AL_GATEWAY_DIR", filename:join(Root, "gateway")),
    ok = reset_db(lists:sort(filelib:wildcard(filename:join([Root, "db", "migrations", "*.sql"])))),
    Out = filename:join(?config(priv_dir, Config), "chain"),
    Keys = jsx:decode(read(env_or("AL_DEVNET_KEYS", filename:join([Root, "chain-tests", ".devnet", "keys.json"]))), [return_maps]),
    Funder = maps:get(<<"secretKey">>, maps:get(<<"admin">>, Keys)),
    Deploy = os:cmd(lists:flatten(io_lib:format("cd ~s && AVER_OUT=~s AVER_FUNDER_KEY=~s AVER_CYCLE_HOURS=24 AVER_FUND=10 node src/deploy.mjs 2>&1",
                                                [Gw, Out, Funder]))),
    ct:pal("deploy: ~s", [Deploy]),
    true = filelib:is_file(filename:join(Out, "deployment.json")),
    Env = [{"GATEWAY_TOKEN", "dev-only-gateway-token"}, {"GATEWAY_LISTEN", "127.0.0.1:" ?GW_PORT},
           {"AVER_NODE_URL", "http://127.0.0.1:3013"}, {"GATEWAY_FINAL_DEPTH", "0"}, {"GATEWAY_RECOVERY_DELAY_MS", "0"},
           {"GATEWAY_DEPLOYMENT", filename:join(Out, "deployment.json")}, {"GATEWAY_SYSTEM_KEYS", filename:join(Out, "system-keys.json")},
           {"GATEWAY_KEYSTORE", filename:join(Out, "keystore.json")}],
    Port = open_port({spawn_executable, os:find_executable("node")},
                     [{args, ["src/server.mjs"]}, {cd, Gw}, {env, Env}, stderr_to_stdout, exit_status]),
    {os_pid, GwPid} = erlang:port_info(Port, os_pid),       % the port closes with this process; the gateway doesn't
    ok = wait_health("http://127.0.0.1:" ?GW_PORT "/health", 60),
    PayPort = start_payments(),
    %% The key process and a feed mirror (../averato_pq, built by its build.sh).
    Pq = env_or("AL_PQ_DIR", filename:join(filename:dirname(Root), "averato_pq")),
    KeyDir = filename:join(?config(priv_dir, Config), "keyd"),
    Sock = "/tmp/averato-ledger-test-keyd.sock",
    KeydPort = open_port({spawn_executable, filename:join([Pq, "bin", "averato-pq-keyd"])}, [{args, [KeyDir, Sock]}, stderr_to_stdout]),
    MirrorPort = open_port({spawn_executable, filename:join([Pq, "bin", "averato-pq-mirror"])},
                           [{args, [filename:join(?config(priv_dir, Config), "mirror"), "127.0.0.1:18791"]}, stderr_to_stdout]),
    {os_pid, KeydPid} = erlang:port_info(KeydPort, os_pid), {os_pid, MirrorPid} = erlang:port_info(MirrorPort, os_pid),
    timer:sleep(500),
    ok = application:load(al),
    application:set_env(al, payments_url, "http://127.0.0.1:" ++ integer_to_list(PayPort)),
    application:set_env(al, payments_follow_ms, 500),
    {ok, _} = application:ensure_all_started(al),
    [{gateway_pid, GwPid}, {gw_dir, Gw}, {pq_pids, [KeydPid, MirrorPid]} | Config].

env_or(Var, Default) ->
    case os:getenv(Var) of false -> Default; "" -> Default; V -> V end.

end_per_suite(Config) ->
    application:stop(al),
    os:cmd("kill " ++ integer_to_list(?config(gateway_pid, Config))),
    [os:cmd("kill " ++ integer_to_list(P)) || P <- proplists:get_value(pq_pids, Config, [])],
    ok.

%%--------------------------------------------------------------------
%% An operator key attested by the Ledger (al_attest; formats §2.4): a citizen
%% proves it holds the key, the Ledger signs an attestation with its verified
%% name, from the key process; revoking it puts it in the Ledger's feed, on a mirror.
an_operator_key_attested_and_revoked(Config) ->
    #{player := Player, wpl := WPl} = load(),
    Public = fun(Path, Body) -> req(post, Path, Body, undefined) end,
    Post = fun(Path, Body, Tok) -> req(post, Path, Body, Tok, [{"idempotency-key", integer_to_list(erlang:unique_integer([positive]))}]) end,
    {200, #{<<"nonce">> := N, <<"message">> := M}} = Public("/v1/citizen/challenge", #{eth_address => addr(WPl)}),
    {200, #{<<"token">> := T}} = Public("/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, WPl, M)}),
    {200, #{<<"id">> := Issuer, <<"what">> := <<"ledger-participant">>}} = req(get, "/v1/attestation-issuer", undefined, undefined),
    %% The citizen's operator key: a hybrid key of its own (here in the same key process, under another name).
    {ok, Op} = al_keyd:call(#{op => new, key => <<"test-operator">>, kind => <<"ed25519">>}),
    OpId = maps:get(<<"id">>, Op),
    Proof = fun(Part, At) ->
        St = iolist_to_binary(["fvllmp-attest-request|", OpId, "|", Issuer, "|", Part, "|", At]),
        {ok, #{<<"classical_sig">> := CS, <<"ml_dsa_sig">> := MS}} = al_keyd:call(#{op => sign, key => <<"test-operator">>, statement => St}),
        B = fun(H) -> base64:encode(binary:decode_hex(H)) end,
        #{statement => St, signer => OpId, classical => <<"ed25519">>, classical_pub => B(maps:get(<<"classical_pub">>, Op)),
          ml_dsa_pub => B(maps:get(<<"ml_dsa_pub">>, Op)), classical_sig => B(CS), ml_dsa_sig => B(MS)}
    end,
    Now = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])),
    Old = list_to_binary(calendar:system_time_to_rfc3339(erlang:system_time(second) - 3600, [{offset, "Z"}])),
    %% Refused: no proof, another participant's, an old one.
    ?assertMatch({400, #{<<"code">> := <<"proof_required">>}}, Post("/v1/attestations", #{}, T)),
    ?assertMatch({422, #{<<"code">> := <<"proof_for_another_participant">>}}, Post("/v1/attestations", #{proof => Proof(<<"00000000-0000-0000-0000-000000000000">>, Now)}, T)),
    ?assertMatch({422, #{<<"code">> := <<"proof_too_old">>}}, Post("/v1/attestations", #{proof => Proof(Player, Old)}, T)),
    ?assertMatch({401, _}, Post("/v1/attestations", #{proof => Proof(Player, Now)}, undefined)),
    %% Issued: an attestation anyone can check, with the verified name.
    {201, #{<<"attestation">> := A, <<"sha">> := Sha}} = Post("/v1/attestations", #{proof => Proof(Player, Now)}, T),
    {ok, #{<<"fields">> := [<<"fvllmp-attest">>, Issuer, OpId, <<"Maria Ivanova">>, <<"ledger-participant">>, _, _], <<"signer">> := Issuer, <<"sha">> := Sha}} =
        averato_pq:check_item(A, <<"fvllmp-attest">>),
    {200, #{<<"attestations">> := [#{<<"sha">> := Sha, <<"revoked_at">> := null}]}} = req(get, "/v1/attestations", undefined, T),
    %% Revoked: in the Ledger's feed, on the mirror.
    {200, #{<<"revoked">> := Sha}} = Post("/v1/attestations/" ++ binary_to_list(Sha) ++ "/revoke", #{}, T),
    ?assertMatch({404, _}, Post("/v1/attestations/" ++ binary_to_list(Sha) ++ "/revoke", #{}, T)),
    <<"did:fvllmp:", H/binary>> = Issuer,
    Feed = wait_feed("http://127.0.0.1:18791/feeds/" ++ binary_to_list(H), Sha, 20),
    {ok, #{<<"fields">> := [<<"fvllmp-revocations">>, Issuer | _]}} = averato_pq:check_item(Feed, <<"fvllmp-revocations">>),
    ok.

wait_feed(_, _, 0) -> error(feed_not_on_the_mirror);
wait_feed(Url, Sha, N) ->
    case httpc:request(get, {Url, []}, [], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, B}} ->
            F = json:decode(B),
            case [E || #{<<"subject">> := S} = E <- maps:get(<<"entries">>, maps:get(<<"body">>, F)), S =:= Sha] of
                [_] -> F;
                [] -> timer:sleep(500), wait_feed(Url, Sha, N - 1)
            end;
        _ -> timer:sleep(500), wait_feed(Url, Sha, N - 1)
    end.

health_is_public(_) ->
    ?assertMatch({200, #{<<"status">> := <<"ok">>}}, req(get, "/health", undefined, undefined)).

participants(Config) ->
    WP = wallet(Config), WC = wallet(Config),
    MP = uuid(), MC = uuid(),
    ?assertMatch({400, #{<<"code">> := <<"name_required">>}},
                 post("/v1/participants", #{type => company, external_id => <<"no-name">>, eth_address => addr(WP)}, admin())),
    ?assertMatch({400, #{<<"code">> := <<"eth_address_required">>}},
                 post("/v1/participants", #{type => company, external_id => <<"no-wallet">>, display_name => <<"No Wallet Ltd">>}, admin())),
    ?assertMatch({403, _}, post("/v1/participants", #{type => company, display_name => <<"X">>, eth_address => addr(WP)}, owner(MP))),
    {201, #{<<"participant_id">> := P, <<"account">> := <<"ak_", _/binary>>}} =
        post("/v1/participants", #{type => company, external_id => <<"producer-1">>, display_name => <<"Solar Park Tutrakan EOOD">>, merchant_id => MP, eth_address => addr(WP)}, admin()),
    %% The same external id gives back the same participant.
    ?assertMatch({200, #{<<"participant_id">> := P}},
                 post("/v1/participants", #{type => company, external_id => <<"producer-1">>, display_name => <<"Solar Park Tutrakan EOOD">>, merchant_id => MP, eth_address => addr(WP)}, admin())),
    {201, #{<<"participant_id">> := C}} =
        post("/v1/participants", #{type => company, external_id => <<"operator-1">>, display_name => <<"Vending Ruse OOD">>, merchant_id => MC, eth_address => addr(WC)}, admin()),
    %% A company creates its own agent; not one for another company.
    ?assertMatch({400, #{<<"code">> := <<"owner_required">>}}, post("/v1/participants", #{type => agent}, admin())),
    ?assertMatch({403, _}, post("/v1/participants", #{type => agent, owner_id => C}, owner(MP))),
    {201, #{<<"participant_id">> := Agent, <<"owner_id">> := C}} = post("/v1/participants", #{type => agent, owner_id => C}, owner(MC)),
    ?assertMatch({404, _}, req(get, "/v1/participants/" ++ binary_to_list(C), undefined, owner(MP))),
    ?assertMatch({200, #{<<"type">> := <<"agent">>}}, req(get, "/v1/participants/" ++ binary_to_list(Agent), undefined, owner(MC))),
    save(#{wp => WP, wc => WC, mp => MP, mc => MC, p => P, c => C, agent => Agent}).

energy_registration(Config) ->
    #{p := P, c := C} = S = load(),
    MeterP = meter(Config), MeterC = meter(Config),
    ?assertMatch({403, _}, post("/v1/energy/producers", #{participant_id => P, meter_key => maddr(MeterP), capacity_w => 10000}, owner(maps:get(mp, S)))),
    ?assertMatch({400, #{<<"code">> := <<"not_a_producer">>}},
                 post("/v1/energy/consumers", #{participant_id => C, producer_id => C, meter_key => maddr(MeterC)}, admin())),
    {200, #{<<"kind">> := <<"producer">>}} =
        post("/v1/energy/producers", #{participant_id => P, meter_key => maddr(MeterP), capacity_w => 10000, licence_ref => <<"licence:ref-1">>}, admin()),
    %% the regulated energy trader links a consumer to its meter (owner, 19 Dec); it registers no producer, and the
    %% meter gateway registers nothing
    Trader = token(#{<<"sub">> => <<"averato-energy-trading">>, <<"roles">> => [<<"service.energy-trader">>]}),
    ?assertMatch({403, _}, post("/v1/energy/producers", #{participant_id => C, meter_key => maddr(MeterC), capacity_w => 1}, Trader)),
    ?assertMatch({403, _}, post("/v1/energy/consumers", #{participant_id => C, producer_id => P, meter_key => maddr(MeterC)}, meters())),
    {200, #{<<"kind">> := <<"consumer">>}} =
        post("/v1/energy/consumers", #{participant_id => C, producer_id => P, meter_key => maddr(MeterC)}, Trader),
    {200, #{<<"kind">> := <<"consumer">>}} =
        post("/v1/energy/consumers", #{participant_id => C, producer_id => P, meter_key => maddr(MeterC)}, admin()),
    ?assertMatch({200, #{<<"energy_role">> := <<"consumer">>}}, req(get, "/v1/participants/" ++ binary_to_list(C), undefined, admin())),
    save(S#{meter_p => MeterP, meter_c => MeterC}).

meter_readings(Config) ->
    #{p := P, c := C, meter_p := MP, meter_c := MC} = S = load(),
    {ok, #{account := PA}} = al_participant:find(P), {ok, #{account := CA}} = al_participant:find(C),
    Reading = fun(Kind, Id, Acct, Meter, Amount) ->
        #{kind => Kind, participant_id => Id, hour => ?H, amount => Amount,
          signature => meter_sign(Config, Meter, reading_text(Kind, Acct, ?H, Amount))}
    end,
    ?assertMatch({403, _}, post("/v1/meter-readings", Reading(<<"production">>, P, PA, MP, 5000000), owner(maps:get(mp, S)))),
    {200, _} = post("/v1/meter-readings", Reading(<<"production">>, P, PA, MP, 5000000), meters()),
    ?assertMatch({409, #{<<"code">> := <<"already_reported">>}},
                 post("/v1/meter-readings", Reading(<<"production">>, P, PA, MP, 5000000), meters())),
    %% Signed by the producer's meter, not the consumer's: refused, and the hour stays open (a refused reading takes
    %% no hour, so nobody can block one with bad readings): the right meter's reading is then judged on its own (here:
    %% no production reported for that hour yet).
    ?assertMatch({422, #{<<"code">> := <<"BAD_METER_SIGNATURE">>}},
                 post("/v1/meter-readings", (Reading(<<"consumption">>, C, CA, MP, 1000000))#{hour => ?H + 1,
                      signature => meter_sign(Config, MP, reading_text(<<"consumption">>, CA, ?H + 1, 1000000))}, meters())),
    ?assertMatch({422, #{<<"code">> := <<"NO_PRODUCTION_REPORTED">>}},
                 post("/v1/meter-readings", (Reading(<<"consumption">>, C, CA, MC, 1000000))#{hour => ?H + 1,
                      signature => meter_sign(Config, MC, reading_text(<<"consumption">>, CA, ?H + 1, 1000000))}, meters())),
    {200, #{<<"operation_id">> := Op}} = post("/v1/meter-readings", Reading(<<"consumption">>, C, CA, MC, 3000000), meters()),
    final(Op),
    ?assertMatch({200, #{<<"available">> := <<"3000000">>}}, balance(P, admin())),
    ?assertMatch({200, #{<<"energy_debt">> := <<"3000000">>, <<"available">> := <<"0">>}}, balance(C, admin())),
    ?assertEqual(3000000, al_recon:issued()).

company_pays_with_its_wallet(Config) ->
    #{p := P, c := C, wp := WP, mp := MP, mc := MC} = load(),
    ?assertMatch({403, _}, post("/v1/transfers", #{from => P, to => C, amount => 2500000}, owner(MC))),
    {202, #{<<"state">> := <<"awaiting_signature">>, <<"message">> := Msg, <<"operation_id">> := Op,
            <<"tx">> := <<"tx_", _/binary>> = Tx, <<"auth">> := #{<<"fee">> := Fee, <<"gas_price">> := GasPrice, <<"network_id">> := Net}}} =
        post("/v1/transfers", #{from => P, to => C, amount => 2500000, purpose => <<"Coffee beans, order 17">>}, owner(MP)),
    %% the wallet's text names the hash of exactly this transaction, which the phone can recompute (lib/txcheck.js)
    %% with the chain's own network id
    <<"Averato AVER\nTransaction: ", Named:64/binary, "\nNetwork: aver">> = Msg,      % the text's label is a constant
    ?assertEqual(Named, list_to_binary(helper(Config, ["auth-hash ", Tx, " ", Fee, " ", GasPrice, " ", Net]))),
    ?assertMatch({403, _}, post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => <<"0x00">>}, owner(MC))),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature",
                                                #{signature => eth_sign(Config, WP, Msg)}, owner(MP)),
    ?assertMatch({200, #{<<"available">> := <<"500000">>}}, balance(P, owner(MP))),
    ?assertMatch({200, #{<<"available">> := <<"2500000">>}}, balance(C, owner(MC))),
    %% Another wallet's signature moves nothing: a company's account (FirmAuth) refuses it at once and still waits.
    {202, #{<<"message">> := Msg2, <<"operation_id">> := Op2}} = post("/v1/transfers", #{from => P, to => C, amount => 100000}, owner(MP)),
    {403, #{<<"code">> := <<"NOT_A_SIGNER">>}} = post("/v1/operations/" ++ binary_to_list(Op2) ++ "/signature",
                                                      #{signature => eth_sign(Config, wallet(Config), Msg2)}, owner(MP)),
    {200, #{<<"state">> := <<"cancelled">>}} = post("/v1/operations/" ++ binary_to_list(Op2) ++ "/cancel", #{}, owner(MP)),
    ?assertMatch({200, #{<<"available">> := <<"500000">>}}, balance(P, owner(MP))).

consumer_settles(Config) ->
    #{c := C, wc := WC, mc := MC} = load(),
    {202, #{<<"message">> := Msg, <<"operation_id">> := Op}} = post("/v1/settlements", #{participant_id => C, amount => 2500000}, owner(MC)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature",
                                                #{signature => eth_sign(Config, WC, Msg)}, owner(MC)),
    ?assertMatch({200, #{<<"energy_debt">> := <<"500000">>, <<"available">> := <<"0">>}}, balance(C, owner(MC))),
    ?assertEqual(500000, al_recon:issued()),
    ?assertMatch({422, #{<<"code">> := _}}, post("/v1/settlements", #{participant_id => C, amount => 1}, owner(MC))).

agent_within_limits(Config) ->
    #{p := P, c := C, agent := Agent, wp := WP, wc := WC, mp := MP, mc := MC} = load(),
    %% The producer buys again from the operator, so the operator can fund its agent.
    {202, #{<<"message">> := M0, <<"operation_id">> := Op0}} = post("/v1/transfers", #{from => P, to => C, amount => 500000}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op0) ++ "/signature", #{signature => eth_sign(Config, WP, M0)}, owner(MP)),
    ?assertMatch({403, _}, post("/v1/limits", #{participant_id => Agent, per_tx => 100000, per_day => 200000, per_period => 300000}, owner(MP))),
    {202, #{<<"message">> := M1, <<"operation_id">> := Op1}} =
        post("/v1/limits", #{participant_id => Agent, per_tx => 100000, per_day => 200000, per_period => 300000}, owner(MC)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op1) ++ "/signature", #{signature => eth_sign(Config, WC, M1)}, owner(MC)),
    {202, #{<<"message">> := M2, <<"operation_id">> := Op2}} = post("/v1/transfers", #{from => C, to => Agent, amount => 300000}, owner(MC)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op2) ++ "/signature", #{signature => eth_sign(Config, WC, M2)}, owner(MC)),
    %% The agent pays at once: the gateway holds its key.
    {200, #{<<"state">> := <<"final">>}} = post("/v1/transfers", #{from => Agent, to => P, amount => 100000, purpose => <<"a quote">>}, owner(MC)),
    ?assertMatch({422, #{<<"code">> := <<"OVER_LIMIT_PER_TRANSFER">>}}, post("/v1/transfers", #{from => Agent, to => P, amount => 100001}, owner(MC))),
    ?assertMatch({200, #{<<"available">> := <<"200000">>}}, balance(Agent, owner(MC))).

reconciliation_and_audit(_) ->
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()),
    {200, #{<<"supply">> := Supply, <<"ledger_issued">> := Supply, <<"invariant_ok">> := true}} = req(get, "/v1/admin/chain", undefined, admin()),
    ?assertEqual(<<"500000">>, Supply),
    ?assertMatch({200, #{<<"ok">> := true}}, req(get, "/v1/admin/audit/verify", undefined, admin())),
    ?assertMatch({403, _}, post("/v1/admin/reconciliation/run", #{}, owner(uuid()))),
    {200, #{<<"reconciliations">> := [#{<<"ok">> := true} | _]}} = req(get, "/v1/admin/reconciliations", undefined, admin()),
    ?assertMatch({403, _}, req(get, "/v1/admin/reconciliations", undefined, owner(uuid()))),
    #{p := P} = load(),
    {200, #{<<"participants">> := [#{<<"participant_id">> := P}]}} =
        req(get, "/v1/admin/participants?energy_role=producer", undefined, admin()),
    ?assertMatch({200, #{<<"participants">> := [_]}}, req(get, "/v1/admin/participants?q=producer-1", undefined, admin())),
    ?assertMatch({403, _}, req(get, "/v1/admin/participants", undefined, owner(uuid()))).

events_by_company(_) ->
    #{mp := MP} = load(),
    {200, #{<<"events">> := Evs}} = req(get, "/v1/events?after=0", undefined, owner(MP)),
    Types = lists:usort([T || #{<<"event_type">> := T} <- Evs]),
    ?assert(lists:member(<<"ledger.transfer.final">>, Types)),
    ?assert(lists:member(<<"ledger.energy.reading.final">>, Types)),
    {200, #{<<"events">> := Other}} = req(get, "/v1/events?after=0", undefined, owner(uuid())),
    ?assertEqual([], [E || #{<<"event_type">> := <<"ledger.transfer.final">>} = E <- Other]).

%%--------------------------------------------------------------------
%% The policy (spec §7, §8)

%% More energy, a food producer buys AVER from the energy producer (a
%% transfer stands in for the sale) and funds GeoGame's pool.
geogame_pool_funded_by_a_food_producer(Config) ->
    #{p := P, c := C, wp := WP, mp := MP, meter_p := MeterP, meter_c := MeterC} = S = load(),
    {ok, #{account := PA}} = al_participant:find(P), {ok, #{account := CA}} = al_participant:find(C),
    H2 = ?H + 2,
    {200, _} = post("/v1/meter-readings", #{kind => <<"production">>, participant_id => P, hour => H2, amount => 5000000,
                    signature => meter_sign(Config, MeterP, reading_text(<<"production">>, PA, H2, 5000000))}, meters()),
    {200, #{<<"operation_id">> := R}} = post("/v1/meter-readings", #{kind => <<"consumption">>, participant_id => C, hour => H2, amount => 4000000,
                    signature => meter_sign(Config, MeterC, reading_text(<<"consumption">>, CA, H2, 4000000))}, meters()),
    final(R),
    WF = wallet(Config), MF = uuid(),
    {201, #{<<"participant_id">> := F}} = post("/v1/participants", #{type => company, external_id => <<"food-1">>, display_name => <<"Dobrich Foods EOOD">>, merchant_id => MF,
                                                                     eth_address => addr(WF)}, admin()),
    {201, #{<<"participant_id">> := Pool}} = post("/v1/participants", #{type => pool, external_id => <<"pool.geogame">>}, admin()),
    pay(Config, P, F, 2000000, WP, MP),
    pay(Config, F, Pool, 1500000, WF, MF),
    ?assertMatch({200, #{<<"available">> := <<"1500000">>}}, balance(Pool, admin())),
    save(S#{f => F, wf => WF, mf => MF, pool => Pool}).

rules_and_their_checks(_) ->
    #{pool := Pool, f := F} = load(),
    Rule = #{rule_id => <<"geogame.relay_finished">>, effect => credit, account_id => Pool, amount => 200000, eligible => [person],
             per_participant_day => 500000, budget_month => 1000000, source => geogame},
    ?assertMatch({403, _}, post("/v1/policy/rules", Rule, owner(uuid()))),
    ?assertMatch({400, #{<<"code">> := <<"money_in_rule">>}}, post("/v1/policy/rules", Rule#{price_eur => 1}, admin())),
    ?assertMatch({400, #{<<"code">> := <<"bad_rule">>}}, post("/v1/policy/rules", Rule#{account_id => F}, admin())),   % credits come from pools
    {201, #{<<"version">> := 1}} = post("/v1/policy/rules", Rule, admin()),
    {201, #{<<"version">> := 1}} = post("/v1/policy/rules", #{rule_id => <<"agents.quote">>, effect => charge, account_id => F,
                                                               amount => 100000, eligible => [agent], source => agents}, admin()),
    {200, #{<<"rules">> := Rules}} = req(get, "/v1/policy", undefined, owner(uuid())),
    ?assertEqual([<<"agents.quote">>, <<"geogame.relay_finished">>], lists:sort([R || #{<<"rule_id">> := R} <- Rules])).

credits_from_the_pool(Config) ->
    #{pool := Pool, agent := Agent} = S = load(),
    WPl = wallet(Config),
    {201, #{<<"participant_id">> := Player}} = post("/v1/participants", #{type => person, external_id => <<"player-1">>, display_name => <<"Maria Ivanova">>,
                                                                          eth_address => addr(WPl)}, service(<<"geogame">>)),
    Credit = fun(Ref, Who) -> post("/v1/credits", #{rule_id => <<"geogame.relay_finished">>, participant_id => Player, source_ref => Ref}, Who) end,
    {200, #{<<"state">> := <<"final">>, <<"operation_id">> := Op1}} = Credit(<<"relay-1">>, service(<<"geogame">>)),
    %% The same relay pays once, whoever asks again.
    ?assertMatch({200, #{<<"operation_id">> := Op1}}, Credit(<<"relay-1">>, service(<<"geogame">>))),
    ?assertMatch({403, #{<<"code">> := <<"not_the_rules_source">>}}, Credit(<<"relay-x">>, service(<<"vending">>))),
    ?assertMatch({403, _}, Credit(<<"relay-x">>, owner(uuid()))),
    ?assertMatch({403, #{<<"code">> := <<"not_eligible">>}},
                 post("/v1/credits", #{rule_id => <<"geogame.relay_finished">>, participant_id => Agent, source_ref => <<"relay-a">>}, service(<<"geogame">>))),
    {200, #{<<"state">> := <<"final">>}} = Credit(<<"relay-2">>, service(<<"geogame">>)),
    ?assertMatch({429, #{<<"code">> := <<"daily_limit_reached">>}}, Credit(<<"relay-3">>, service(<<"geogame">>))),
    ?assertMatch({200, #{<<"available">> := <<"400000">>}}, balance(Player, admin())),
    ?assertMatch({200, #{<<"available">> := <<"1100000">>}}, balance(Pool, admin())),
    %% A pool pays only what it holds.
    {201, _} = post("/v1/policy/rules", #{rule_id => <<"geogame.season_prize">>, effect => credit, account_id => Pool, amount => 5000000,
                                          eligible => [person], source => geogame}, admin()),
    ?assertMatch({409, #{<<"code">> := <<"pool_empty">>}},
                 post("/v1/credits", #{rule_id => <<"geogame.season_prize">>, participant_id => Player, source_ref => <<"season-1">>}, service(<<"geogame">>))),
    save(S#{player => Player, wpl => WPl}).

an_agent_pays_a_charge(_) ->
    #{agent := Agent, f := F} = load(),
    {200, #{<<"state">> := <<"final">>, <<"kind">> := <<"charge">>}} =
        post("/v1/charges", #{rule_id => <<"agents.quote">>, participant_id => Agent, source_ref => <<"quote-77">>}, service(<<"agents">>)),
    ?assertMatch({200, #{<<"available">> := <<"100000">>}}, balance(Agent, admin())),
    ?assertMatch({200, #{<<"available">> := <<"600000">>}}, balance(F, admin())).

reconciled_again(_) ->
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()),
    {200, #{<<"supply">> := Supply, <<"ledger_issued">> := Supply}} = req(get, "/v1/admin/chain", undefined, admin()),
    ?assertEqual(<<"4500000">>, Supply).

%%--------------------------------------------------------------------
%% The marketplace (MarketEscrow, docs/MARKET_FORMATS_v0.1.md §5): no admin. The
%% producer buys from the operator, directly (2 of 2); each step is signed by its
%% own wallet; the chain holds the deal and pays out.

a_market_deal_with_no_admin(Config) ->
    #{p := P, c := C, wp := WP, wc := WC, mp := MP, mc := MC} = load(),
    {ok, #{account := CA}} = al_participant:find(C),
    {200, #{<<"available">> := P0}} = balance(P, owner(MP)),
    {200, #{<<"available">> := C0}} = balance(C, owner(MC)),
    Ref = <<"0123456789abcdef0123456789abcdef">>,
    Signed = fun(Step, Body, W, M) ->
        {202, #{<<"message">> := Msg, <<"operation_id">> := Op}} = post("/v1/market/" ++ Step, Body, owner(M)),
        {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, W, Msg)}, owner(M))
    end,
    ?assertMatch({400, #{<<"code">> := <<"bad_ref">>}}, post("/v1/market/open", #{participant_id => P, ref => <<"x">>}, owner(MP))),
    ?assertMatch({403, _}, post("/v1/market/open", #{participant_id => P, ref => Ref, seller_account => CA, price => 1000, lock_ms => 60000}, owner(MC))),
    %% OD-5: a relay is paid in introductions, never in money
    ?assertMatch({400, #{<<"code">> := <<"relay_paid_in_money">>}},
                 post("/v1/market/open", #{participant_id => P, ref => Ref, seller_account => CA, price => 1000, fee => 10, lock_ms => 60000}, owner(MP))),
    Signed("open", #{participant_id => P, ref => Ref, seller_account => CA, relay_account => null, price => 1000, fee => 0, lock_ms => 600000}, WP, MP),
    Signed("pay", #{participant_id => P, ref => Ref, amount => 1000}, WP, MP),
    {200, #{<<"state">> := <<"held">>, <<"price">> := <<"1000">>, <<"relay">> := null}} = req(get, "/v1/market/deals/" ++ binary_to_list(Ref), undefined, owner(MC)),
    Signed("approve", #{participant_id => P, ref => Ref, outcome => release}, WP, MP),
    Signed("approve", #{participant_id => C, ref => Ref, outcome => release}, WC, MC),
    {200, #{<<"state">> := <<"released">>}} = req(get, "/v1/market/deals/" ++ binary_to_list(Ref), undefined, owner(MC)),
    ?assertEqual({200, integer_to_binary(binary_to_integer(P0) - 1000)}, avail(P, MP)),
    ?assertEqual({200, integer_to_binary(binary_to_integer(C0) + 1000)}, avail(C, MC)).

avail(Id, M) -> {S, #{<<"available">> := A}} = balance(Id, owner(M)), {S, A}.

%% A person's own agent (Messenger protocol 2.3 §9.3): its chain key is the agent's
%% alone. The owner gets a text, the agent signs it, the account opens; the owner
%% funds it and sets its limits; the agent's escrow steps are prepared here and
%% signed by the agent (network_id || BLAKE2b(tx)). The Ledger never has the key.
a_persons_agent_with_its_own_key(Config) ->
    #{player := Player, wpl := WPl, p := P} = load(),
    Public = fun(Path, Body) -> req(post, Path, Body, undefined) end,
    {200, #{<<"nonce">> := N0, <<"message">> := M0}} = Public("/v1/citizen/challenge", #{eth_address => addr(WPl)}),
    {200, #{<<"token">> := T}} = Public("/v1/citizen/session", #{nonce => N0, signature => eth_sign(Config, WPl, M0)}),
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    Ak = ak(Pub),
    Sign = fun(Bytes) -> binary:encode_hex(crypto:sign(eddsa, none, Bytes, [Priv, ed25519]), lowercase) end,
    {201, #{<<"nonce">> := N, <<"message">> := M, <<"sign_bytes">> := SB}} = post("/v1/agents/challenge", #{name => <<"phone-assistant">>}, T),
    ?assertEqual(binary:encode_hex(M, lowercase), SB),
    %% Another key's signature opens nothing.
    {OtherPub, OtherPriv} = crypto:generate_key(eddsa, ed25519),
    ?assertMatch({400, #{<<"code">> := <<"BAD_SIGNATURE">>}},
                 post("/v1/agents", #{nonce => N, account => ak(OtherPub), signature => Sign(M)}, T)),
    _ = OtherPriv,
    {201, #{<<"nonce">> := N2, <<"message">> := M2}} = post("/v1/agents/challenge", #{name => <<"phone-assistant">>}, T),
    {201, #{<<"participant_id">> := Agent, <<"type">> := <<"agent">>, <<"owner_id">> := Player, <<"account">> := Ak}} =
        post("/v1/agents", #{nonce => N2, account => Ak, signature => Sign(M2)}, T),
    ?assertMatch({409, _}, post("/v1/agents", #{nonce => N2, account => Ak, signature => Sign(M2)}, T)),
    %% The owner funds it and sets its limits, each with the owner's wallet.
    Wallet = fun(#{<<"operation_id">> := Op, <<"message">> := Msg}) ->
        {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WPl, Msg)}, T) end,
    {202, Fund} = post("/v1/transfers", #{from => Player, to => Agent, amount => 20000}, T), Wallet(Fund),
    {202, Lim} = post("/v1/limits", #{participant_id => Agent, per_tx => 10000, per_day => 20000, per_period => 20000}, T), Wallet(Lim),
    %% The agent's escrow steps: prepared here, signed by the agent's own key.
    {ok, #{account := PA}} = al_participant:find(P),
    Ref = <<"fedcba9876543210fedcba9876543210">>,
    Agent_ = fun(Step, Body) ->
        {202, #{<<"operation_id">> := Op, <<"sign_bytes">> := Bytes, <<"tx">> := <<"tx_", _/binary>>}} =
            post("/v1/market/" ++ Step, Body#{participant_id => Agent, ref => Ref}, T),
        %% A wallet signature is not the agent's: refused as the wrong format.
        ?assertMatch({400, _}, post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WPl, <<"x">>)}, T)),
        post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => Sign(binary:decode_hex(Bytes))}, T) end,
    ?assertMatch({200, #{<<"state">> := <<"final">>}}, Agent_("open", #{seller_account => PA, price => 5000, fee => 0, lock_ms => 600000})),
    ?assertMatch({200, #{<<"state">> := <<"final">>}}, Agent_("pay", #{amount => 5000})),
    {200, #{<<"state">> := <<"held">>, <<"buyer">> := Ak}} = req(get, "/v1/market/deals/" ++ binary_to_list(Ref), undefined, T),
    ?assertMatch({200, #{<<"available">> := <<"15000">>}}, balance(Agent, T)).

%% AVER at a vending machine (TECHUPGRADE_AVER_VENDING_PAYMENTS.md §4.5, §5.1): Averato
%% Vending asks for payment into the machine's account; the customer pays with their own
%% wallet; what did not come out goes back from the machine's account to whoever paid,
%% automatically (within the limits its operator set), keyed so it never happens twice,
%% and never more than was paid. Averato Vending never learns who paid.
a_machine_refunds_what_did_not_come_out(Config) ->
    #{p := P, wp := WP, mp := MP, f := F, wf := WF, mf := MF} = load(),
    Vending = service(<<"vending">>),
    {201, #{<<"participant_id">> := Mach}} = post("/v1/participants", #{type => machine, owner_id => F, display_name => <<"Machine 6">>}, owner(MF)),
    {202, #{<<"message">> := LM, <<"operation_id">> := LOp}} =
        post("/v1/limits", #{participant_id => Mach, per_tx => 5000000, per_day => 20000000, per_period => 50000000}, owner(MF)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(LOp) ++ "/signature", #{signature => eth_sign(Config, WF, LM)}, owner(MF)),
    {201, #{<<"request_id">> := R}} = post("/v1/payment-requests", #{payee_id => Mach, amount => 750000, purpose => <<"Machine 6">>,
                                                                     ref => <<"m6-20261202-000001">>, expires_in => 120}, Vending),
    Refund = fun(Body) -> post("/v1/payment-requests/" ++ binary_to_list(R) ++ "/refund", Body, Vending) end,
    ?assertMatch({409, #{<<"code">> := <<"not_paid">>}}, Refund(#{key => <<"full">>})),
    {202, #{<<"message">> := M, <<"operation_id">> := Op}} = post("/v1/transfers", #{from => P, to => Mach, amount => 750000, request_id => R}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, M)}, owner(MP)),
    {200, #{<<"available">> := P0}} = balance(P, admin()),
    %% One item of three did not come out: 250000 back, at once (the machine's key is the gateway's).
    {200, #{<<"result">> := <<"created">>, <<"amount">> := <<"250000">>, <<"operation">> := #{<<"state">> := <<"final">>}} = R1} =
        Refund(#{key => <<"dispensed-k1">>, amount => 250000, reason => <<"not dispensed at machine 6">>}),
    ?assertNot(lists:member(P, maps:values(R1))),                                  % who paid is never said
    ok = until_balance(P, binary_to_integer(P0) + 250000),
    ?assertMatch({200, #{<<"result">> := <<"duplicate">>}}, Refund(#{key => <<"dispensed-k1">>, amount => 250000})),
    ?assertMatch({409, #{<<"code">> := <<"more_than_paid">>}}, Refund(#{key => <<"k2">>, amount => 500001})),
    ?assertMatch({403, _}, post("/v1/payment-requests/" ++ binary_to_list(R) ++ "/refund", #{key => <<"x">>}, owner(MP))),
    %% Cancel and pay at once (§5.1): "full" refunds what is left, once.
    {200, #{<<"result">> := <<"created">>, <<"amount">> := <<"500000">>}} = Refund(#{key => <<"full">>}),
    ?assertMatch({200, #{<<"result">> := <<"duplicate">>}}, Refund(#{key => <<"full">>})),
    ?assertMatch({200, #{<<"result">> := <<"nothing_left">>}}, Refund(#{key => <<"full-again">>})),
    ok = until_balance(P, binary_to_integer(P0) + 750000).

%% The energy desk (owner, 23 Dec 2026): a company registered as a trader links customers to meters from its desk;
%% the desk signs in with the Messenger (a member scans and approves), and its session reads only its company's
%% energy, customers and meters, and moves nothing.
the_energy_desk(Config) ->
    #{p := P, player := Pl, wpl := WPl} = load(),
    {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(WPl)}, undefined),
    {200, #{<<"token">> := T}} = req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, WPl, M)}, undefined),
    %% P (a producer) becomes a trader too; only an admin registers one.
    ?assertMatch({403, _}, post("/v1/energy/traders", #{participant_id => P}, T)),
    ?assertMatch({404, #{<<"code">> := <<"not_a_trader">>}}, req(get, "/v1/traders/" ++ binary_to_list(P), undefined, admin())),
    {200, #{<<"licence_ref">> := <<"trader:ref-1">>, <<"producer">> := true}} =
        post("/v1/energy/traders", #{participant_id => P, licence_ref => <<"trader:ref-1">>}, admin()),
    %% The desk: not approved yet, then approved by a member, collected once.
    {201, #{<<"login_id">> := L, <<"secret">> := Sec, <<"qr">> := <<"averato-desk:", _/binary>>}} = req(post, "/v1/desk/logins", #{}, undefined),
    Collect = fun(S) -> req(post, "/v1/desk/logins/" ++ binary_to_list(L) ++ "/session", #{secret => S}, undefined) end,
    {202, #{<<"state">> := <<"waiting">>}} = Collect(Sec),
    ?assertMatch({401, #{<<"code">> := <<"bad_secret">>}}, Collect(<<"x">>)),
    {200, #{<<"state">> := <<"waiting">>, <<"what">> := <<"Averato energy desk">>}} = req(get, "/v1/desk/logins/" ++ binary_to_list(L), undefined, T),
    Decide = "/v1/desk/logins/" ++ binary_to_list(L) ++ "/decide",
    ?assertMatch({403, #{<<"code">> := <<"not_a_member">>}}, post(Decide, #{participant_id => P, approve => true}, T)),
    {201, _} = post("/v1/participants/" ++ binary_to_list(P) ++ "/members", #{person_id => Pl, role => <<"operator">>}, admin()),
    {200, #{<<"state">> := <<"approved">>}} = post(Decide, #{participant_id => P, approve => true}, T),
    ?assertMatch({409, _}, post(Decide, #{participant_id => P, approve => true}, T)),
    {200, #{<<"token">> := D, <<"company">> := #{<<"participant_id">> := P, <<"trader">> := true, <<"producer">> := true, <<"role">> := <<"operator">>}}} = Collect(Sec),
    ?assertMatch({409, _}, Collect(Sec)),
    %% The desk's session: its company's views, nothing else, and it moves nothing.
    {200, #{<<"customers">> := 0}} = req(get, "/v1/traders/" ++ binary_to_list(P), undefined, D),
    {200, #{<<"companies">> := Cos}} = req(get, "/v1/me/participants", undefined, T),
    [#{<<"producer">> := true, <<"trader">> := true}] = [Co || #{<<"participant_id">> := Id} = Co <- Cos, Id =:= P],
    {200, #{<<"meters">> := [_ | _]}} = req(get, "/v1/producers/" ++ binary_to_list(P) ++ "/meters", undefined, D),
    {200, #{<<"available">> := _}} = balance(P, D),
    ?assertMatch({401, #{<<"code">> := <<"not_for_the_desk">>}}, req(get, "/v1/accounts/" ++ binary_to_list(Pl) ++ "/balance", undefined, D)),
    ?assertMatch({401, #{<<"code">> := <<"not_for_the_desk">>}}, post("/v1/transfers", #{from => P, to => Pl, amount => 1}, D)),
    ?assertMatch({401, #{<<"code">> := <<"not_for_the_desk">>}}, req(get, "/v1/desk/logins/" ++ binary_to_list(L), undefined, D)),
    %% The trader links a customer to a meter from its desk; it becomes the trader's customer.
    WK = wallet(Config), MeterK = meter(Config),
    {201, #{<<"participant_id">> := K}} =
        post("/v1/participants", #{type => company, external_id => <<"desk-customer-1">>, display_name => <<"Bakery Primorski OOD">>, eth_address => addr(WK)}, admin()),
    Link = #{participant_id => K, producer_id => P, meter_key => maddr(MeterK), household => false},
    ?assertMatch({403, _}, post("/v1/energy/consumers", Link, D)),                                % without trader_id: the admin's
    {200, _} = post("/v1/energy/consumers", Link#{trader_id => P}, D),
    {200, #{<<"customers">> := [#{<<"participant_id">> := K, <<"name">> := <<"Bakery Primorski OOD">>, <<"status">> := <<"settled">>,
                                  <<"supplier">> := #{<<"participant_id">> := P},
                                  <<"registered_by">> := #{<<"who">> := <<"energy_trader">>, <<"trader_id">> := P}}]}} =
        req(get, "/v1/traders/" ++ binary_to_list(P) ++ "/customers", undefined, D),
    {200, #{<<"totals">> := #{<<"metered">> := _, <<"matched">> := _, <<"grid">> := _}}} =
        req(get, "/v1/traders/" ++ binary_to_list(P) ++ "/energy?step=day", undefined, D),
    {200, #{<<"meters">> := [#{<<"participant_id">> := K}]}} = req(get, "/v1/traders/" ++ binary_to_list(P) ++ "/meters", undefined, D),
    {200, _, Csv} = raw("/v1/traders/" ++ binary_to_list(P) ++ "/exports/customers?format=csv", D),
    ?assertMatch({_, _}, binary:match(Csv, <<"Bakery Primorski OOD">>)),
    %% A member of another company can't open this trader's views; a declined sign-in can't be collected.
    ?assertMatch({404, _}, req(get, "/v1/traders/" ++ binary_to_list(P) ++ "/customers", undefined, owner(uuid()))),
    %% A service asks, with the person's own session, whether their wallet signed a text (the AIP's mandates).
    Txt = <<"Averato investment mandate\nInvestor: test">>,
    {200, #{<<"valid">> := true}} = post("/v1/me/verify-signature", #{message => Txt, signature => eth_sign(Config, WPl, Txt)}, T),
    {200, #{<<"valid">> := false}} = post("/v1/me/verify-signature", #{message => Txt, signature => eth_sign(Config, wallet(Config), Txt)}, T),
    ?assertMatch({401, _}, post("/v1/me/verify-signature", #{message => Txt, signature => <<"0x">>}, D)),
    {201, #{<<"login_id">> := L2, <<"secret">> := Sec2}} = req(post, "/v1/desk/logins", #{}, undefined),
    {200, #{<<"state">> := <<"declined">>}} = post("/v1/desk/logins/" ++ binary_to_list(L2) ++ "/decide", #{approve => false}, T),
    ?assertMatch({409, _}, req(post, "/v1/desk/logins/" ++ binary_to_list(L2) ++ "/session", #{secret => Sec2}, undefined)).

%% An Aeternity account id: ak_ + base58(public key ++ the first 4 bytes of SHA-256(SHA-256(key))).
ak(Pub) ->
    <<C:4/binary, _/binary>> = crypto:hash(sha256, crypto:hash(sha256, Pub)),
    <<"ak_", (b58(<<Pub/binary, C/binary>>))/binary>>.
b58(Bin) ->
    A = <<"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz">>,
    Zeros = length(lists:takewhile(fun(B) -> B =:= 0 end, binary_to_list(Bin))),
    Enc = fun F(0, Acc) -> Acc; F(N, Acc) -> F(N div 58, [binary:at(A, N rem 58) | Acc]) end,
    list_to_binary(lists:duplicate(Zeros, $1) ++ Enc(binary:decode_unsigned(Bin), [])).

%%--------------------------------------------------------------------
%% AVERi (spec §7b)

averi_price_projects_and_investors(Config) ->
    S = load(),
    ?assertMatch({403, _}, post("/v1/admin/kwh-price", #{eur_per_kwh => <<"0.15">>, source => <<"test">>}, owner(uuid()))),
    ?assertMatch({400, #{<<"code">> := <<"bad_price">>}}, post("/v1/admin/kwh-price", #{eur_per_kwh => <<"0.15">>}, admin())),
    {201, #{<<"eur_per_kwh">> := <<"0.150000">>}} =
        post("/v1/admin/kwh-price", #{eur_per_kwh => <<"0.15">>, source => <<"IBEX DAM Oct 2026 + network (test)">>}, admin()),
    ?assertMatch({200, #{<<"price">> := #{<<"eur_per_kwh">> := <<"0.150000">>}}}, req(get, "/v1/kwh-price", undefined, owner(uuid()))),
    WD = wallet(Config), MD = uuid(),
    {201, #{<<"participant_id">> := Dpk}} = post("/v1/participants", #{type => company, external_id => <<"dpk-solar-a">>, display_name => <<"Solar Park A DPK">>,
                                                                       merchant_id => MD, eth_address => addr(WD)}, admin()),
    ?assertMatch({403, _}, post("/v1/averi/projects", #{project_id => <<"solar-park-a">>, company_id => Dpk}, service(<<"investment">>))),
    {200, #{<<"kind">> := <<"averi_project">>}} = post("/v1/averi/projects", #{project_id => <<"solar-park-a">>, company_id => Dpk}, admin()),
    payments_route(MD),                                  % the project's company has a bank route in Payments
    WI = wallet(Config),
    {201, #{<<"participant_id">> := Inv}} = post("/v1/participants", #{type => person, external_id => <<"investor-1">>, display_name => <<"Georgi Petrov">>,
                                                                       eth_address => addr(WI)}, service(<<"investment">>)),
    ?assertMatch({403, #{<<"code">> := <<"investor_not_verified">>}},
                 post("/v1/averi/purchases", #{investor_id => Inv, project_id => <<"solar-park-a">>, eur_amount => <<"1500">>}, service(<<"investment">>))),
    ?assertMatch({403, _}, post("/v1/averi/investors", #{participant_id => Inv}, service(<<"geogame">>))),
    {200, #{<<"kind">> := <<"averi_investor">>}} = post("/v1/averi/investors", #{participant_id => Inv}, service(<<"investment">>)),
    save(S#{dpk => Dpk, md => MD, investor => Inv}).

averi_bought_at_a_locked_price(_) ->
    #{investor := Inv, dpk := Dpk, md := MD} = S = load(),
    Buy = fun(Eur) -> post("/v1/averi/purchases", #{investor_id => Inv, project_id => <<"solar-park-a">>, eur_amount => Eur}, service(<<"investment">>)) end,
    %% €1 500 at €0.15 per kWh = 10 000 kWh = 10 AVERi (1 AVERi = 1 MWh); Payments is asked for the euros, to the project's company.
    {201, #{<<"purchase_id">> := P1, <<"amount">> := <<"10000000">>, <<"averi">> := <<"10.000000">>, <<"state">> := <<"awaiting_payment">>,
            <<"payment_ref">> := R1, <<"pay_to">> := #{<<"bank">> := #{<<"iban">> := _}}, <<"company">> := #{<<"company_id">> := Dpk}}} = Buy(<<"1500">>),
    ?assertMatch(#{<<"payee_id">> := MD, <<"kind">> := <<"averi_investment">>, <<"amount">> := <<"1500.00">>, <<"source_ref">> := P1},
                 payments_request(R1)),
    %% A new price does not change an order already made.
    {201, _} = post("/v1/admin/kwh-price", #{eur_per_kwh => <<"0.20">>, source => <<"test">>}, admin()),
    {201, #{<<"purchase_id">> := P2, <<"amount">> := <<"5000000">>, <<"payment_ref">> := R2}} = Buy(<<"1000.00">>),
    ?assertMatch({200, #{<<"amount">> := <<"10000000">>, <<"eur_per_kwh">> := <<"0.150000">>}},
                 req(get, "/v1/averi/purchases/" ++ binary_to_list(P1), undefined, service(<<"investment">>))),
    %% Marked paid by hand (an admin or Payments itself) ...
    Paid = fun(P, Eur, Ref, Who) -> post("/v1/averi/purchases/" ++ binary_to_list(P) ++ "/paid", #{eur_paid => Eur, payment_ref => Ref}, Who) end,
    ?assertMatch({403, _}, Paid(P1, <<"1500">>, R1, service(<<"investment">>))),
    ?assertMatch({409, #{<<"code">> := <<"amount_mismatch">>}}, Paid(P1, <<"1400">>, R1, service(<<"payments">>))),
    ?assertMatch({409, #{<<"code">> := <<"payment_ref_mismatch">>}}, Paid(P2, <<"1000">>, R1, service(<<"payments">>))),
    {200, #{<<"state">> := <<"issued">>, <<"operation_id">> := Op1}} = Paid(P1, <<"1500.00">>, R1, service(<<"payments">>)),
    final(Op1),
    %% ... or, normally, from Payments' event feed: the company confirms the transfer.
    payments_paid(R2, <<"1000.00">>),
    _ = al_payments_follower:run_now(),
    {200, #{<<"state">> := <<"issued">>, <<"operation_id">> := Op2}} = req(get, "/v1/averi/purchases/" ++ binary_to_list(P2), undefined, admin()),
    final(Op2),
    ?assertMatch({200, #{<<"projects">> := [#{<<"project_id">> := <<"solar-park-a">>, <<"amount">> := <<"15000000">>}]}},
                 req(get, "/v1/averi/holdings/" ++ binary_to_list(Inv), undefined, admin())),
    save(S).

averi_retired_by_vclaw(_) ->
    #{investor := Inv} = load(),
    Retire = fun(Amt, Ref, Who) -> post("/v1/averi/retirements", #{investor_id => Inv, project_id => <<"solar-park-a">>, amount => Amt,
                                                                   reason => shares, book_ref => Ref}, Who) end,
    ?assertMatch({403, _}, Retire(6000000, <<"book-1">>, service(<<"geogame">>))),
    {200, #{<<"operation_id">> := Op}} = Retire(6000000, <<"book-1">>, vclaw()),
    final(Op),
    ?assertMatch({409, #{<<"code">> := <<"book_ref_used">>}}, Retire(6000000, <<"book-1">>, vclaw())),
    ?assertMatch({422, #{<<"code">> := <<"INSUFFICIENT_BALANCE">>}}, Retire(10000000, <<"book-2">>, vclaw())),
    ?assertMatch({200, #{<<"projects">> := [#{<<"amount">> := <<"9000000">>}]}},
                 req(get, "/v1/averi/holdings/" ++ binary_to_list(Inv), undefined, admin())).

%% An investor without any wallet (an AVERi-only account); a project whose
%% company has no bank route in Payments; an order cancelled (a lapsed
%% subscription), whose payment arriving later issues nothing.
averi_cancelled_lapsed_and_unroutable(Config) ->
    {201, #{<<"participant_id">> := Inv, <<"type">> := <<"investor">>, <<"eth_address">> := null}} =
        post("/v1/participants", #{type => investor, external_id => <<"aip-investor-2">>, display_name => <<"Elena Dimitrova">>}, service(<<"investment">>)),
    {200, _} = post("/v1/averi/investors", #{participant_id => Inv}, service(<<"investment">>)),
    WN = wallet(Config),
    {201, #{<<"participant_id">> := NoRoute}} = post("/v1/participants", #{type => company, external_id => <<"dpk-no-route">>, display_name => <<"Wind B DPK">>,
                                                                           merchant_id => uuid(), eth_address => addr(WN)}, admin()),
    {200, _} = post("/v1/averi/projects", #{project_id => <<"wind-b">>, company_id => NoRoute}, admin()),
    ?assertMatch({409, #{<<"code">> := <<"no_account_in_effect">>}},
                 post("/v1/averi/purchases", #{investor_id => Inv, project_id => <<"wind-b">>, eur_amount => <<"200">>}, service(<<"investment">>))),
    {201, #{<<"purchase_id">> := P, <<"payment_ref">> := R}} =
        post("/v1/averi/purchases", #{investor_id => Inv, project_id => <<"solar-park-a">>, eur_amount => <<"200">>}, service(<<"investment">>)),
    ?assertMatch({403, _}, post("/v1/averi/purchases/" ++ binary_to_list(P) ++ "/cancel", #{}, service(<<"geogame">>))),
    {200, #{<<"state">> := <<"cancelled">>}} = post("/v1/averi/purchases/" ++ binary_to_list(P) ++ "/cancel", #{}, service(<<"investment">>)),
    ?assertMatch(#{<<"state">> := <<"cancelled">>}, payments_request(R)),
    payments_paid(R, <<"200.00">>),
    _ = al_payments_follower:run_now(),
    ?assertMatch({200, #{<<"state">> := <<"cancelled">>}}, req(get, "/v1/averi/purchases/" ++ binary_to_list(P), undefined, admin())),
    ?assertMatch({200, #{<<"projects">> := []}}, req(get, "/v1/averi/holdings/" ++ binary_to_list(Inv), undefined, admin())).

averi_kept_apart_from_aver(_) ->
    {200, #{<<"supply">> := <<"4500000">>, <<"ledger_issued">> := <<"4500000">>,
            <<"averi">> := #{<<"ok">> := true, <<"chain_supply">> := <<"9000000">>}}} = req(get, "/v1/admin/chain", undefined, admin()),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%%--------------------------------------------------------------------
%% A participant's own view of the Payment Rings (al_rings; averato_payment_rings docs/MESSENGER_AND_RINGS.md §7)

rings_citizen_view(_) ->
    #{c := C, mc := MC, mp := MP, p := P} = load(),
    Q = fun(Path, Tok) -> req(get, Path ++ "?participant_id=" ++ binary_to_list(C), undefined, Tok) end,
    %% The consumer (a company) still owes 4.5 kWh from an old cycle: restricted, and its supply may be stopped.
    {200, #{<<"owed">> := <<"4500000">>, <<"status">> := <<"blocked">>, <<"blocked">> := true, <<"household">> := false,
            <<"supply_stop">> := true, <<"essential_cover">> := Cover, <<"expected_rest">> := Rest, <<"cycle_hours">> := _,
            <<"producer">> := #{<<"name">> := _}}} = Q("/v1/energy/bill", owner(MC)),
    ?assertEqual(binary_to_integer(Cover), 4500000 + binary_to_integer(Rest)),
    %% the debt is from an earlier cycle: all of it overdue, named with the cycle it comes from
    ?assertMatch({200, #{<<"overdue">> := <<"4500000">>, <<"this_cycle">> := <<"0">>,
                         <<"overdue_cycle">> := #{<<"cycle_from">> := _, <<"cycle_to">> := _}}}, Q("/v1/energy/bill", owner(MC))),
    {200, #{<<"days">> := Days}} = Q("/v1/energy/consumption", owner(MC)),
    ?assert(is_list(Days)),
    ?assertMatch({404, #{<<"code">> := <<"no_essential_credit">>}}, Q("/v1/credit/essential", owner(MC))),
    %% Headroom: 20 % of the balance above the essential cover; nothing when the balance is below it.
    {200, #{<<"essential_cover">> := Cover, <<"investable_pct">> := 20, <<"headroom">> := H, <<"balance">> := Bal}} =
        Q("/v1/investment/headroom", owner(MC)),
    ?assertEqual(max(0, (binary_to_integer(Bal) - binary_to_integer(Cover)) * 20 div 100), binary_to_integer(H)),
    %% Another company sees nothing of it; a producer is not a consumer.
    ?assertMatch({404, _}, Q("/v1/energy/bill", owner(MP))),
    ?assertMatch({404, #{<<"code">> := <<"not_a_consumer">>}},
                 req(get, "/v1/energy/bill?participant_id=" ++ binary_to_list(P), undefined, owner(MP))).

%% Interest-free credit lines (EnergyMint set_line / draw / repay / settle_with_credit; owner's decisions C4, C8):
%% a firm draws new AVER and repays it; a household settles partly from its essential line, signing the split.
interest_free_credit_lines(Config) ->
    #{c := C, mc := MC, p := P, meter_p := MP, player := Pl, wpl := WPl, wp := WFirm, mp := MFirm} = load(),
    {ok, #{account := PA}} = al_participant:find(P), {ok, #{account := PlA}} = al_participant:find(Pl),
    Sign = fun(Op, Msg, Wallet, Tok) -> post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, Wallet, Msg)}, Tok) end,
    Bal = fun(Id) -> {200, #{<<"available">> := X}} = balance(Id, admin()), binary_to_integer(X) end,
    %% A firm's line, drawn and repaid by the firm's own wallet.
    ?assertMatch({403, _}, post("/v1/credit/lines", #{participant_id => C, kind => <<"firm">>, limit => 1000000}, owner(MC))),
    ?assertMatch({400, #{<<"code">> := <<"firm_line_for_companies">>}},                 % not for a person (owner, 16 Dec)
                 post("/v1/credit/lines", #{participant_id => Pl, kind => <<"firm">>, limit => 1000000}, admin())),
    %% C8: no new credit while restricted. The consumer company C owes electricity from an earlier cycle: its line is
    %% opened, but a draw is refused by the chain until it settles.
    {200, _} = post("/v1/credit/lines", #{participant_id => C, kind => <<"firm">>, limit => 1000000}, admin()),
    %% (refused when the Ledger prepares it, so nobody is asked to sign a draw the chain would refuse)
    ?assertMatch({422, #{<<"code">> := <<"BLOCKED_UNSETTLED_DEBT">>}},
                 post("/v1/credit/draw", #{participant_id => C, amount => 400000}, owner(MC))),
    %% A firm without electricity debt (the producer company P) draws and repays.
    {200, _} = post("/v1/credit/lines", #{participant_id => P, kind => <<"firm">>, limit => 1000000}, admin()),
    C0 = Bal(P),
    {202, #{<<"operation_id">> := D, <<"message">> := DM}} = post("/v1/credit/draw", #{participant_id => P, amount => 400000}, owner(MFirm)),
    {200, #{<<"state">> := <<"final">>}} = Sign(D, DM, WFirm, owner(MFirm)),
    ok = until_balance(P, C0 + 400000),
    %% the firm reads its own line (M-7): kind, limit, drawn, room; interest-free, no fee
    LineOf = fun(Tok) -> req(get, "/v1/credit/line?participant_id=" ++ binary_to_list(P), undefined, Tok) end,
    {200, #{<<"kind">> := <<"firm">>, <<"limit">> := <<"1000000">>, <<"drawn">> := <<"400000">>, <<"room">> := <<"600000">>,
            <<"interest_free">> := true, <<"fee">> := <<"0">>, <<"only_for">> := null}} = LineOf(owner(MFirm)),
    ?assertMatch({404, _}, LineOf(owner(uuid()))),
    %% never below what is drawn (Payment Rings §8, crisis rule)
    ?assertMatch({422, #{<<"code">> := <<"BELOW_DRAWN">>}},
                 post("/v1/credit/lines", #{participant_id => P, kind => <<"firm">>, limit => 100000}, admin())),
    {202, #{<<"operation_id">> := Rp, <<"message">> := RM}} = post("/v1/credit/repay", #{participant_id => P, amount => 400000}, owner(MFirm)),
    {200, #{<<"state">> := <<"final">>}} = Sign(Rp, RM, WFirm, owner(MFirm)),
    ok = until_balance(P, C0),
    {200, #{<<"drawn">> := <<"0">>, <<"room">> := <<"1000000">>}} = LineOf(owner(MFirm)),
    %% An essential line only for a household: the company is refused by the chain.
    ?assertMatch({422, #{<<"code">> := <<"NOT_A_HOUSEHOLD">>}},
                 post("/v1/credit/lines", #{participant_id => C, kind => <<"essential">>, limit => 1000000}, admin())),
    %% The person becomes a consumer (a household by default, C8) and uses 1 kWh at a new hour.
    MPl = meter(Config),
    {200, #{<<"kind">> := <<"consumer">>}} = post("/v1/energy/consumers", #{participant_id => Pl, producer_id => P, meter_key => maddr(MPl)}, admin()),
    {200, #{<<"household">> := true}} = req(get, "/v1/energy/bill?participant_id=" ++ binary_to_list(Pl), undefined, admin()),
    Hr = ?H + 600,
    Reading = fun(Kind, Id, Acct, Meter, Amount) -> #{kind => Kind, participant_id => Id, hour => Hr, amount => Amount,
                                                      signature => meter_sign(Config, Meter, reading_text(Kind, Acct, Hr, Amount))} end,
    {200, _} = post("/v1/meter-readings", Reading(<<"production">>, P, PA, MP, 2000000), meters()),
    {200, #{<<"operation_id">> := RdOp}} = post("/v1/meter-readings", Reading(<<"consumption">>, Pl, PlA, MPl, 1000000), meters()),
    final(RdOp),
    %% C8: the household now owes 1 kWh from an earlier cycle. It is restricted (in this view `status: blocked' and
    %% `blocked: true' mean restricted, al_rings), never cut off: no supply stop, and its new readings are still
    %% accepted (a company's would be refused, UNSETTLED_DEBT). A zero reading adds no debt.
    {200, #{<<"household">> := true, <<"status">> := <<"blocked">>, <<"blocked">> := true, <<"supply_stop">> := false,
            <<"overdue">> := <<"1000000">>}} =
        req(get, "/v1/energy/bill?participant_id=" ++ binary_to_list(Pl), undefined, admin()),
    HrC8 = Hr + 2,
    ReadingC8 = fun(Kind, Id, Acct, Meter, Amount) -> #{kind => Kind, participant_id => Id, hour => HrC8, amount => Amount,
                                                        signature => meter_sign(Config, Meter, reading_text(Kind, Acct, HrC8, Amount))} end,
    {200, _} = post("/v1/meter-readings", ReadingC8(<<"production">>, P, PA, MP, 1000000), meters()),
    {200, #{<<"operation_id">> := RdC8}} = post("/v1/meter-readings", ReadingC8(<<"consumption">>, Pl, PlA, MPl, 0), meters()),
    ok = final(RdC8),
    ?assertMatch({404, #{<<"code">> := <<"no_essential_credit">>}},
                 req(get, "/v1/credit/essential?participant_id=" ++ binary_to_list(Pl), undefined, admin())),
    {200, _} = post("/v1/credit/lines", #{participant_id => Pl, kind => <<"essential">>, limit => 2000000}, admin()),
    {200, #{<<"limit">> := <<"2000000">>, <<"drawn">> := <<"0">>, <<"only_for">> := <<"electricity">>}} =
        req(get, "/v1/credit/essential?participant_id=" ++ binary_to_list(Pl), undefined, admin()),
    %% Settling 1 kWh with less than that in hand: the Ledger proposes the split, the person's wallet signs it.
    B0 = Bal(Pl),
    FromBalance = min(B0, 1000000), FromCredit = 1000000 - FromBalance,
    true = FromCredit > 0,
    {202, #{<<"operation_id">> := Op, <<"message">> := Msg, <<"from_balance">> := FB, <<"from_credit">> := FC}} =
        post("/v1/settlements", #{participant_id => Pl, amount => 1000000}, admin()),
    ?assertEqual({integer_to_binary(FromBalance), integer_to_binary(FromCredit)}, {FB, FC}),
    {200, #{<<"state">> := <<"final">>}} = Sign(Op, Msg, WPl, admin()),
    {200, #{<<"drawn">> := FC}} = req(get, "/v1/credit/essential?participant_id=" ++ binary_to_list(Pl), undefined, admin()),
    ?assertMatch({200, #{<<"energy_debt">> := <<"0">>}}, balance(Pl, admin())),
    {200, #{<<"credit_drawn">> := FC}} = req(get, "/v1/investment/headroom?participant_id=" ++ binary_to_list(Pl), undefined, admin()),
    %% The person repays from their own session without naming themselves (as /settlements): the Ledger finds the line.
    {200, #{<<"nonce">> := PlNonce, <<"message">> := PlMsg}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(WPl)}, undefined),
    {200, #{<<"token">> := PlTok}} = req(post, "/v1/citizen/session", #{nonce => PlNonce, signature => eth_sign(Config, WPl, PlMsg)}, undefined),
    {RS, RB} = post("/v1/credit/repay", #{amount => 1}, PlTok),
    ct:pal("repay without participant_id: ~p ~p", [RS, RB]),
    false = (RS =:= 404),
    %% Automatic settlement (P-2): another kWh in an old cycle; the household's own instruction (5 AVER per 30 days)
    %% and its choice to let the line cover the rest, each signed by its wallet; then the Ledger's run settles the bill.
    Hr2 = Hr + 1,
    Reading2 = fun(Kind, Id, Acct, Meter, Amount) -> #{kind => Kind, participant_id => Id, hour => Hr2, amount => Amount,
                                                       signature => meter_sign(Config, Meter, reading_text(Kind, Acct, Hr2, Amount))} end,
    {200, _} = post("/v1/meter-readings", Reading2(<<"production">>, P, PA, MP, 2000000), meters()),
    {200, #{<<"operation_id">> := RdOp2}} = post("/v1/meter-readings", Reading2(<<"consumption">>, Pl, PlA, MPl, 1000000), meters()),
    final(RdOp2),
    ?assertMatch({400, #{<<"code">> := <<"bad_amount">>}}, post("/v1/energy/autosettle", #{max_per_period => -1}, PlTok)),
    {202, #{<<"operation_id">> := AsOp, <<"message">> := AsMsg}} = post("/v1/energy/autosettle", #{max_per_period => 5000000}, PlTok),
    {200, #{<<"state">> := <<"final">>}} = Sign(AsOp, AsMsg, WPl, PlTok),
    {202, #{<<"operation_id">> := LnOp, <<"message">> := LnMsg}} = post("/v1/energy/autosettle/line", #{use => true}, PlTok),
    {200, #{<<"state">> := <<"final">>}} = Sign(LnOp, LnMsg, WPl, PlTok),
    {200, #{<<"max_per_period">> := <<"5000000">>, <<"uses_line">> := true}} = req(get, "/v1/energy/autosettle", undefined, PlTok),
    true = al_autosettle:run() >= 1,
    {ok, [{AsAmt}]} = al_db:query("SELECT amount::text FROM operations WHERE kind = 'autosettle' AND participant_id = $1::text::uuid "
                                  "ORDER BY created_at DESC LIMIT 1", [Pl]),
    true = binary_to_integer(AsAmt) > 0,
    ok = until(fun() -> case balance(Pl, admin()) of {200, #{<<"energy_debt">> := <<"0">>}} -> true; _ -> false end end),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%% The Agent Ring (al_agents; averato_payment_rings docs/AGENT_RING.md): a company tops up its agent within its ceiling,
%% the AT is held by the agent, and part of it is brought back to the company's AVER.
the_agent_ring(Config) ->
    #{p := P, wp := WP, mp := MP, c := C, wc := WC, mc := MC} = load(),
    Sign = fun(Op, Msg) -> post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, Msg)}, owner(MP)) end,
    Mine = fun() -> {200, M} = req(get, "/v1/agents/mine?participant_id=" ++ binary_to_list(P), undefined, owner(MP)), M end,
    {201, #{<<"participant_id">> := Ag}} = post("/v1/participants", #{type => agent, owner_id => P}, owner(MP)),
    #{<<"ceiling">> := <<"0">>, <<"topup_headroom">> := <<"0">>, <<"topup_reason">> := <<"ceiling">>, <<"agents">> := As} = Mine(),
    true = lists:any(fun(#{<<"participant_id">> := Id, <<"at">> := <<"0">>, <<"own_key">> := false}) -> Id =:= Ag; (_) -> false end, As),
    %% The company sets its ceiling, then tops its agent up within it.
    {202, #{<<"operation_id">> := C1, <<"message">> := M1}} = post("/v1/agents/ceiling", #{participant_id => P, ceiling => 500000}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(C1, M1),
    #{<<"ceiling">> := <<"500000">>, <<"ceiling_room">> := <<"500000">>} = Mine(),
    ?assertMatch({409, #{<<"code">> := <<"CEILING_EXCEEDED">>}},
                 post("/v1/agents/topup", #{participant_id => P, agent_id => Ag, amount => 600000}, owner(MP))),
    {202, #{<<"operation_id">> := T1, <<"message">> := TM, <<"tx">> := TTx,
            <<"auth">> := #{<<"fee">> := TFee, <<"gas_price">> := TGp, <<"network_id">> := TNet}}} =
        post("/v1/agents/topup", #{participant_id => P, agent_id => Ag, amount => 400000}, owner(MP)),
    %% an AT operation is bound to its transaction like any other (the messenger's vector for the Agent Ring)
    <<"Averato AVER\nTransaction: ", TNamed:64/binary, "\nNetwork: aver">> = TM,
    ?assertEqual(TNamed, list_to_binary(helper(Config, ["auth-hash ", TTx, " ", TFee, " ", TGp, " ", TNet]))),
    ct:pal("AT vector: network_id ~s fee ~s gas_price ~s~ntx ~s~nauth hash ~s", [TNet, TFee, TGp, TTx, TNamed]),
    {200, #{<<"state">> := <<"final">>}} = Sign(T1, TM),
    #{<<"outstanding">> := <<"400000">>, <<"agents">> := As2} = Mine(),
    [<<"400000">>] = [X || #{<<"participant_id">> := Id, <<"at">> := X} <- As2, Id =:= Ag],
    [<<"400000">>] = [X || #{<<"participant_id">> := Id, <<"AVERa">> := X} <- As2, Id =:= Ag],
    {200, #{<<"AVERa">> := <<"400000">>, <<"at">> := <<"400000">>}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    ?assertMatch({400, #{<<"code">> := <<"bad_ring">>}},
                 post("/v1/limits", #{participant_id => Ag, per_tx => 1, per_day => 1, per_period => 1, ring => <<"avera">>}, owner(MP))),   % only the exact name
    %% Part of it brought back: an agent whose key the Ledger holds, so the company signs.
    ?assertMatch({409, #{<<"code">> := <<"INSUFFICIENT_BALANCE">>}},
                 post("/v1/agents/bring-back", #{participant_id => P, agent_id => Ag, amount => 500000}, owner(MP))),
    {202, #{<<"operation_id">> := B1, <<"message">> := BM}} = post("/v1/agents/bring-back", #{participant_id => P, agent_id => Ag, amount => 150000}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(B1, BM),
    #{<<"outstanding">> := <<"250000">>} = Mine(),
    {200, #{<<"at">> := <<"250000">>}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    %% The company sets its agent's limits in AT; the agent pays a second agent in AT, through the Ledger.
    {202, #{<<"operation_id">> := L1, <<"message">> := LM}} =
        post("/v1/limits", #{participant_id => Ag, per_tx => 100000, per_day => 200000, per_period => 300000, ring => <<"AVERa">>}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(L1, LM),
    {201, #{<<"participant_id">> := Ag2}} = post("/v1/participants", #{type => agent, owner_id => P}, owner(MP)),
    ?assertMatch({409, #{<<"code">> := <<"AGENT_MIN_PAYMENT">>}},
                 post("/v1/agents/pay", #{participant_id => P, agent_id => Ag, to => Ag2, amount => 5000}, owner(MP))),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/agents/pay", #{participant_id => P, agent_id => Ag, to => Ag2, amount => 50000}, owner(MP)),
    #{<<"agents">> := As3} = Mine(),
    [<<"200000">>] = [X || #{<<"participant_id">> := Id, <<"at">> := X} <- As3, Id =:= Ag],
    [<<"50000">>] = [X || #{<<"participant_id">> := Id, <<"at">> := X} <- As3, Id =:= Ag2],
    [#{<<"per_tx">> := <<"100000">>, <<"per_period">> := <<"300000">>}] = [Lm || #{<<"participant_id">> := Id, <<"limits">> := Lm} <- As3, Id =:= Ag],
    %% the ring's own rules, shown before a payment is refused (M-11)
    #{<<"rules">> := #{<<"min_payment">> := <<"10000">>, <<"payments_per_day">> := 1000, <<"dormant_days">> := 90}} = Mine(),
    %% A provider paid in AVERa brings it back to its own AVER, signing itself (TR-042); an agent may not use this way.
    ?assertMatch({400, #{<<"code">> := <<"use_bring_back">>}}, post("/v1/rings/bring-out", #{participant_id => Ag, amount => 10000}, owner(MP))),
    ?assertMatch({403, _}, post("/v1/rings/holders", #{participant_id => C}, owner(MC))),
    {200, #{<<"holder">> := true}} = post("/v1/rings/holders", #{participant_id => C}, admin()),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/agents/pay", #{participant_id => P, agent_id => Ag, to => C, amount => 30000}, owner(MP)),
    {200, #{<<"AVERa">> := <<"30000">>}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    {200, #{<<"AVER">> := CAver0}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    {202, #{<<"operation_id">> := BO, <<"message">> := BOM}} = post("/v1/rings/bring-out", #{participant_id => C, amount => 30000}, owner(MC)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(BO) ++ "/signature", #{signature => eth_sign(Config, WC, BOM)}, owner(MC)),
    {200, #{<<"AVERa">> := <<"0">>, <<"AVER">> := CAver1}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    ?assertEqual(binary_to_integer(CAver0) + 30000, binary_to_integer(CAver1)),
    %% A metered compute session (M-6, SessionEscrow): the agent holds 0.06 AT for the provider, signs a running total
    %% of 0.025 (its key is held here, so the Ledger signs the voucher), the provider closes with it: 0.025 to it, the
    %% rest back to the agent; closed sessions are summed per provider and day.
    #{<<"agents">> := As4} = Mine(),
    [AgAt0] = [binary_to_integer(X) || #{<<"participant_id">> := Id, <<"at">> := X} <- As4, Id =:= Ag],
    {200, #{<<"state">> := <<"final">>, <<"session_ref">> := SRef}} =
        post("/v1/agents/sessions", #{participant_id => P, agent_id => Ag, provider_id => C, max => 60000, duration_ms => 600000,
                                      grace_ms => 600000, max_unvouchered => 10000}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/agents/sessions/pay", #{participant_id => P, agent_id => Ag, ref => SRef}, owner(MP)),
    {200, #{<<"open">> := [#{<<"ref">> := SRef, <<"state">> := <<"held">>, <<"max">> := <<"60000">>, <<"max_unvouchered">> := <<"10000">>,
                             <<"until">> := Until}]}} = req(get, "/v1/agents/sessions?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    true = is_integer(Until),
    {200, #{<<"voucher">> := V}} = post("/v1/agents/sessions/voucher", #{participant_id => P, agent_id => Ag, ref => SRef, total => 25000}, owner(MP)),
    ?assertMatch({400, _}, post("/v1/agents/sessions/voucher", #{participant_id => P, agent_id => Ag, ref => SRef, total => 70000}, owner(MP))),
    ?assertMatch({403, _}, post("/v1/sessions/close", #{participant_id => P, ref => SRef, total => 25000, voucher => V}, owner(MP))),
    {202, #{<<"operation_id">> := SC, <<"message">> := SCM}} =
        post("/v1/sessions/close", #{participant_id => C, ref => SRef, total => 25000, voucher => V}, owner(MC)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(SC) ++ "/signature", #{signature => eth_sign(Config, WC, SCM)}, owner(MC)),
    {200, #{<<"AVERa">> := <<"25000">>}} = req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    #{<<"agents">> := As5} = Mine(),
    [AgAt1] = [binary_to_integer(X) || #{<<"participant_id">> := Id, <<"at">> := X} <- As5, Id =:= Ag],
    ?assertEqual(AgAt0 - 25000, AgAt1),
    {200, #{<<"open">> := [], <<"closed_by_day">> := [#{<<"paid">> := <<"25000">>, <<"returned">> := <<"35000">>, <<"sessions">> := 1}]}} =
        req(get, "/v1/agents/sessions?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    %% a session opened but never paid in: the agent cancels it
    {200, #{<<"session_ref">> := SRef2}} = post("/v1/agents/sessions", #{participant_id => P, agent_id => Ag, provider_id => C, max => 10000}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/agents/sessions/cancel", #{participant_id => P, agent_id => Ag, ref => SRef2}, owner(MP)),
    {200, #{<<"open">> := []}} = req(get, "/v1/agents/sessions?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    %% The chain's contract addresses, for a phone telling AVER from AT in a prepared transaction.
    {200, #{<<"network_id">> := <<"ae_dev">>, <<"aver_token">> := <<"ct_", _/binary>>, <<"agent_token">> := <<"ct_", _/binary>>,
            <<"market_escrow_at">> := <<"ct_", _/binary>>}} = req(get, "/v1/chain/contracts", undefined, owner(MP)),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%%--------------------------------------------------------------------
%% The Producer desk (docs/AVERATO_PRODUCER_DESK.md §8)

producer_desk(_) ->
    #{p := P, c := C, mp := MP} = load(),
    Base = "/v1/producers/" ++ binary_to_list(P),
    %% Hours 240 and 242: 5 kWh produced each; the consumer used 3 and 4.
    {200, #{<<"series">> := Hours, <<"totals">> := T}} = req(get, Base ++ "/energy?from=0&to=300", undefined, owner(MP)),
    ?assertEqual(#{<<"produced">> => <<"10000000">>, <<"delivered">> => <<"7000000">>, <<"unused">> => <<"3000000">>}, T),
    ?assertMatch([#{<<"hour">> := 240, <<"delivered">> := <<"3000000">>, <<"unused">> := <<"2000000">>},
                  #{<<"hour">> := 242, <<"delivered">> := <<"4000000">>}], Hours),
    ?assertMatch({200, #{<<"series">> := [#{<<"day">> := 10, <<"produced">> := <<"10000000">>}]}},
                 req(get, Base ++ "/energy?from=1970-01-11&to=1970-01-11&step=day", undefined, owner(MP))),
    ?assertMatch({404, _}, req(get, Base ++ "/energy", undefined, owner(uuid()))),
    {200, #{<<"participants">> := Mine}} = req(get, "/v1/me/participants", undefined, owner(MP)),
    ?assertEqual([P], [Id || #{<<"participant_id">> := Id} <- Mine]),
    ?assertMatch({404, #{<<"code">> := <<"not_a_producer">>}}, req(get, "/v1/producers/" ++ binary_to_list(C) ++ "/energy", undefined, admin())),
    %% Meters: last hour 242; the last two days have no readings at all.
    {200, #{<<"meters">> := [#{<<"kind">> := <<"production">>, <<"last_hour">> := 242, <<"missing_hours">> := 47},
                             #{<<"kind">> := <<"consumption">>, <<"last_hour">> := 242}]}} = req(get, Base ++ "/meters", undefined, owner(MP)),
    %% The consumer (a company) still owes 4.5 kWh from an old cycle: blocked, stop the supply; all of it overdue; the
    %% last to register it was the platform admin (after the energy trader)
    {200, #{<<"consumers">> := [#{<<"participant_id">> := C, <<"debt">> := <<"4500000">>, <<"status">> := <<"blocked">>,
                                  <<"stop_supply">> := true, <<"due">> := <<"1970-01-12T00:00:00Z">>, <<"household">> := false,
                                  <<"overdue">> := <<"4500000">>, <<"this_cycle">> := <<"0">>,
                                  <<"registered_by">> := #{<<"who">> := <<"admin">>}}]}} =
        req(get, Base ++ "/consumers", undefined, owner(MP)),
    %% Exports for the accountant.
    {ok, {{_, 200, _}, Hs, Csv}} = httpc:request(get, {"http://127.0.0.1:8893" ++ Base ++ "/exports/energy?from=0&to=300&format=csv",
                                                       [{"authorization", "Bearer " ++ binary_to_list(owner(MP))}]}, [], [{body_format, binary}]),
    ?assertMatch("text/csv" ++ _, proplists:get_value("content-type", Hs)),
    [Header, Row1 | _] = binary:split(Csv, <<"\r\n">>, [global]),
    ?assertEqual(<<"hour_start,produced_ukwh,delivered_ukwh,unused_ukwh">>, Header),
    ?assertEqual(<<"1970-01-11T00:00:00Z,5000000,3000000,2000000">>, Row1),
    {200, #{<<"rows">> := Moves}} = req(get, Base ++ "/exports/movements?from=0", undefined, owner(MP)),
    ?assert(length(Moves) > 0),
    ?assertMatch({404, _}, req(get, Base ++ "/exports/nonsense", undefined, owner(MP))).

webhook_subscriptions(_) ->
    #{mp := MP} = load(),
    {201, #{<<"subscription_id">> := Id, <<"secret">> := <<_:48/binary>>}} =
        post("/v1/webhook-subscriptions", #{url => <<"http://127.0.0.1:1/hook">>, event_types => [<<"ledger.transfer.final">>]}, owner(MP)),
    ?assertMatch({400, #{<<"code">> := <<"url_required">>}}, post("/v1/webhook-subscriptions", #{}, owner(MP))),
    Path = "/v1/webhook-subscriptions/" ++ integer_to_list(Id),
    ?assertMatch({404, _}, post(Path ++ "/rotate-secret", #{}, owner(uuid()))),          % only its owner
    {200, #{<<"secret">> := _}} = post(Path ++ "/rotate-secret", #{}, owner(MP)),
    ?assertMatch({404, _}, req(delete, Path, undefined, owner(uuid()))),
    {200, #{<<"deleted">> := true}} = req(delete, Path, undefined, owner(MP)).

%% Recovery (spec §11.3): an unsigned operation expires; a transaction the
%% chain never knew fails; a chain that stops is announced.
unsigned_lost_and_halted(_) ->
    #{p := P, c := C, mp := MP} = load(),
    {202, #{<<"operation_id">> := Unsigned}} = post("/v1/transfers", #{from => P, to => C, amount => 1}, owner(MP)),
    {ok, 1} = al_db:query("UPDATE operations SET created_at = now() - interval '20 minutes' WHERE operation_id = $1::text::uuid", [Unsigned]),
    Lost = uuid(),
    {ok, 1} = al_db:query("INSERT INTO operations (operation_id, kind, participant_id, amount, state, tx_hash, caller, updated_at) "
                          "VALUES ($1::text::uuid, 'transfer', $2::text::uuid, 1, 'submitted', "
                          "'th_2Fh1xvKbUBXSgsoDJwBHUqyuAU6kRPG6NAvrGMfYQ6HxdBvtwT', 'test', now() - interval '20 minutes')", [Lost, P]),
    application:set_env(al, halt_after_s, 0),
    application:set_env(al, halt_check_ms, 0),
    ok = al_follower:run_now(),
    ok = al_follower:run_now(),
    application:set_env(al, halt_after_s, 120),
    application:unset_env(al, halt_check_ms),
    ?assertMatch({200, #{<<"state">> := <<"expired">>}}, req(get, "/v1/operations/" ++ binary_to_list(Unsigned), undefined, admin())),
    ?assertMatch({200, #{<<"state">> := <<"failed">>, <<"error">> := <<"NOT_ON_CHAIN">>}},
                 req(get, "/v1/operations/" ++ binary_to_list(Lost), undefined, admin())),
    {200, #{<<"events">> := Evs}} = req(get, "/v1/events?after=0&limit=1000", undefined, admin()),
    Types = [T || #{<<"event_type">> := T} <- Evs],
    ?assert(lists:member(<<"ledger.operation.expired">>, Types)),
    ?assert(lists:member(<<"ledger.chain.halted">>, Types)).

%% Everything that happened to a participant, in any state, with what can
%% be done (docs/AVERATO_TRANSACTIONS_INTERFACE.md §6).
activity_feed(_) ->
    #{p := P, mp := MP, player := Player, investor := Inv, pool := Pool} = load(),
    Act = fun(Id, Qs, Who) -> {200, #{<<"items">> := Items}} = req(get, "/v1/accounts/" ++ binary_to_list(Id) ++ "/activity" ++ Qs, undefined, Who), Items end,
    Mine = Act(P, "", owner(MP)),
    Titles = [T || #{<<"title">> := T} <- Mine],
    %% The energy its consumer used created AVER for it, from the journal.
    ?assert(lists:member(<<"Energy you delivered (AVER created)">>, Titles)),
    ?assert(lists:any(fun(#{<<"title">> := <<"Energy you delivered (AVER created)">>, <<"amount">> := <<"3000000">>, <<"state">> := <<"final">>}) -> true;
                         (_) -> false end, Mine)),
    %% Its payment, the one another wallet signed (refused at once since FirmAuth, then cancelled), the unsigned one
    %% (expired), the lost one.
    ?assert(lists:any(fun(#{<<"title">> := <<"You paid">>, <<"amount">> := <<"-2500000">>, <<"purpose">> := <<"Coffee beans, order 17">>,
                            <<"counterparty">> := #{<<"name">> := <<"Vending Ruse OOD">>}, <<"actions">> := [<<"verify">>, <<"receipt">>]}) -> true;
                         (_) -> false end, Mine)),
    ?assert(lists:any(fun(#{<<"state">> := <<"cancelled">>, <<"explanation">> := <<"Cancelled; nothing moved.">>}) -> true;
                         (_) -> false end, Mine)),
    ?assert(lists:any(fun(#{<<"state">> := <<"expired">>, <<"explanation">> := <<"Not signed in time; nothing moved.">>}) -> true; (_) -> false end, Mine)),
    ?assert(lists:any(fun(#{<<"state">> := <<"failed">>, <<"error">> := <<"NOT_ON_CHAIN">>}) -> true; (_) -> false end, Mine)),
    %% Filters.
    ?assertMatch([#{<<"purpose">> := <<"Coffee beans, order 17">>}], Act(P, "?q=Coffee", owner(MP))),
    ?assert(lists:all(fun(#{<<"kind">> := K}) -> K =:= <<"transfer">> end, Act(P, "?kind=transfer", owner(MP)))),
    %% A citizen's reward; the pool sees the person only pseudonymously.
    ?assertMatch([#{<<"title">> := <<"Reward: geogame.relay_finished">>, <<"amount">> := <<"200000">>,
                    <<"counterparty">> := #{<<"name">> := <<"pool.geogame">>}} | _], Act(Player, "?kind=credit", admin())),
    %% Full names, persons too (D25: transparency).
    [#{<<"counterparty">> := #{<<"name">> := <<"Maria Ivanova">>, <<"participant_id">> := Player}} | _] = Act(Pool, "?kind=credit", admin()),
    %% A name can be corrected by the company itself, audited.
    #{c := C, mc := MC} = load(),
    ?assertMatch({200, #{<<"display_name">> := <<"Vending Ruse OOD (renamed)">>}},
                 post("/v1/participants/" ++ binary_to_list(C) ++ "/name", #{display_name => <<"Vending Ruse OOD (renamed)">>}, owner(MC))),
    ?assertMatch({403, _}, post("/v1/participants/" ++ binary_to_list(C) ++ "/name", #{display_name => <<"X">>}, owner(MP))),
    %% An investor's AVERi, in AVERi.
    InvItems = Act(Inv, "?kind=averi_issue", admin()),
    ?assertMatch([#{<<"unit">> := <<"AVERi">>, <<"title">> := <<"AVERi issued">>} | _], InvItems),
    ?assertEqual(15000000, lists:sum([binary_to_integer(A) || #{<<"amount">> := A} <- InvItems])),
    %% Another company sees nothing.
    ?assertMatch({404, _}, req(get, "/v1/accounts/" ++ binary_to_list(P) ++ "/activity", undefined, owner(uuid()))).

%% What a meter operator sees: the meter
%% gateway its readings' results, monitoring the health events and status;
%% neither sees payments.
techupgrade_feeds_and_status(_) ->
    Feed = fun(Who) -> {200, #{<<"events">> := E}} = req(get, "/v1/events?after=0&limit=1000", undefined, Who),
                       lists:usort([T || #{<<"event_type">> := T} <- E]) end,
    Meters = Feed(service(<<"meters">>)),
    ?assert(lists:member(<<"ledger.energy.reading.final">>, Meters)),
    ?assert(lists:member(<<"ledger.operation.failed">>, Meters)),           % the reading with the wrong meter's signature
    ?assertNot(lists:member(<<"ledger.transfer.final">>, Meters)),
    Monitoring = Feed(service(<<"monitoring">>)),
    ?assert(lists:member(<<"ledger.chain.halted">>, Monitoring)),
    ?assertNot(lists:member(<<"ledger.transfer.final">>, Monitoring)),
    {200, #{<<"chain">> := #{<<"network">> := _, <<"invariant_ok">> := true}, <<"meters">> := Ms,
            <<"last_reconciliation">> := #{<<"ok">> := true}, <<"open_operations">> := _, <<"outbox">> := _}} =
        req(get, "/v1/monitoring/status", undefined, service(<<"monitoring">>)),
    ?assert(lists:any(fun(#{<<"name">> := <<"Solar Park Tutrakan EOOD">>, <<"last_hour">> := 242}) -> true; (_) -> false end, Ms)),
    ?assertMatch({403, _}, req(get, "/v1/monitoring/status", undefined, service(<<"geogame">>))).

%% A citizen signs in with the wallet its AVER account is bound to (D24) and
%% sees only its own account (docs/AVERATO_TRANSACTIONS_INTERFACE.md §3).
citizen_signs_in_with_the_wallet(Config) ->
    #{player := Player, wpl := WPl, p := P} = load(),
    Public = fun(Path, Body) -> req(post, Path, Body, undefined) end,
    ?assertMatch({404, #{<<"code">> := <<"not_a_citizen">>}}, Public("/v1/citizen/challenge", #{eth_address => addr(wallet(Config))})),
    {200, #{<<"nonce">> := N1, <<"message">> := M1}} = Public("/v1/citizen/challenge", #{eth_address => addr(WPl)}),
    ?assertMatch({match, _}, re:run(M1, "wants you to sign in with your Ethereum account:")),
    %% Another wallet's signature opens nothing, and burns the text.
    ?assertMatch({401, #{<<"code">> := <<"not_your_wallet">>}},
                 Public("/v1/citizen/session", #{nonce => N1, signature => eth_sign(Config, wallet(Config), M1)})),
    ?assertMatch({401, #{<<"code">> := <<"challenge_invalid">>}},
                 Public("/v1/citizen/session", #{nonce => N1, signature => eth_sign(Config, WPl, M1)})),
    {200, #{<<"nonce">> := N2, <<"message">> := M2}} = Public("/v1/citizen/challenge", #{eth_address => addr(WPl)}),
    {200, #{<<"token">> := T, <<"participant">> := #{<<"participant_id">> := Player, <<"display_name">> := <<"Maria Ivanova">>}}} =
        Public("/v1/citizen/session", #{nonce => N2, signature => eth_sign(Config, WPl, M2)}),
    {200, #{<<"participants">> := [#{<<"participant_id">> := Player}]}} = req(get, "/v1/me/participants", undefined, T),
    {200, #{<<"items">> := Items}} = req(get, "/v1/accounts/" ++ binary_to_list(Player) ++ "/activity", undefined, T),
    ?assert(lists:any(fun(#{<<"title">> := <<"Reward: geogame.relay_finished">>}) -> true; (_) -> false end, Items)),
    ?assertMatch({200, #{<<"available">> := <<"400000">>}}, balance(Player, T)),
    %% A citizen session sees only its own participant: a participant_id in the query is ignored (C3), so asking for
    %% the company's bill or balances still answers about the citizen.
    ?assertMatch({404, #{<<"code">> := <<"not_a_consumer">>}},
                 req(get, "/v1/energy/bill?participant_id=" ++ binary_to_list(P), undefined, T)),
    ?assertMatch({200, #{<<"ct">> := <<"400000">>}},
                 req(get, "/v1/rings/balances?participant_id=" ++ binary_to_list(P), undefined, T)),
    ?assertMatch({404, _}, req(get, "/v1/accounts/" ++ binary_to_list(P) ++ "/activity", undefined, T)),
    ?assertMatch({403, _}, req(get, "/v1/events", undefined, T)).

%% Buying AVER from a licensed producer and selling it back (spec §7a,
%% D14-D18): one price (kWh price less 5 %); the purchase paid through
%% Averato Payments and delivered from the producer's sales account; the sale
%% back held in AverEscrow until the seller confirms the euros.
buy_from_a_producer_and_sell_back(Config) ->
    #{p := P, wp := WP, mp := MP, f := F, wf := WF, mf := MF} = load(),
    Sign = fun(#{<<"operation_id">> := Op, <<"message">> := M}, Wallet, Merchant) ->
               {200, R} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, Wallet, M)}, owner(Merchant)),
               R end,
    Bal = fun(Id) -> {200, #{<<"available">> := A}} = balance(Id, admin()), binary_to_integer(A) end,
    %% The price of a kWh is €0.20 (set above), so 1 AVER = €0.19.
    {200, #{<<"price">> := #{<<"eur_per_aver">> := <<"0.190000">>, <<"discount_pct">> := 5}}} = req(get, "/v1/exchange/price", undefined, owner(MF)),
    %% The producer opens its sales account, signs its limits and funds it.
    {201, #{<<"sales_account">> := #{<<"participant_id">> := Sales}}} = post("/v1/exchange/sales-account", #{producer_id => P}, owner(MP)),
    {202, L} = post("/v1/limits", #{participant_id => Sales, per_tx => 1000000, per_day => 2000000, per_period => 10000000}, owner(MP)),
    #{<<"state">> := <<"final">>} = Sign(L, WP, MP),
    pay(Config, P, Sales, 1000000, WP, MP),
    {200, #{<<"producers">> := [#{<<"producer_id">> := P, <<"available">> := <<"1000000">>}]}} = req(get, "/v1/exchange/producers", undefined, owner(MF)),
    %% Buying 1 AVER: Averato Payments asks the food producer for €0.19, to the producer.
    payments_route(MP),
    F0 = Bal(F),
    ?assertMatch({409, #{<<"code">> := <<"producer_sold_out">>}},
                 post("/v1/exchange/buy", #{participant_id => F, producer_id => P, amount => 5000000}, owner(MF))),
    {201, #{<<"order_id">> := Buy, <<"eur_amount">> := <<"0.19">>, <<"state">> := <<"awaiting_payment">>, <<"pay_to">> := #{<<"bank">> := _}}} =
        post("/v1/exchange/buy", #{participant_id => F, producer_id => P, amount => 1000000}, owner(MF)),
    {200, #{<<"orders">> := [#{<<"order_id">> := Buy} | _]}} = req(get, "/v1/exchange/orders?participant_id=" ++ binary_to_list(F), undefined, owner(MF)),
    [{{request, ReqId}, R}] = [X || {{request, _}, #{<<"source_ref">> := SR}} = X <- ets:tab2list(payments), SR =:= Buy],
    ?assertMatch(#{<<"kind">> := <<"aver_purchase">>, <<"payee_id">> := MP, <<"amount">> := <<"0.19">>}, R),
    %% Averato Payments is connected here: the producer cannot say the euros arrived itself.
    ?assertMatch({409, #{<<"code">> := <<"payments_confirm">>}}, post("/v1/exchange/orders/" ++ binary_to_list(Buy) ++ "/received", #{}, owner(MP))),
    payments_paid(ReqId, <<"0.19">>),
    _ = al_payments_follower:run_now(),
    {200, #{<<"state">> := <<"delivered">>}} = req(get, "/v1/exchange/orders/" ++ binary_to_list(Buy), undefined, owner(MF)),
    ok = until_balance(F, F0 + 1000000),
    %% Without Averato Payments (the test city), the producer says the euros arrived; the AVER follows.
    {ok, PayUrl} = application:get_env(al, payments_url),
    application:set_env(al, payments_url, ""),
    pay(Config, P, Sales, 500000, WP, MP),                         % the producer tops its sales account up
    {201, #{<<"order_id">> := Buy2}} = post("/v1/exchange/buy", #{participant_id => F, producer_id => P, amount => 500000}, owner(MF)),
    ?assertMatch({403, _}, post("/v1/exchange/orders/" ++ binary_to_list(Buy2) ++ "/received", #{}, owner(MF))),   % only the producer
    {200, #{<<"state">> := <<"delivered">>}} = post("/v1/exchange/orders/" ++ binary_to_list(Buy2) ++ "/received", #{}, owner(MP)),
    ?assertMatch({409, #{<<"code">> := <<"not_awaiting_payment">>}}, post("/v1/exchange/orders/" ++ binary_to_list(Buy2) ++ "/received", #{}, owner(MP))),
    application:set_env(al, payments_url, PayUrl),
    ok = until_balance(F, F0 + 1500000),
    pay(Config, F, P, 500000, WF, MF),                             % back to the producer: later cases start as before
    ok = until_balance(F, F0 + 1000000),
    %% Selling 0.5 AVER back: held in escrow; the producer pays and says so; the seller confirms.
    P0 = Bal(P),
    ?assertMatch({400, #{<<"code">> := <<"payout_required">>}},
                 post("/v1/exchange/sell", #{participant_id => F, producer_id => P, amount => 500000}, owner(MF))),
    {202, S1} = post("/v1/exchange/sell", #{participant_id => F, producer_id => P, amount => 500000,
                                            payout => #{iban => <<"BG80BNBG96611020345678">>, holder => <<"Dobrich Foods EOOD">>}}, owner(MF)),
    #{<<"state">> := <<"final">>} = Sign(S1, WF, MF),
    {200, #{<<"orders">> := [#{<<"order_id">> := Sale, <<"state">> := <<"held">>, <<"eur_amount">> := <<"0.10">>,
                               <<"payout">> := #{<<"iban">> := _}} | _]}} =
        req(get, "/v1/exchange/orders?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    ?assertMatch({403, _}, post("/v1/exchange/orders/" ++ binary_to_list(Sale) ++ "/confirm", #{}, owner(MP))),   % only the seller confirms
    {200, #{<<"producer_paid_at">> := <<_/binary>>}} = post("/v1/exchange/orders/" ++ binary_to_list(Sale) ++ "/paid", #{}, owner(MP)),
    {202, C1} = post("/v1/exchange/orders/" ++ binary_to_list(Sale) ++ "/confirm", #{}, owner(MF)),
    #{<<"state">> := <<"final">>} = Sign(C1, WF, MF),
    {200, #{<<"state">> := <<"released">>}} = req(get, "/v1/exchange/orders/" ++ binary_to_list(Sale), undefined, owner(MF)),
    ok = until_balance(P, P0 + 500000),
    %% Another sale, declined by the producer: back to the seller.
    F1 = Bal(F),
    {202, S2} = post("/v1/exchange/sell", #{participant_id => F, producer_id => P, amount => 200000,
                                            payout => #{iban => <<"BG80BNBG96611020345678">>, holder => <<"Dobrich Foods EOOD">>}}, owner(MF)),
    #{<<"state">> := <<"final">>} = Sign(S2, WF, MF),
    {200, #{<<"orders">> := [#{<<"order_id">> := Sale2, <<"state">> := <<"held">>} | _]}} =
        req(get, "/v1/exchange/orders?participant_id=" ++ binary_to_list(F), undefined, owner(MF)),
    {202, D1} = post("/v1/exchange/orders/" ++ binary_to_list(Sale2) ++ "/decline", #{}, owner(MP)),
    #{<<"state">> := <<"final">>} = Sign(D1, WP, MP),
    {200, #{<<"state">> := <<"refunded">>}} = req(get, "/v1/exchange/orders/" ++ binary_to_list(Sale2), undefined, owner(MF)),
    ok = until_balance(F, F1),
    %% The seller's activity tells the story; the books still agree with the chain.
    {200, #{<<"items">> := Items}} = req(get, "/v1/accounts/" ++ binary_to_list(F) ++ "/activity", undefined, owner(MF)),
    Titles = [T || #{<<"title">> := T} <- Items],
    ?assert(lists:member(<<"You bought AVER">>, Titles)),
    ?assert(lists:member(<<"You sold AVER back (held in escrow)">>, Titles)),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%% GeoGame opens a player's AVER account only with the player's own wallet
%% signature of a text naming them; then pays the player from its pool.
a_service_opens_a_persons_account_with_their_signature(Config) ->
    W = wallet(Config), Other = wallet(Config),
    GG = service(<<"geogame">>),
    Ask = #{eth_address => addr(W), display_name => <<"Petya Ivanova Georgieva">>, external_id => <<"core:7781">>,
            origin => <<"https://geogame.averato.com">>},
    ?assertMatch({403, _}, post("/v1/wallet-links/challenge", Ask, owner(uuid()))),          % services only
    ?assertMatch({400, #{<<"code">> := <<"name_required">>}}, post("/v1/wallet-links/challenge", Ask#{display_name => <<" ">>}, GG)),
    ?assertMatch({400, #{<<"code">> := <<"bad_origin">>}}, post("/v1/wallet-links/challenge", Ask#{origin => <<"http://evil.example">>}, GG)),
    {200, #{<<"nonce">> := N1, <<"message">> := M1}} = post("/v1/wallet-links/challenge", Ask, GG),
    ?assertMatch({match, _}, re:run(M1, "^geogame.averato.com wants you to sign in")),
    ?assertMatch({match, _}, re:run(M1, "in the name of Petya Ivanova Georgieva")),
    %% Another wallet's signature opens nothing, and burns the text.
    ?assertMatch({401, #{<<"code">> := <<"not_your_wallet">>}},
                 post("/v1/wallet-links", #{nonce => N1, signature => eth_sign(Config, Other, M1)}, GG)),
    ?assertMatch({401, #{<<"code">> := <<"challenge_invalid">>}},
                 post("/v1/wallet-links", #{nonce => N1, signature => eth_sign(Config, W, M1)}, GG)),
    %% A link text is not a sign-in text, and only the asking service may use it.
    {200, #{<<"nonce">> := N2, <<"message">> := M2}} = post("/v1/wallet-links/challenge", Ask, GG),
    ?assertMatch({401, _}, req(post, "/v1/citizen/session", #{nonce => N2, signature => eth_sign(Config, W, M2)}, undefined)),
    {200, #{<<"nonce">> := N3, <<"message">> := M3}} = post("/v1/wallet-links/challenge", Ask, GG),
    ?assertMatch({401, _}, post("/v1/wallet-links", #{nonce => N3, signature => eth_sign(Config, W, M3)}, service(<<"conference">>))),
    {200, #{<<"nonce">> := N4, <<"message">> := M4}} = post("/v1/wallet-links/challenge", Ask, GG),
    {201, #{<<"participant_id">> := Player, <<"type">> := <<"person">>, <<"display_name">> := <<"Petya Ivanova Georgieva">>}} =
        post("/v1/wallet-links", #{nonce => N4, signature => eth_sign(Config, W, M4)}, GG),
    %% Again (another device): the same account.
    {200, #{<<"nonce">> := N5, <<"message">> := M5}} = post("/v1/wallet-links/challenge", Ask, GG),
    {200, #{<<"participant_id">> := Player}} = post("/v1/wallet-links", #{nonce => N5, signature => eth_sign(Config, W, M5)}, GG),
    %% The player now signs in at city.averato.com with the same wallet.
    {200, #{<<"nonce">> := N6, <<"message">> := M6}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(W)}, undefined),
    {200, #{<<"participant">> := #{<<"participant_id">> := Player}}} =
        req(post, "/v1/citizen/session", #{nonce => N6, signature => eth_sign(Config, W, M6)}, undefined).

%% A payment request (a shop, a vending machine): asked by the payee, paid by
%% a transfer naming it, with exactly its amount, once; paid only when final.
payment_requests_paid_once(Config) ->
    #{p := P, wp := WP, mp := MP, f := F, mf := MF} = load(),
    Ask = #{payee_id => F, amount => 750000, purpose => <<"Banitsa and coffee">>, ref => <<"m6-000123">>,
            items => [#{name => <<"Banitsa">>, quantity => 1}], expires_in => 120},
    ?assertMatch({403, _}, post("/v1/payment-requests", Ask, owner(MP))),             % only the payee asks for itself
    {201, #{<<"request_id">> := R, <<"short_code">> := Code, <<"state">> := <<"open">>,
            <<"payee">> := #{<<"name">> := <<"Dobrich Foods EOOD">>}}} = post("/v1/payment-requests", Ask, owner(MF)),
    %% Anyone signed in reads it, by id or by its code.
    {200, #{<<"request_id">> := R, <<"amount">> := <<"750000">>}} = req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, owner(MP)),
    {200, #{<<"request_id">> := R}} = req(get, "/v1/payment-request-codes/" ++ string:lowercase(binary_to_list(Code)), undefined, owner(MP)),
    Pay = fun(Amount, To) -> post("/v1/transfers", #{from => P, to => To, amount => Amount, request_id => R}, owner(MP)) end,
    ?assertMatch({409, #{<<"code">> := <<"request_amount_differs">>}}, Pay(700000, F)),
    ?assertMatch({409, #{<<"code">> := <<"request_payee_differs">>}}, Pay(750000, P)),
    %% Paying: held for this payment, a second one refused; paid when final; the payee is told.
    {202, #{<<"message">> := M, <<"operation_id">> := Op}} = Pay(750000, F),
    {200, #{<<"state">> := <<"paying">>}} = req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, owner(MF)),
    ?assertMatch({409, #{<<"code">> := <<"request_not_open">>}}, Pay(750000, F)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, M)}, owner(MP)),
    {200, #{<<"state">> := <<"paid">>, <<"operation_id">> := Op, <<"tx_hash">> := <<"th_", _/binary>>}} =
        req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, owner(MF)),
    ?assertMatch({409, #{<<"code">> := <<"request_not_open">>}}, Pay(750000, F)),
    {ok, [{N}]} = al_db:query("SELECT count(*) FROM outbox WHERE event_type = 'ledger.payment_request.paid' AND data::text LIKE $1",
                              [<<"%", R/binary, "%">>]),
    ?assertEqual(1, N),
    %% An unsigned payment cancelled: the request is open again; withdrawn, it cannot be paid.
    {201, #{<<"request_id">> := R2}} = post("/v1/payment-requests", Ask, owner(MF)),
    {202, #{<<"operation_id">> := Op2}} = post("/v1/transfers", #{from => P, to => F, amount => 750000, request_id => R2}, owner(MP)),
    {200, _} = post("/v1/operations/" ++ binary_to_list(Op2) ++ "/cancel", #{}, owner(MP)),
    {200, #{<<"state">> := <<"open">>}} = req(get, "/v1/payment-requests/" ++ binary_to_list(R2), undefined, owner(MF)),
    ?assertMatch({403, _}, post("/v1/payment-requests/" ++ binary_to_list(R2) ++ "/cancel", #{}, owner(MP))),
    {200, #{<<"state">> := <<"cancelled">>}} = post("/v1/payment-requests/" ++ binary_to_list(R2) ++ "/cancel", #{}, owner(MF)),
    ?assertMatch({409, #{<<"code">> := <<"request_not_open">>}},
                 post("/v1/transfers", #{from => P, to => F, amount => 750000, request_id => R2}, owner(MP))).

%% Merchant checkout (P-9): a company's key asks for payments to its own payee only, with return addresses; the hosted
%% page reads the request publicly and gets the success address only once paid; the key reaches nothing else.
merchant_checkout(Config) ->
    #{p := P, wp := WP, mp := MP, f := F, wf := WF, mf := MF} = load(),
    ?assertMatch({403, _}, post("/v1/merchant-keys", #{payee_id => F, label => <<"Web shop">>}, owner(MP))),
    ?assertMatch({400, #{<<"code">> := <<"bad_label">>}}, post("/v1/merchant-keys", #{payee_id => F}, owner(MF))),
    {201, #{<<"key">> := <<"avk_", _/binary>> = Key, <<"key_id">> := KeyId}} =
        post("/v1/merchant-keys", #{payee_id => F, label => <<"Web shop">>}, owner(MF)),
    Ask = #{amount => 120000, purpose => <<"Order 1001">>, ref => <<"1001">>, expires_in => 900,
            success_url => <<"https://shop.example/thanks?order=1001">>, cancel_url => <<"https://shop.example/cart">>},
    ?assertMatch({400, #{<<"code">> := <<"bad_url">>}}, post("/v1/payment-requests", Ask#{success_url => <<"http://shop.example/">>}, Key)),
    ?assertMatch({403, _}, post("/v1/payment-requests", Ask#{payee_id => P}, Key)),
    {201, #{<<"request_id">> := R, <<"payee">> := #{<<"participant_id">> := F}}} = post("/v1/payment-requests", Ask, Key),
    %% Nothing else for a key: not the company's balance, not the activity.
    ?assertMatch({401, #{<<"code">> := <<"not_for_a_merchant_key">>}}, req(get, "/v1/accounts/" ++ binary_to_list(F) ++ "/balance", undefined, Key)),
    ?assertMatch({401, _}, req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, <<"avk_0000">>)),
    {201, #{<<"secret">> := _}} = post("/v1/webhook-subscriptions", #{url => <<"https://shop.example/averato-webhook">>, event_types => [<<"ledger.x">>]}, Key),
    {ok, [{Types}]} = al_db:query("SELECT array_to_string(event_types, ',') FROM webhook_subscriptions WHERE url = 'https://shop.example/averato-webhook'", []),
    ?assertEqual(<<"ledger.payment_request.paid">>, Types),
    %% The hosted page: public; the success address only once paid.
    Page = fun() -> {200, V} = req(get, "/v1/checkout/" ++ binary_to_list(R), undefined, undefined), V end,
    #{<<"state">> := <<"open">>, <<"success_url">> := null, <<"cancel_url">> := <<"https://shop.example/cart">>,
      <<"payee">> := #{<<"name">> := <<"Dobrich Foods EOOD">>}, <<"amount">> := <<"120000">>} = Page(),
    ?assertEqual(false, maps:is_key(<<"operation_id">>, Page())),
    {202, #{<<"message">> := M, <<"operation_id">> := Op}} = post("/v1/transfers", #{from => P, to => F, amount => 120000, request_id => R}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, M)}, owner(MP)),
    #{<<"state">> := <<"paid">>, <<"success_url">> := <<"https://shop.example/thanks?order=1001">>} = Page(),
    {200, #{<<"state">> := <<"paid">>}} = req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, Key),
    {ok, [{N}]} = al_db:query("SELECT count(*) FROM outbox WHERE event_type = 'ledger.payment_request.paid' AND data->>'request_id' = $1 "
                              "AND data->>'payee_id' = $2", [R, F]),
    ?assertEqual(1, N),
    %% A key never moves money: the refund is the company's own people's (and its wallet's signature).
    Refund = "/v1/payment-requests/" ++ binary_to_list(R) ++ "/refund",
    ?assertMatch({403, _}, post(Refund, #{key => <<"full">>}, Key)),
    Before = balance_of(P),
    {202, #{<<"operation">> := #{<<"message">> := RM, <<"operation_id">> := ROp}}} = post(Refund, #{key => <<"full">>, reason => <<"test">>}, owner(MF)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(ROp) ++ "/signature", #{signature => eth_sign(Config, WF, RM)}, owner(MF)),
    ok = until_balance(P, Before + 120000),
    %% The payee's side sees what was refunded; the payer's view of the same request does not show the refunds.
    {200, #{<<"refunded">> := <<"120000">>, <<"refunds">> := [#{<<"key">> := <<"full">>, <<"state">> := <<"final">>, <<"reason">> := <<"test">>}]}} =
        req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, Key),
    {200, PView} = req(get, "/v1/payment-requests/" ++ binary_to_list(R), undefined, owner(MP)),
    ?assertEqual(false, maps:is_key(<<"refunds">>, PView)),
    %% A company lists its paid requests, newest first, with what was refunded; a key lists its own payee's; others nothing.
    {200, #{<<"requests">> := [#{<<"request_id">> := R, <<"refunded">> := <<"120000">>, <<"ref">> := <<"1001">>} | _]}} =
        req(get, "/v1/payment-requests?participant_id=" ++ binary_to_list(F), undefined, owner(MF)),
    {200, #{<<"requests">> := [#{<<"request_id">> := R} | _]}} = req(get, "/v1/payment-requests?state=paid", undefined, Key),
    ?assertMatch({404, _}, req(get, "/v1/payment-requests?participant_id=" ++ binary_to_list(F), undefined, owner(MP))),
    ?assertMatch({400, #{<<"code">> := <<"bad_state">>}}, req(get, "/v1/payment-requests?state=x", undefined, Key)),
    %% A refund that was never signed (cancelled) does not count: the rest can be refunded again, with a new key.
    {201, #{<<"request_id">> := R3}} = post("/v1/payment-requests", Ask#{ref => <<"1002">>}, Key),
    {202, #{<<"message">> := M3, <<"operation_id">> := Op3}} = post("/v1/transfers", #{from => P, to => F, amount => 120000, request_id => R3}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op3) ++ "/signature", #{signature => eth_sign(Config, WP, M3)}, owner(MP)),
    Refund3 = "/v1/payment-requests/" ++ binary_to_list(R3) ++ "/refund",
    {202, #{<<"operation">> := #{<<"operation_id">> := DeadOp}}} = post(Refund3, #{key => <<"k1">>, amount => <<"50000">>}, owner(MF)),
    ?assertMatch({409, #{<<"code">> := <<"more_than_paid">>}}, post(Refund3, #{key => <<"k2">>, amount => <<"80000">>}, owner(MF))),
    {200, _} = post("/v1/operations/" ++ binary_to_list(DeadOp) ++ "/cancel", #{}, owner(MF)),
    {200, #{<<"refunded">> := <<"0">>, <<"refunds">> := [#{<<"key">> := <<"k1">>, <<"state">> := <<"cancelled">>}]}} =
        req(get, "/v1/payment-requests/" ++ binary_to_list(R3), undefined, owner(MF)),
    Before3 = balance_of(P),
    {202, #{<<"amount">> := <<"120000">>, <<"operation">> := #{<<"message">> := M4, <<"operation_id">> := Op4}}} = post(Refund3, #{key => <<"k2">>}, owner(MF)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op4) ++ "/signature", #{signature => eth_sign(Config, WF, M4)}, owner(MF)),
    ok = until_balance(P, Before3 + 120000),
    %% Revoked: refused at once.
    {200, #{<<"keys">> := [#{<<"key_id">> := KeyId, <<"last_used_at">> := Used} | _]}} =
        req(get, "/v1/merchant-keys?payee_id=" ++ binary_to_list(F), undefined, owner(MF)),
    true = Used =/= null,
    {200, #{<<"revoked">> := true}} = post("/v1/merchant-keys/" ++ binary_to_list(KeyId) ++ "/revoke", #{payee_id => F}, owner(MF)),
    ?assertMatch({401, #{<<"code">> := <<"invalid_key">>}}, post("/v1/payment-requests", Ask, Key)).

balance_of(Id) -> {200, #{<<"available">> := X}} = balance(Id, admin()), binary_to_integer(X).

%% Company members (P-10, first step): a person acts for a company from the messenger only as one of its members;
%% an operator's daily work (a till's payment request, its statements), an owner's setup (merchant keys, webhooks,
%% members); a company keeps an owner.
company_members(Config) ->
    #{f := F, player := Pl, wpl := WPl} = load(),
    {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(WPl)}, undefined),
    {200, #{<<"token">> := T}} = req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, WPl, M)}, undefined),
    Till = #{payee_id => F, amount => 50000, purpose => <<"Till 1">>},
    Members = "/v1/participants/" ++ binary_to_list(F) ++ "/members",
    ?assertMatch({403, _}, post("/v1/payment-requests", Till, T)),
    ?assertMatch({404, _}, req(get, "/v1/accounts/" ++ binary_to_list(F) ++ "/statements", undefined, T)),
    ?assertMatch({403, _}, post(Members, #{person_id => Pl, role => <<"owner">>}, T)),           % not by itself
    {201, #{<<"role">> := <<"operator">>}} = post(Members, #{person_id => Pl, role => <<"operator">>}, admin()),
    {200, #{<<"companies">> := [#{<<"participant_id">> := F, <<"role">> := <<"operator">>}]}} = req(get, "/v1/me/participants", undefined, T),
    {201, #{<<"payee">> := #{<<"participant_id">> := F}}} = post("/v1/payment-requests", Till, T),
    {200, #{<<"months">> := [_ | _]}} = req(get, "/v1/accounts/" ++ binary_to_list(F) ++ "/statements", undefined, T),
    ?assertMatch({403, _}, post("/v1/merchant-keys", #{payee_id => F, label => <<"Till 1">>}, T)),   % an owner's
    ?assertMatch({403, _}, post("/v1/webhook-subscriptions", #{url => <<"https://f.example/h">>, payee_id => F}, T)),
    {201, #{<<"role">> := <<"owner">>}} = post(Members, #{person_id => Pl, role => <<"owner">>}, admin()),
    {201, #{<<"key">> := <<"avk_", _/binary>>}} = post("/v1/merchant-keys", #{payee_id => F, label => <<"Till 1">>}, T),
    {201, #{<<"subscription_id">> := Sub}} = post("/v1/webhook-subscriptions", #{url => <<"https://f.example/h">>, payee_id => F}, T),
    {200, #{<<"subscriptions">> := Subs}} = req(get, "/v1/webhook-subscriptions?payee_id=" ++ binary_to_list(F), undefined, T),
    true = lists:any(fun(#{<<"subscription_id">> := X}) -> X =:= Sub end, Subs),
    {200, _} = req(delete, "/v1/webhook-subscriptions/" ++ integer_to_list(Sub) ++ "?payee_id=" ++ binary_to_list(F), undefined, T),
    {200, #{<<"members">> := [#{<<"person_id">> := Pl, <<"role">> := <<"owner">>}]}} = req(get, Members, undefined, T),
    ?assertMatch({409, #{<<"code">> := <<"last_owner">>}}, post(Members, #{person_id => Pl, role => <<"viewer">>}, T)),
    ?assertMatch({409, #{<<"code">> := <<"last_owner">>}}, post(Members ++ "/" ++ binary_to_list(Pl) ++ "/remove", #{}, T)),
    %% Cleanup for later tests: the admin removes the member altogether.
    {ok, _} = al_db:query("UPDATE company_members SET removed_at = now(), removed_by = 'test' WHERE company_id = $1::text::uuid", [F]),
    ?assertMatch({403, _}, post("/v1/payment-requests", Till, T)).

%% The public status page (P-13): every component sampled, public without a token, no account or amount; incidents by
%% an admin only.
public_status(_Config) ->
    #{mp := MP} = load(),
    _ = al_status:sample(),
    {200, #{<<"overall">> := O, <<"components">> := Cs, <<"incidents">> := []}} = req(get, "/v1/status", undefined, undefined),
    true = lists:member(O, [<<"operational">>, <<"degraded">>]),
    Ids = [Id || #{<<"id">> := Id} <- Cs],
    [<<"payments">>, <<"chain">>, <<"balances">>, <<"notifications">>] = Ids -- [<<"meters">>],
    #{<<"state">> := <<"operational">>, <<"days">> := [#{<<"samples">> := _} | _]} = hd(Cs),
    {ok, {{_, 200, _}, H, Html}} = httpc:request(get, {"http://127.0.0.1:8893/status", []}, [], [{body_format, binary}]),
    "text/html; charset=utf-8" = proplists:get_value("content-type", H),
    {_, _} = binary:match(Html, <<"Averato Status">>),
    {200, #{<<"overall">> := _}} = req(get, "/status.json", undefined, undefined),
    [{ok, {{_, 200, _}, _, <<_, _/binary>>}} = httpc:request(get, {"http://127.0.0.1:8893/" ++ F, []}, [], [{body_format, binary}]) || F <- ["status.js", "status.css"]],
    nomatch = binary:match(Html, [<<"<style">>, <<"<script>">>]),
    Inc = #{title => <<"Slow confirmations">>, impact => <<"minor">>, components => [<<"chain">>, <<"nope">>], message => <<"We are looking into it.">>},
    ?assertMatch({403, _}, post("/v1/admin/incidents", Inc, owner(MP))),
    {201, #{<<"incident_id">> := I}} = post("/v1/admin/incidents", Inc, admin()),
    {200, #{<<"state">> := <<"resolved">>}} = post("/v1/admin/incidents/" ++ integer_to_list(I) ++ "/updates",
                                                   #{state => <<"resolved">>, message => <<"Back to normal.">>}, admin()),
    %% A correction only makes the record say what the chain says: balanced, and every touched account equal to it.
    #{c := C, player := Pl} = load(),
    [CA, PlA] = [A || Id <- [C, Pl], {ok, #{account := A}} <- [al_participant:find(Id)]],
    Fix = fun(Lines) -> post("/v1/admin/corrections", #{reason => <<"test: a correction refused">>, lines => Lines}, admin()) end,
    ?assertMatch({403, _}, post("/v1/admin/corrections", #{reason => <<"test: not an admin">>, lines => [#{account => CA, delta => 1}, #{account => PlA, delta => -1}]}, owner(MP))),
    ?assertMatch({400, #{<<"code">> := <<"not_balanced">>}}, Fix([#{account => CA, delta => 1}])),
    ?assertMatch({409, #{<<"code">> := <<"not_matching_chain">>}}, Fix([#{account => CA, delta => 1}, #{account => PlA, delta => -1}])),
    {200, #{<<"incidents">> := [#{<<"incident_id">> := I, <<"components">> := [<<"chain">>], <<"state">> := <<"resolved">>,
                                  <<"updates">> := [#{<<"message">> := <<"Back to normal.">>}, _]}]}} = req(get, "/v1/status", undefined, undefined).

%% Fraud monitoring, first step (P-7): a payment flagged after it is final, never held; a reviewer clears it. A payer
%% reports a payment; the receiver returns it with its own signature, and the report is returned.
risk_flags_and_reports(Config) ->
    #{p := P, wp := WP, mp := MP, f := F, wf := WF, mf := MF} = load(),
    application:set_env(al, risk, #{large => 30000}),
    Pay = fun(Amt) ->
        {202, #{<<"message">> := M, <<"operation_id">> := Op}} = post("/v1/transfers", #{from => P, to => F, amount => Amt}, owner(MP)),
        {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, M)}, owner(MP)),
        Op end,
    Op = Pay(30000),
    Flags = fun() -> {200, #{<<"flags">> := Fs}} = req(get, "/v1/admin/risk-flags?state=open", undefined, admin()), Fs end,
    ok = until(fun() -> lists:any(fun(#{<<"operation_id">> := X, <<"rule">> := R}) -> X =:= Op andalso R =:= <<"large">> end, Flags()) end),
    [#{<<"flag_id">> := FlagId, <<"participant">> := #{<<"participant_id">> := P}}] = [Fl || #{<<"operation_id">> := X, <<"rule">> := <<"large">>} = Fl <- Flags(), X =:= Op],
    ?assertMatch({403, _}, req(get, "/v1/admin/risk-flags", undefined, owner(MP))),
    ?assertMatch({400, _}, post("/v1/admin/risk-flags/" ++ integer_to_list(FlagId), #{state => <<"cleared">>}, admin())),
    {200, #{<<"state">> := <<"cleared">>}} = post("/v1/admin/risk-flags/" ++ integer_to_list(FlagId), #{state => <<"cleared">>, note => <<"a test payment">>}, admin()),
    application:unset_env(al, risk),
    %% The payer reports it; the receiver returns it.
    Before = balance_of(P),
    ?assertMatch({400, #{<<"code">> := <<"bad_reason">>}}, post("/v1/payment-reports", #{participant_id => P, operation_id => Op, reason => <<"x">>}, owner(MP))),
    ?assertMatch({403, _}, post("/v1/payment-reports", #{participant_id => F, operation_id => Op, reason => <<"mistake">>}, owner(MF))),
    {201, #{<<"report_id">> := R, <<"state">> := <<"open">>, <<"amount">> := <<"30000">>}} =
        post("/v1/payment-reports", #{participant_id => P, operation_id => Op, reason => <<"mistake">>, message => <<"wrong shop">>}, owner(MP)),
    ?assertMatch({409, #{<<"code">> := <<"already_reported">>}}, post("/v1/payment-reports", #{participant_id => P, operation_id => Op, reason => <<"mistake">>}, owner(MP))),
    {200, #{<<"reports">> := [#{<<"report_id">> := R} | _]}} = req(get, "/v1/payment-reports?participant_id=" ++ binary_to_list(F), undefined, owner(MF)),
    ?assertMatch({404, _}, post("/v1/payment-reports/" ++ binary_to_list(R) ++ "/return", #{participant_id => P}, owner(MP))),
    {202, #{<<"report_id">> := R, <<"operation_id">> := RetOp, <<"message">> := RM}} =
        post("/v1/payment-reports/" ++ binary_to_list(R) ++ "/return", #{participant_id => F}, owner(MF)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(RetOp) ++ "/signature", #{signature => eth_sign(Config, WF, RM)}, owner(MF)),
    ok = until_balance(P, Before + 30000),
    {200, #{<<"reports">> := [#{<<"report_id">> := R, <<"state">> := <<"returned">>, <<"return_operation_id">> := RetOp} | _]}} =
        req(get, "/v1/payment-reports?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    {200, #{<<"state">> := <<"closed">>}} = post("/v1/admin/payment-reports/" ++ binary_to_list(R) ++ "/close", #{note => <<"returned by the shop">>}, admin()),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%% Customer support (P-8): a person opens a case (with one of its own payments), support sees only the case and that
%% payment, replies as "Averato support", the person answers, support resolves; another person sees nothing of it.
customer_support(Config) ->
    #{player := Pl, wpl := WPl, p := P, mp := MP} = load(),
    {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(WPl)}, undefined),
    {200, #{<<"token">> := T}} = req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, WPl, M)}, undefined),
    Agent = token(#{<<"sub">> => <<"support-maria">>, <<"roles">> => [<<"support.agent">>]}),
    {ok, [{MyOp}]} = al_db:query("SELECT operation_id::text FROM operations WHERE participant_id = $1::text::uuid OR counterparty_id = $1::text::uuid LIMIT 1", [Pl]),
    {ok, [{OtherOp}]} = al_db:query("SELECT operation_id::text FROM operations WHERE participant_id = $1::text::uuid AND (counterparty_id IS NULL OR counterparty_id <> $2::text::uuid) LIMIT 1", [P, Pl]),
    ?assertMatch({400, #{<<"code">> := <<"bad_topic">>}}, post("/v1/support/cases", #{topic => <<"x">>, subject => <<"s">>, message => <<"m">>}, T)),
    ?assertMatch({400, #{<<"code">> := <<"not_your_operation">>}},
                 post("/v1/support/cases", #{topic => <<"payment">>, subject => <<"s">>, message => <<"m">>, operation_id => OtherOp}, T)),
    {201, #{<<"case_id">> := Id, <<"number">> := Num, <<"state">> := <<"open">>, <<"operation">> := #{<<"operation_id">> := MyOp},
            <<"notice">> := <<"Averato support never asks", _/binary>>}} =
        post("/v1/support/cases", #{topic => <<"payment">>, subject => <<"A payment I do not recognise">>, message => <<"What is this?">>, operation_id => MyOp}, T),
    true = is_integer(Num),
    ?assertMatch({403, _}, req(get, "/v1/support/queue", undefined, owner(MP))),
    ?assertMatch({404, _}, req(get, "/v1/support/cases/" ++ binary_to_list(Id) ++ "?participant_id=" ++ binary_to_list(P), undefined, owner(MP))),
    {200, #{<<"cases">> := [#{<<"case_id">> := Id, <<"state">> := <<"open">>} | _]}} = req(get, "/v1/support/queue?state=open", undefined, Agent),
    {200, #{<<"participant">> := #{<<"participant_id">> := Pl}, <<"messages">> := [_]}} = req(get, "/v1/support/queue/" ++ binary_to_list(Id), undefined, Agent),
    {200, #{<<"state">> := <<"waiting_for_you">>}} = post("/v1/support/queue/" ++ binary_to_list(Id) ++ "/reply", #{message => <<"It is your GeoGame reward.">>}, Agent),
    {200, #{<<"messages">> := [_, #{<<"from">> := <<"support">>, <<"author">> := <<"Averato support">>}]}} = req(get, "/v1/support/cases/" ++ binary_to_list(Id), undefined, T),
    {200, #{<<"state">> := <<"open">>}} = post("/v1/support/cases/" ++ binary_to_list(Id) ++ "/messages", #{message => <<"Thanks, I see.">>}, T),
    {200, #{<<"state">> := <<"resolved">>}} = post("/v1/support/queue/" ++ binary_to_list(Id) ++ "/state", #{state => <<"resolved">>}, Agent),
    {200, #{<<"cases">> := [#{<<"case_id">> := Id, <<"state">> := <<"resolved">>, <<"last_from">> := <<"person">>} | _]}} = req(get, "/v1/support/cases", undefined, T),
    {ok, [{1}]} = al_db:query("SELECT count(*)::int FROM audit_log WHERE action = 'support.view' AND subject = $1", [Id]),
    %% The support eAgent (owner, 20 Dec 2026): its own key, the queue and support events only; its replies marked as an
    %% AI's; it hands a case to a person with a note; revoked, refused.
    ?assertMatch({403, _}, post("/v1/admin/support-keys", #{label => <<"Support eAgent">>}, Agent)),
    {201, #{<<"key">> := <<"avs_", _/binary>> = Key, <<"key_id">> := KeyId}} = post("/v1/admin/support-keys", #{label => <<"Support eAgent">>}, admin()),
    ?assertMatch({401, #{<<"code">> := <<"not_for_a_support_key">>}}, req(get, "/v1/accounts/" ++ binary_to_list(Pl) ++ "/balance", undefined, Key)),
    {201, #{<<"case_id">> := Id2}} = post("/v1/support/cases", #{topic => <<"account">>, subject => <<"Lost my phone">>, message => <<"Help">>}, T),
    {200, #{<<"cases">> := [_ | _]}} = req(get, "/v1/support/queue?state=open", undefined, Key),
    {200, _} = post("/v1/support/queue/" ++ binary_to_list(Id2) ++ "/reply", #{message => <<"Your trusted contacts can recover it.">>}, Key),
    {200, #{<<"messages">> := [_, #{<<"author">> := <<"Averato support assistant (AI)">>, <<"ai">> := true}]}} =
        req(get, "/v1/support/cases/" ++ binary_to_list(Id2), undefined, T),
    ?assertMatch({400, #{<<"code">> := <<"note_required">>}}, post("/v1/support/queue/" ++ binary_to_list(Id2) ++ "/state", #{state => <<"escalated">>}, Key)),
    {200, #{<<"state">> := <<"escalated">>, <<"escalation_note">> := <<"Has no trusted contacts set">>}} =
        post("/v1/support/queue/" ++ binary_to_list(Id2) ++ "/state", #{state => <<"escalated">>, note => <<"Has no trusted contacts set">>}, Key),
    {200, #{<<"state">> := <<"escalated">>, <<"escalation_note">> := null}} =
        post("/v1/support/cases/" ++ binary_to_list(Id2) ++ "/messages", #{message => <<"Any news?">>}, T),
    {200, #{<<"cases">> := [#{<<"case_id">> := Id2} | _]}} = req(get, "/v1/support/queue", undefined, Agent),       % escalated first
    {200, _} = post("/v1/support/queue/" ++ binary_to_list(Id2) ++ "/reply", #{message => <<"A colleague here: let us call you.">>}, Agent),
    {200, #{<<"messages">> := Ms2}} = req(get, "/v1/support/cases/" ++ binary_to_list(Id2), undefined, T),
    #{<<"author">> := <<"Averato support">>, <<"ai">> := false} = lists:last(Ms2),
    {201, #{<<"subscription_id">> := _}} = post("/v1/webhook-subscriptions", #{url => <<"https://eagent.example/support">>}, Key),
    {200, #{<<"events">> := Evs}} = req(get, "/v1/events?after=0&limit=1000", undefined, Key),
    true = lists:all(fun(#{<<"business_unit">> := Bu}) -> Bu =:= <<"support">> end, Evs),
    %% The case's language is the one selected in the Messenger; a person on the support people list (a support person)
    %% takes the queue from its own Messenger session; not before it is added, not after it is removed.
    ?assertMatch({400, #{<<"code">> := <<"bad_language">>}},
                 post("/v1/support/cases", #{topic => <<"other">>, subject => <<"s">>, message => <<"m">>, language => <<"de">>}, T)),
    {201, #{<<"case_id">> := Id3, <<"language">> := <<"bg">>}} =
        post("/v1/support/cases", #{topic => <<"other">>, subject => <<"Въпрос"/utf8>>, message => <<"Здравейте"/utf8>>, language => <<"bg">>}, T),
    {200, #{<<"language">> := <<"en">>}} = post("/v1/support/cases/" ++ binary_to_list(Id3) ++ "/messages", #{message => <<"Sorry, English">>, language => <<"en">>}, T),
    ?assertMatch({403, _}, req(get, "/v1/support/queue", undefined, T)),
    {200, #{<<"support">> := true}} = post("/v1/admin/support-people", #{participant_id => Pl}, admin()),
    {200, #{<<"cases">> := [_ | _]}} = req(get, "/v1/support/queue", undefined, T),
    {200, _} = post("/v1/support/queue/" ++ binary_to_list(Id3) ++ "/reply", #{message => <<"Hello, support here.">>}, T),
    {200, #{<<"messages">> := Ms3}} = req(get, "/v1/support/cases/" ++ binary_to_list(Id3), undefined, T),
    #{<<"author">> := <<"Averato support">>, <<"ai">> := false} = lists:last(Ms3),
    {200, #{<<"support">> := false}} = post("/v1/admin/support-people/" ++ binary_to_list(Pl) ++ "/remove", #{}, admin()),
    ?assertMatch({403, _}, req(get, "/v1/support/queue", undefined, T)),
    {200, #{<<"revoked">> := true}} = post("/v1/admin/support-keys/" ++ binary_to_list(KeyId) ++ "/revoke", #{}, admin()),
    ?assertMatch({401, #{<<"code">> := <<"invalid_key">>}}, req(get, "/v1/support/queue", undefined, Key)).

%% A person opens its own company (P-10): its account on FirmAuth signed by the person's own wallet, the person its
%% owner; its number checked and unique; unverified until a platform admin verifies it; the person signs for it.
company_self_service(Config) ->
    W = wallet(Config),
    {201, #{<<"participant_id">> := Me}} = post("/v1/participants", #{type => person, external_id => <<"founder-1">>, display_name => <<"Maria Founder">>,
                                                                     eth_address => addr(W)}, service(<<"geogame">>)),
    {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(W)}, undefined),
    {200, #{<<"token">> := T}} = req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, W, M)}, undefined),
    ?assertMatch({403, _}, post("/v1/companies", #{name => <<"X">>}, admin())),
    ?assertMatch({400, #{<<"code">> := <<"bad_eik">>}}, post("/v1/companies", #{name => <<"Maria Foods EOOD">>, eik => <<"12345">>}, T)),
    {201, #{<<"participant_id">> := Co, <<"account">> := <<"ak_", _/binary>> = Acct, <<"eik">> := <<"205123456">>, <<"verified">> := false}} =
        post("/v1/companies", #{name => <<"Maria Foods EOOD">>, eik => <<"205123456">>, address => <<"Varna, 15 Ruse St">>}, T),
    #{address := <<"Varna, 15 Ruse St">>} = al_company:view(Co),
    ?assertMatch({409, #{<<"code">> := <<"eik_taken">>}}, post("/v1/companies", #{name => <<"Copy">>, eik => <<"205123456">>}, T)),
    {ok, #{<<"auth">> := <<"firm">>, <<"keys">> := [K], <<"threshold">> := 1}} = al_gateway:get("/v1/accounts/" ++ binary_to_list(Acct) ++ "/auth"),
    K = string:lowercase(addr(W)),
    {200, #{<<"companies">> := [#{<<"participant_id">> := Co, <<"role">> := <<"owner">>, <<"verified">> := false}]}} = req(get, "/v1/me/participants", undefined, T),
    %% the person acts for it: a till's request, and the company's own transaction signed with the person's wallet
    {201, #{<<"payee">> := #{<<"participant_id">> := Co}}} = post("/v1/payment-requests", #{payee_id => Co, amount => 1000, purpose => <<"Till">>}, T),
    {202, #{<<"operation_id">> := Op, <<"message">> := Msg}} = post("/v1/firm/signers", #{participant_id => Co, members => [Me], threshold => 1}, T),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, W, Msg)}, T),
    {200, #{<<"verified">> := true}} = post("/v1/admin/companies/" ++ binary_to_list(Co) ++ "/verify", #{}, admin()),
    _ = Me.

%% Account security (owner, 20 Dec 2026): people on PersonAuth, companies on FirmAuth. A person's trusted contacts
%% recover its account onto a new wallet (the wait is 0 here); a key changed with the person's own signature is taken
%% into the record, any other change is flagged; a moved account is refused in offers; a company's members sign 2 of 2.
account_security(Config) ->
    #{player := Pl, wpl := WPl, f := F, wf := WF, mf := MF, p := P} = load(),
    Session = fun(W) ->
        {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(W)}, undefined),
        {200, #{<<"token">> := T, <<"participant">> := #{<<"participant_id">> := Id}}} =
            req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, W, M)}, undefined),
        {T, Id} end,
    Person = fun(Ext, Name) ->
        W = wallet(Config),
        {201, #{<<"participant_id">> := Id}} = post("/v1/participants", #{type => person, external_id => Ext, display_name => Name, eth_address => addr(W)},
                                                    service(<<"geogame">>)),
        {Id, W} end,
    [{C1, W1}, {C2, W2}, {C3, W3}, {Out, WOut}] = [Person(<<"sec-", (integer_to_binary(I))/binary>>, <<"Contact ", (integer_to_binary(I))/binary>>) || I <- [1, 2, 3, 4]],
    {T, Pl} = Session(WPl),
    SignOp = fun(Tok, W, #{<<"operation_id">> := Op, <<"message">> := Msg}) ->
        post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, W, Msg)}, Tok) end,
    %% the person chooses 3 trusted contacts, 2 must confirm (its own signature)
    ?assertMatch({400, _}, post("/v1/recovery/contacts", #{contacts => [Pl], needed => 1}, T)),
    {202, Set} = post("/v1/recovery/contacts", #{contacts => [C1, C2, C3], needed => 2}, T),
    {200, #{<<"state">> := <<"final">>}} = SignOp(T, WPl, Set),
    {200, #{<<"auth">> := <<"person">>, <<"needed">> := 2, <<"contacts">> := Cs, <<"waiting_days">> := WD}} = req(get, "/v1/recovery", undefined, T),
    true = WD == 0,
    [<<"Contact 1">>, <<"Contact 2">>, <<"Contact 3">>] = lists:sort([N || #{<<"name">> := N} <- Cs]),
    %% lost phone: a contact asks for the new wallet; an outsider may not; contacts confirm with their own wallets
    NW = wallet(Config),
    {TOut, _} = Session(WOut), {T1, _} = Session(W1), {T2, _} = Session(W2),
    ?assertMatch({403, #{<<"code">> := <<"not_a_contact">>}}, post("/v1/recovery/requests", #{person_id => Pl, new_eth => addr(NW)}, TOut)),
    ?assertMatch({409, #{<<"code">> := <<"wallet_in_use">>}}, post("/v1/recovery/requests", #{person_id => Pl, new_eth => addr(WOut)}, T1)),
    ?assertMatch({404, _}, req(get, "/v1/recovery-status/" ++ binary_to_list(addr(NW)), undefined, undefined)),
    {201, #{<<"request_id">> := R, <<"text">> := Text, <<"state">> := <<"open">>}} = post("/v1/recovery/requests", #{person_id => Pl, new_eth => addr(NW)}, T1),
    ?assertMatch({409, #{<<"code">> := <<"recovery_under_way">>}}, post("/v1/recovery/requests", #{person_id => Pl, new_eth => addr(NW)}, T2)),
    {200, #{<<"asked_of_me">> := [#{<<"request_id">> := R}]}} = req(get, "/v1/recovery", undefined, T2),
    ?assertMatch({400, #{<<"code">> := <<"bad_confirmation">>}},
                 post("/v1/recovery/requests/" ++ binary_to_list(R) ++ "/confirm", #{signature => eth_sign(Config, W2, Text)}, T1)),   % not its own
    {200, #{<<"confirmed">> := 1, <<"state">> := <<"open">>}} = post("/v1/recovery/requests/" ++ binary_to_list(R) ++ "/confirm", #{signature => eth_sign(Config, W1, Text)}, T1),
    {200, #{<<"state">> := <<"started">>}} = post("/v1/recovery/requests/" ++ binary_to_list(R) ++ "/confirm", #{signature => eth_sign(Config, W2, Text)}, T2),
    {200, #{<<"recovery">> := #{<<"state">> := <<"started">>}}} = req(get, "/v1/recovery", undefined, T),     % the old phone sees it
    {200, #{<<"state">> := <<"started">>, <<"confirmed">> := 2, <<"needed">> := 2}} =                            % the new phone, no account yet
        req(get, "/v1/recovery-status/" ++ binary_to_list(addr(NW)), undefined, undefined),
    %% not me: the old phone cancels; it shows at once (not at the next sweep)
    {202, Cancel} = post("/v1/recovery/cancel", #{}, T),
    {200, #{<<"state">> := <<"final">>}} = SignOp(T, WPl, Cancel),
    {200, #{<<"recovery">> := null}} = req(get, "/v1/recovery", undefined, T),
    {200, #{<<"state">> := <<"cancelled">>}} = req(get, "/v1/recovery-status/" ++ binary_to_list(addr(NW)), undefined, undefined),
    %% asked again, confirmed again, and this time left to finish
    {201, #{<<"request_id">> := R2, <<"text">> := Text2}} = post("/v1/recovery/requests", #{person_id => Pl, new_eth => addr(NW)}, T1),
    {200, _} = post("/v1/recovery/requests/" ++ binary_to_list(R2) ++ "/confirm", #{signature => eth_sign(Config, W1, Text2)}, T1),
    {200, #{<<"state">> := <<"started">>}} = post("/v1/recovery/requests/" ++ binary_to_list(R2) ++ "/confirm", #{signature => eth_sign(Config, W2, Text2)}, T2),
    _ = R,
    ok = al_recovery:sweep(),
    {ok, [{<<"finished">>}]} = al_db:query("SELECT state FROM recovery_requests WHERE request_id = $1::text::uuid", [R2]),
    {TN, Pl} = Session(NW),                                      % the person signs in with the new wallet
    %% The Messenger's server sees exactly the account-alert events, each naming whom to alert
    Msgr = service(<<"messenger">>),
    {200, #{<<"events">> := Evs}} = req(get, "/v1/events?after=0&limit=500", undefined, Msgr),
    Types = lists:usort([T0 || #{<<"event_type">> := T0} <- Evs]),
    [] = Types -- [<<"ledger.recovery.asked">>, <<"ledger.recovery.started">>, <<"ledger.recovery.finished">>, <<"ledger.account.moved">>,
                   <<"ledger.support.reply">>, <<"ledger.payment.reported">>, <<"ledger.payroll.due">>],
    [#{<<"data">> := #{<<"person_id">> := Pl, <<"contact_ids">> := CIds}} | _] = [E || #{<<"event_type">> := <<"ledger.recovery.asked">>} = E <- Evs],
    [] = [C1, C2, C3] -- CIds,
    true = lists:any(fun(#{<<"event_type">> := <<"ledger.recovery.started">>, <<"data">> := #{<<"person_id">> := X}}) -> X =:= Pl; (_) -> false end, Evs),
    {201, #{<<"secret">> := _}} = post("/v1/webhook-subscriptions", #{url => <<"http://messenger:8590/api/ledger-events">>}, Msgr),
    %% its own key change is taken into the record; a change the Ledger did not make is flagged
    NW2 = wallet(Config),
    {202, KC} = post("/v1/account/key", #{new_eth => addr(NW2)}, TN),
    {200, #{<<"state">> := <<"final">>}} = SignOp(TN, NW, KC),
    0 = al_recovery:watch(),
    {ok, [{E2}]} = al_db:query("SELECT lower(eth_address) FROM participants WHERE participant_id = $1::text::uuid", [Pl]),
    E2 = string:lowercase(addr(NW2)),
    {ok, 1} = al_db:query("UPDATE participants SET eth_address = $2 WHERE participant_id = $1::text::uuid", [C3, addr(NW)]),
    1 = al_recovery:watch(),
    {ok, [{1}]} = al_db:query("SELECT count(*)::int FROM risk_flags WHERE participant_id = $1::text::uuid AND rule = 'key_changed'", [C3]),
    {ok, 1} = al_db:query("UPDATE participants SET eth_address = $2 WHERE participant_id = $1::text::uuid", [C3, addr(W3)]),
    %% a moved account: refused in an offer; an account already safe does not move
    ?assertMatch({409, #{<<"code">> := <<"already_safe">>}}, post("/v1/admin/accounts/" ++ binary_to_list(Out) ++ "/move", #{}, admin())),
    {ok, 1} = al_db:query("INSERT INTO participants_moved (participant_id, old_account, new_account, moved_by) VALUES ($1::text::uuid, 'ak_oldtest', 'ak_new', 'test')", [Out]),
    ?assertMatch({409, #{<<"code">> := <<"ACCOUNT_MOVED">>}},
                 post("/v1/market/open", #{participant_id => P, ref => <<"0123456789abcdef0123456789abcdef">>, seller_account => <<"ak_oldtest">>, price => 1000, lock_ms => 60000}, admin())),
    %% a company signed by 2 of its members: set by its owner (its current signer signs), then each member adds a signature
    {201, _} = post("/v1/participants/" ++ binary_to_list(F) ++ "/members", #{person_id => Pl, role => <<"operator">>}, admin()),
    {201, _} = post("/v1/participants/" ++ binary_to_list(F) ++ "/members", #{person_id => C2, role => <<"operator">>}, admin()),
    {202, Sg} = post("/v1/firm/signers", #{participant_id => F, members => [Pl, C2], threshold => 2}, owner(MF)),
    {200, #{<<"state">> := <<"final">>}} = SignOp(owner(MF), WF, Sg),
    {202, Tr} = post("/v1/transfers", #{from => F, to => P, amount => 1000}, owner(MF)),
    {200, #{<<"state">> := <<"awaiting_signature">>}} = SignOp(TN, NW2, Tr),
    {200, #{<<"state">> := <<"final">>}} = SignOp(T2, W2, Tr),
    {ok, _} = al_db:query("UPDATE company_members SET removed_at = now(), removed_by = 'test' WHERE company_id = $1::text::uuid", [F]),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

until(F) -> until(F, 80).
until(_, 0) -> ct:fail(until);
until(F, N) -> case F() of true -> ok; false -> timer:sleep(1000), until(F, N - 1) end.

until_balance(Id, Want) -> until_balance(Id, Want, 30).
until_balance(Id, Want, 0) -> ct:fail({balance, Id, Want});
until_balance(Id, Want, N) ->
    _ = al_follower:run_now(),
    case balance(Id, admin()) of
        {200, #{<<"available">> := A}} -> case binary_to_integer(A) of Want -> ok; _ -> timer:sleep(1000), until_balance(Id, Want, N - 1) end;
        _ -> timer:sleep(1000), until_balance(Id, Want, N - 1)
    end.

pay(Config, From, To, Amount, Wallet, Merchant) ->
    {202, #{<<"message">> := M, <<"operation_id">> := Op}} = post("/v1/transfers", #{from => From, to => To, amount => Amount}, owner(Merchant)),
    {200, #{<<"state">> := <<"final">>}} = post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature",
                                                #{signature => eth_sign(Config, Wallet, M)}, owner(Merchant)),
    ok.

%%--------------------------------------------------------------------
%% A stand-in for Averato Payments: payment requests (a payee needs a bank
%% route, like the real one) and the event feed. The real behaviour is
%% covered by averato_payments' own suite.

start_payments() ->
    Self = self(),
    spawn(fun() -> ets:new(payments, [named_table, public, set]), Self ! table, receive stop -> ok end end),
    receive table -> ok end,
    ets:insert(payments, [{seq, 0}, {events, []}]),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:controlling_process(L, spawn(fun() -> payments_loop(L) end)),
    Port.

payments_route(Merchant) -> ets:insert(payments, {{route, Merchant}, true}).
payments_request(Id) -> [{_, R}] = ets:lookup(payments, {request, Id}), R.
payments_paid(Id, Amount) ->
    N = ets:update_counter(payments, seq, 1),
    [{events, Evs}] = ets:lookup(payments, events),
    ets:insert(payments, {events, Evs ++ [#{event_id => N, event_type => <<"payment_request.manually_confirmed">>,
                                           data => #{request_id => binary_to_integer(Id), paid_amount => Amount, state => <<"paid">>}}]}).

payments_loop(L) ->
    {ok, S} = gen_tcp:accept(L),
    spawn(fun() -> payments_serve(S) end),
    payments_loop(L).

payments_serve(S) ->
    {Method, Path, Body} = http_read(S, <<>>),
    {Code, Resp} = case {Method, binary:split(Path, <<"?">>)} of
        {<<"POST">>, [<<"/v1/payment-requests">>]} ->
            B = jsx:decode(Body, [return_maps]),
            case ets:lookup(payments, {route, maps:get(<<"payee_id">>, B)}) of
                [] -> {409, #{code => <<"no_account_in_effect">>, detail => <<"no route">>}};
                [_] ->
                    N = ets:update_counter(payments, seq, 1), Id = integer_to_binary(N),
                    ets:insert(payments, {{request, Id}, B#{<<"state">> => <<"open">>}}),
                    {201, #{request_id => N, reference => <<"PR-TEST-", Id/binary>>,
                            pay_to => #{bank => #{iban => <<"BG80BNBG96611020345678">>}, reference => <<"PR-TEST-", Id/binary>>}}}
            end;
        {<<"POST">>, [<<"/v1/payment-requests/", Rest/binary>>]} ->
            [Id, <<"cancel">>] = binary:split(Rest, <<"/">>),
            [{_, R}] = ets:lookup(payments, {request, Id}),
            ets:insert(payments, {{request, Id}, R#{<<"state">> => <<"cancelled">>}}),
            {200, #{state => <<"cancelled">>}};
        {<<"GET">>, [<<"/v1/events">>, Qs]} ->
            After = binary_to_integer(proplists:get_value(<<"after">>, uri_string:dissect_query(Qs))),
            [{events, Evs}] = ets:lookup(payments, events),
            {200, #{events => [E || #{event_id := I} = E <- Evs, I > After]}}
    end,
    Out = jsx:encode(Resp),
    ok = gen_tcp:send(S, [<<"HTTP/1.1 ">>, integer_to_binary(Code), <<" X\r\ncontent-type: application/json\r\ncontent-length: ">>,
                          integer_to_binary(byte_size(Out)), <<"\r\nconnection: close\r\n\r\n">>, Out]),
    gen_tcp:close(S).

%% One HTTP request: the head, then Content-Length bytes of body.
http_read(S, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [ReqLine | Hs] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(ReqLine, <<" ">>, [global]),
            Len = lists:foldl(fun(H, N) ->
                                  case binary:split(string:lowercase(H), <<": ">>) of
                                      [<<"content-length">>, V] -> binary_to_integer(V);
                                      _ -> N
                                  end
                              end, 0, Hs),
            {Method, Path, body(S, Rest, Len)};
        _ -> {ok, More} = gen_tcp:recv(S, 0, 5000), http_read(S, <<Acc/binary, More/binary>>)
    end.

body(_, B, Len) when byte_size(B) >= Len -> B;
body(S, B, Len) -> {ok, More} = gen_tcp:recv(S, 0, 5000), body(S, <<B/binary, More/binary>>, Len).

%%--------------------------------------------------------------------
%% Helpers

final(Op) ->
    final(Op, 30).
final(Op, 0) -> ct:fail({not_final, Op});
final(Op, N) ->
    _ = al_follower:run_now(),
    case al_operation:find(Op) of
        {ok, #{state := <<"final">>}} -> ok;
        {ok, #{state := <<"failed">>} = O} -> ct:fail({failed, O});
        _ -> timer:sleep(1000), final(Op, N - 1)
    end.

balance(P, Who) -> req(get, "/v1/accounts/" ++ binary_to_list(P) ++ "/balance", undefined, Who).

reading_text(Kind, Account, Hour, Amount) ->
    iolist_to_binary(["AVER meter reading|", Kind, "|", Account, "|", integer_to_binary(Hour), "|", integer_to_binary(Amount), "|aver"]).

%% Wallets and meters, through gateway/tools/sign.mjs.
helper(Config, Args) ->
    string:trim(os:cmd(binary_to_list(iolist_to_binary(["cd ", ?config(gw_dir, Config), " && node tools/sign.mjs ", Args])))).
wallet(Config) -> jsx:decode(list_to_binary(helper(Config, "wallet")), [return_maps]).
meter(Config) -> jsx:decode(list_to_binary(helper(Config, "meter")), [return_maps]).
addr(#{<<"address">> := A}) -> A.
maddr(#{<<"address">> := A}) -> A.
eth_sign(Config, #{<<"key">> := K}, Msg) ->
    list_to_binary(helper(Config, ["eth ", K, " ", base64:encode(Msg)])).
meter_sign(Config, #{<<"secret">> := S}, Text) ->
    list_to_binary(helper(Config, ["meter-sign ", S, " ", base64:encode(Text)])).

save(M) -> persistent_term:put({?MODULE, state}, M).
load() -> persistent_term:get({?MODULE, state}).

reset_db(Migrations) ->
    Psql = "PGPASSWORD=devonly psql -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 55434 -U averato -d averato_ledger_test ",
    R1 = os:cmd(Psql ++ "-c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;' 2>&1"),
    R2 = [os:cmd(Psql ++ "-f " ++ M ++ " 2>&1") || M <- Migrations],
    ct:pal("db reset: ~s~s", [R1, R2]),
    ok.

wait_health(_, 0) -> {error, gateway_not_up};
wait_health(Url, N) ->
    case httpc:request(get, {Url, []}, [{timeout, 2000}], []) of
        {ok, {{_, 200, _}, _, _}} -> ok;
        _ -> timer:sleep(1000), wait_health(Url, N - 1)
    end.

read(F) -> {ok, B} = file:read_file(F), B.

%% Core-style JWTs (HS256, the shared dev secret).
token(Claims) ->
    Jwk = jose_jwk:from_oct(<<"dev-only-insecure-secret">>),
    {_, T} = jose_jws:compact(jose_jwt:sign(Jwk, #{<<"alg">> => <<"HS256">>},
                                            Claims#{<<"exp">> => erlang:system_time(second) + 3600})),
    T.
admin() -> token(#{<<"sub">> => <<"admin-1">>, <<"roles">> => [<<"platform.admin">>]}).
meters() -> token(#{<<"sub">> => <<"meters">>, <<"roles">> => [<<"service.meters">>]}).
service(S) -> token(#{<<"sub">> => S, <<"roles">> => [<<"service.", S/binary>>]}).
vclaw() -> token(#{<<"sub">> => <<"vclaw-1">>, <<"roles">> => [<<"legal.vclaw">>]}).
owner(M) -> token(#{<<"sub">> => <<"user-", M/binary>>, <<"merchant_id">> => M, <<"roles">> => [<<"merchant.owner">>]}).

uuid() -> al_util:uuid().

post(Path, Body, Token) ->
    req(post, Path, Body, Token, [{"idempotency-key", binary_to_list(uuid())}]).

raw(Path, Token) ->
    {ok, {{_, S, _}, H, B}} = httpc:request(get, {"http://127.0.0.1:8893" ++ Path, [{"authorization", "Bearer " ++ binary_to_list(Token)}]},
                                            [{timeout, 150000}], [{body_format, binary}]),
    {S, H, B}.

req(Method, Path, Body, Token) -> req(Method, Path, Body, Token, []).
req(Method, Path, Body, Token, Extra) ->
    Url = "http://127.0.0.1:8893" ++ Path,
    H = Extra ++ case Token of undefined -> []; _ -> [{"authorization", "Bearer " ++ binary_to_list(Token)}] end,
    R = case Body of
        undefined -> httpc:request(Method, {Url, H}, [{timeout, 150000}], [{body_format, binary}]);
        _ -> httpc:request(Method, {Url, H, "application/json", jsx:encode(Body)}, [{timeout, 150000}], [{body_format, binary}])
    end,
    {ok, {{_, S, _}, _, RB}} = R,
    {S, case RB of <<>> -> #{}; _ -> jsx:decode(RB, [return_maps]) end}.

%%--------------------------------------------------------------------
%% Voting in the Consumer Ring (al_vote): verified people admitted by the platform; a proposal fixes its register;
%% each member signs its ballot with its own wallet; ballots are shown only to the ring's members (after closure here),
%% never to an operator; at closure the tally, the non-voters and the sealed record's root on the chain.

voting_in_the_consumer_ring(Config) ->
    #{player := Pl, wpl := WPl, c := C} = load(),
    W2 = wallet(Config), W3 = wallet(Config),
    Person = fun(Ext, Name, W) ->
        {201, #{<<"participant_id">> := Id}} = post("/v1/participants", #{type => person, external_id => Ext, display_name => Name,
                                                                          eth_address => addr(W)}, service(<<"geogame">>)),
        Id end,
    P2 = Person(<<"voter-2">>, <<"Ivan Petrov">>, W2),
    _P3 = Person(<<"voter-3">>, <<"Elena Georgieva">>, W3),             % a person, not admitted
    Session = fun(W) ->
        {200, #{<<"nonce">> := N, <<"message">> := M}} = req(post, "/v1/citizen/challenge", #{eth_address => addr(W)}, undefined),
        {200, #{<<"token">> := T}} = req(post, "/v1/citizen/session", #{nonce => N, signature => eth_sign(Config, W, M)}, undefined),
        T end,
    T1 = Session(WPl), T2 = Session(W2), T3 = Session(W3),
    %% the ring and its creator (owner, 16 Dec): an admin records who created it; the creator is its first member and
    %% the one who checks that people are real and admits them; a company never votes
    ?assertMatch({403, _}, post("/v1/ring", #{name => <<"Varna">>, creator_id => Pl}, T1)),
    ?assertMatch({400, #{<<"code">> := <<"not_a_person">>}}, post("/v1/ring", #{name => <<"Varna">>, creator_id => C}, admin())),
    {201, #{<<"creator_id">> := Pl, <<"creator">> := <<"Maria Ivanova">>}} = post("/v1/ring", #{name => <<"Varna Consumer Ring">>, creator_id => Pl}, admin()),
    ?assertMatch({409, #{<<"code">> := <<"ring_exists">>}}, post("/v1/ring", #{name => <<"x">>, creator_id => P2}, admin())),
    {200, #{<<"name">> := <<"Varna Consumer Ring">>, <<"id">> := <<"ART-1">>, <<"number">> := 1,
            <<"title">> := <<"Averato Ring 1">>}} = req(get, "/v1/ring", undefined, T3),     % a test chain: ART
    %% the ring's name (owner, 17 Dec): the creator renames it, at most once in 30 days; reserved words only for an admin
    ?assertMatch({403, #{<<"code">> := <<"not_the_creator">>}}, post("/v1/ring/name", #{name => <<"Other">>}, T2)),
    ?assertMatch({400, #{<<"code">> := <<"bad_name">>}}, post("/v1/ring/name", #{name => <<"x">>}, T1)),
    ?assertMatch({400, #{<<"code">> := <<"bad_name">>}}, post("/v1/ring/name", #{name => <<"Ring; drop">>}, T1)),
    ?assertMatch({400, #{<<"code">> := <<"reserved_name">>}}, post("/v1/ring/name", #{name => <<"Official Averato Ring">>}, T1)),
    {200, #{<<"name">> := <<"Варна Съседи"/utf8>>, <<"id">> := <<"ART-1">>}} = post("/v1/ring/name", #{name => <<"Варна Съседи"/utf8>>}, T1),
    ?assertMatch({409, #{<<"code">> := <<"renamed_lately">>}}, post("/v1/ring/name", #{name => <<"Varna Neighbours">>}, T1)),
    {200, #{<<"name">> := <<"Averato Developers Ring">>, <<"names">> := [_, _, _]}} =
        post("/v1/ring/name", #{name => <<"Averato Developers Ring">>}, admin()),             % an admin may, and may use Averato
    {error, {error, error, _, _, <<"ring_number_fixed", _/binary>>, _}} = al_db:query("UPDATE rings SET number = 7", []),
    %% the creator is fixed for as long as the ring exists (owner, 17 Dec): never suspended or removed, never replaced
    ?assertMatch({409, #{<<"code">> := <<"creator_fixed">>}}, post("/v1/ring/members/state", #{participant_id => Pl, state => <<"suspended">>}, T1)),
    {error, {error, error, _, _, <<"ring_creator_fixed", _/binary>>, _}} =
        al_db:query("UPDATE rings SET creator_id = $1::text::uuid", [P2]),
    {error, {error, error, _, _, <<"ring_creator_fixed", _/binary>>, _}} = al_db:query("DELETE FROM rings", []),
    {error, {error, error, _, _, <<"ring_creator_fixed", _/binary>>, _}} =
        al_db:query("UPDATE ring_members SET state = 'removed' WHERE participant_id = $1::text::uuid", [Pl]),
    Admit = fun(Id, Tok) -> post("/v1/ring/members", #{participant_id => Id, verification => <<"id card, in person">>}, Tok) end,
    ?assertMatch({403, _}, Admit(P2, admin())),                                     % an operator no longer admits
    ?assertMatch({403, #{<<"code">> := <<"not_the_creator">>}}, Admit(P2, T2)),
    ?assertMatch({400, #{<<"code">> := <<"not_a_person">>}}, Admit(C, T1)),
    ?assertMatch({400, #{<<"code">> := <<"verification_required">>}}, post("/v1/ring/members", #{participant_id => P2}, T1)),
    {ok, #{account := P2A}} = al_participant:find(P2),
    {200, #{<<"state">> := <<"active">>, <<"verified_by">> := <<"Maria Ivanova (the ring's creator)">>}} =
        post("/v1/ring/members", #{account => P2A, verification => <<"id card, in person">>}, T1),   % by the account a person shows
    {200, #{<<"members">> := Ms}} = req(get, "/v1/ring/members", undefined, T1),
    2 = length(Ms),
    ?assertMatch({403, _}, req(get, "/v1/ring/members", undefined, T3)),          % not a member
    %% an admin opens a proposal; the register is fixed now (two voters)
    ?assertMatch({403, _}, post("/v1/votes", #{title => <<"x">>, body => <<"y">>, duration_s => 5}, T1)),
    {201, #{<<"proposal_id">> := V, <<"voters">> := 2, <<"options">> := [<<"approve">>, <<"reject">>, <<"abstain">>]}} =
        post("/v1/votes", #{title => <<"Plant 200 trees in Sea Garden">>, body => <<"From the city support fund, 2027.">>,
                            duration_s => 8, rule => <<"majority">>}, admin()),
    Vp = "/v1/votes/" ++ binary_to_list(V),
    %% a member sees its own status; nobody's ballot is shown before closure
    {200, #{<<"you">> := #{<<"in_register">> := true, <<"ballot">> := null, <<"notice">> := <<"opening">>}, <<"ballots">> := null}} =
        req(get, Vp, undefined, T1),
    %% a ballot: the Ledger prepares the text, the person signs it with its own wallet
    Vote = fun(T, W, Choice) ->
        {200, #{<<"nonce">> := N, <<"text">> := Tx}} = post(Vp ++ "/ballot", #{choice => Choice}, T),
        post(Vp ++ "/ballot/sign", #{nonce => N, signature => eth_sign(Config, W, Tx)}, T) end,
    ?assertMatch({400, #{<<"code">> := <<"bad_choice">>}}, post(Vp ++ "/ballot", #{choice => <<"maybe">>}, T1)),
    ?assertMatch({403, #{<<"code">> := <<"not_in_register">>}}, post(Vp ++ "/ballot", #{choice => <<"approve">>}, T3)),
    {200, #{<<"nonce">> := Nx, <<"text">> := Txx}} = post(Vp ++ "/ballot", #{choice => <<"approve">>}, T1),
    ?assertMatch({401, #{<<"code">> := <<"not_your_wallet">>}}, post(Vp ++ "/ballot/sign", #{nonce => Nx, signature => eth_sign(Config, W2, Txx)}, T1)),
    {200, #{<<"ballot">> := #{<<"choice">> := <<"reject">>}}} = Vote(T1, WPl, <<"reject">>),
    {200, #{<<"ballot">> := #{<<"choice">> := <<"approve">>, <<"text">> := <<"Averato ballot|AVER|", _/binary>>}}} = Vote(T1, WPl, <<"approve">>),   % corrected
    {200, _} = Vote(T2, W2, <<"approve">>),
    %% an operator sees the proposal and, later, the outcome -- never a ballot
    {200, Op1} = req(get, Vp, undefined, admin()),
    false = maps:is_key(<<"ballots">>, Op1) orelse maps:is_key(<<"you">>, Op1),
    %% after closure: the tally, no non-voters, every member's ballot (Maria's with its correction), the root anchored
    timer:sleep(9000),
    {200, #{<<"state">> := <<"closed">>, <<"result">> := #{<<"outcome">> := <<"approved">>, <<"counts">> := #{<<"approve">> := 2, <<"reject">> := 0},
                                                            <<"registered">> := 2, <<"voted">> := 2, <<"non_voters">> := []},
            <<"ballots">> := Bs, <<"root">> := Root, <<"anchor_tx">> := <<"th_", _/binary>>, <<"seal">> := Seal}} = req(get, Vp, undefined, T2),
    true = lists:member(Seal, [<<"pending">>, <<"final">>]),
    %% a development chain has no finality: the seal is final once the chain holds the same root
    ok = until(fun() -> {200, #{<<"seal">> := S}} = req(get, Vp, undefined, T2), S =:= <<"final">> end),
    2 = length(Bs),
    [2] = [Vs || #{<<"name">> := <<"Maria Ivanova">>, <<"versions">> := Vs} <- Bs],
    64 = byte_size(Root),
    {200, #{<<"outcome">> := <<"approved">>} = Op2} = req(get, Vp, undefined, admin()),
    false = maps:is_key(<<"ballots">>, Op2) orelse maps:is_key(<<"result">>, Op2),
    ?assertMatch({409, #{<<"code">> := <<"closed">>}}, post(Vp ++ "/ballot", #{choice => <<"reject">>}, T1)),
    %% a second vote nobody answers: no decision, both members recorded as non-voters (members only)
    {201, #{<<"proposal_id">> := V2}} = post("/v1/votes", #{title => <<"t">>, body => <<"b">>, duration_s => 2}, admin()),
    timer:sleep(3000),
    {200, #{<<"result">> := #{<<"outcome">> := <<"no_decision">>, <<"non_voters">> := NV}}} = req(get, "/v1/votes/" ++ binary_to_list(V2), undefined, T1),
    2 = length(NV),
    ok.

%%--------------------------------------------------------------------
%% Offline payments (al_offline, OfflinePurse): a company sets AVER aside in its purse; offline its wallet signs a
%% payment note; back online the note is redeemed once, and the payee is paid.

offline_payments(Config) ->
    #{c := P, mc := MP, p := C, wp := WC, mp := MC} = load(),   % the producer owns the purse, the company is paid
    Sign = fun(Op, Msg) -> post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WC, Msg)}, owner(MC)) end,
    Step = fun(Path, Body) -> {202, #{<<"operation_id">> := Op, <<"message">> := M}} = post(Path, Body#{participant_id => C}, owner(MC)),
                              {200, #{<<"state">> := <<"final">>}} = Sign(Op, M) end,
    ?assertMatch({404, #{<<"code">> := <<"no_purse">>}}, req(get, "/v1/offline/purse?participant_id=" ++ binary_to_list(C), undefined, owner(MC))),
    Step("/v1/offline/purse/open", #{}),
    Step("/v1/offline/purse/fund", #{amount => 300000}),
    {200, #{<<"balance">> := <<"300000">>, <<"certificate">> := #{<<"statement">> := <<"AVER purse|", _/binary>>, <<"signature">> := _}}} =
        req(get, "/v1/offline/purse?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    %% the note, signed offline with the company's wallet (personal_sign), exactly as the purse's note_text
    {200, #{<<"offline_purse">> := <<"ct_", PurseRest/binary>>, <<"network_id">> := Net}} = req(get, "/v1/chain/contracts", undefined, owner(MC)),
    {ok, #{account := CA}} = al_participant:find(C), {ok, #{account := PA}} = al_participant:find(P),
    Note = iolist_to_binary(["AVER offline|ak_", PurseRest, "|", CA, "|phone-1|1|", PA, "|120000|1765900000000|", Net]),
    Sig = eth_sign(Config, WC, Note),
    P0 = binary_to_integer(maps:get(<<"available">>, element(2, balance(P, owner(MP))))),
    Redeem = #{owner => CA, device => <<"phone-1">>, seq => 1, payee => PA, amount => 120000, issued_at => 1765900000000, signature => Sig},
    ?assertMatch({422, _}, post("/v1/offline/redeem", Redeem#{amount => 130000}, owner(MP))),          % altered: bad signature
    {400, #{<<"code">> := <<"bad_note">>}} = post("/v1/offline/redeem", Redeem#{issued_at => <<"2026-12-17T00:32:18.949Z">>}, owner(MP)),
    {400, #{<<"code">> := <<"bad_note">>}} = post("/v1/offline/redeem", Redeem#{device => <<"a|b">>}, owner(MP)),
    {200, #{<<"purse_account">> := <<"ak_", PurseRest/binary>>}} =
        req(get, "/v1/offline/purse?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    {200, #{<<"state">> := <<"final">>, <<"kind">> := <<"offline_redeem">>}} = post("/v1/offline/redeem", Redeem, owner(MP)),
    ok = until_balance(P, P0 + 120000),
    ?assertMatch({422, _}, post("/v1/offline/redeem", Redeem, owner(MP))),                             % once only
    {200, #{<<"balance">> := <<"180000">>}} = req(get, "/v1/offline/purse?participant_id=" ++ binary_to_list(C), undefined, owner(MC)),
    %% The owner's phone asks which of its notes are redeemed: #1 is, #2 isn't; only the owner may ask.
    {200, #{<<"redeemed">> := [#{<<"device">> := <<"phone-1">>, <<"seq">> := 1}], <<"outstanding">> := [#{<<"seq">> := 2}]}} =
        post("/v1/offline/purse/redeemed", #{participant_id => C, notes => [#{device => <<"phone-1">>, seq => 1}, #{device => <<"phone-1">>, seq => 2}]}, owner(MC)),
    {400, _} = post("/v1/offline/purse/redeemed", #{participant_id => C, notes => [#{device => <<"phone-1">>, seq => 0}]}, owner(MC)),
    {400, #{<<"code">> := <<"bad_notes">>}} = post("/v1/offline/purse/redeemed", #{participant_id => C}, owner(MC)),
    {403, _} = post("/v1/offline/purse/redeemed", #{participant_id => C, notes => []}, owner(MP)),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).


%% Bulk payments and payroll (P-3, BulkPay): a producer company pays two payees with two signatures (prepare, fund);
%% the Ledger pays the batch out by itself, all or none; the batch's state follows the chain.
bulk_payments(Config) ->
    #{p := P, wp := WP, mp := MP, c := C, player := Pl} = load(),
    Sign = fun(Op, Msg) -> post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, Msg)}, owner(MP)) end,
    Bal = fun(Id) -> {200, #{<<"available">> := X}} = balance(Id, admin()), binary_to_integer(X) end,
    C0 = Bal(C), Pl0 = Bal(Pl),
    Items = [#{participant_id => C, amount => 100000}, #{participant_id => Pl, amount => <<"50000">>}],
    ?assertMatch({400, #{<<"code">> := <<"bad_items">>}}, post("/v1/bulk-payments", #{participant_id => P, purpose => <<"x">>, items => []}, owner(MP))),
    ?assertMatch({400, #{<<"code">> := <<"bad_items">>}},
                 post("/v1/bulk-payments", #{participant_id => P, purpose => <<"x">>, items => [#{participant_id => C, amount => 1}, #{participant_id => C, amount => 2}]}, owner(MP))),
    ?assertMatch({400, #{<<"code">> := <<"pays_itself">>}},
                 post("/v1/bulk-payments", #{participant_id => P, purpose => <<"x">>, items => [#{participant_id => P, amount => 1}]}, owner(MP))),
    {202, #{<<"batch_id">> := Id, <<"operation_id">> := Op1, <<"message">> := M1}} =
        post("/v1/bulk-payments", #{participant_id => P, purpose => <<"Wages, December 2026">>, items => Items}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(Op1, M1),
    Batch = fun() -> {200, B} = req(get, "/v1/bulk-payments/" ++ binary_to_list(Id) ++ "?participant_id=" ++ binary_to_list(P), undefined, owner(MP)), B end,
    #{<<"state">> := <<"prepared">>, <<"total">> := <<"150000">>, <<"payees">> := 2} = Batch(),
    {202, #{<<"operation_id">> := Op2, <<"message">> := M2}} =
        post("/v1/bulk-payments/" ++ binary_to_list(Id) ++ "/fund", #{participant_id => P}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(Op2, M2),
    ok = until_balance(C, C0 + 100000),
    ok = until_balance(Pl, Pl0 + 50000),
    ok = until(fun() -> maps:get(<<"state">>, Batch()) =:= <<"paid">> end),
    ?assertMatch({409, #{<<"code">> := <<"not_fundable">>}},
                 post("/v1/bulk-payments/" ++ binary_to_list(Id) ++ "/fund", #{participant_id => P}, owner(MP))),
    {200, #{<<"batches">> := [#{<<"batch_id">> := Id} | _]}} = req(get, "/v1/bulk-payments?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    statements(C, Bal(C), MP).

%% Recurring payroll (P-3): saved once; on its day a run, the firm told; nothing paid until approved; the approval's
%% batch signed, its funding prepared by the Ledger at once and signed, everyone paid together; a run once only.
recurring_payroll(Config) ->
    #{p := P, wp := WP, mp := MP, c := C, player := Pl} = load(),
    Bal = fun(Id) -> balance_of(Id) end,
    Sign = fun(Op, Msg) -> post("/v1/operations/" ++ binary_to_list(Op) ++ "/signature", #{signature => eth_sign(Config, WP, Msg)}, owner(MP)) end,
    Items = [#{participant_id => C, amount => 20000}, #{participant_id => Pl, amount => 10000}],
    ?assertMatch({400, #{<<"code">> := <<"bad_day">>}}, post("/v1/payrolls", #{participant_id => P, name => <<"Wages">>, day_of_month => 29, items => Items}, owner(MP))),
    {201, #{<<"schedule_id">> := S, <<"total">> := <<"30000">>, <<"payees">> := 2}} =
        post("/v1/payrolls", #{participant_id => P, name => <<"Wages">>, day_of_month => 1, items => Items}, owner(MP)),
    {201, #{<<"schedule_id">> := S2}} = post("/v1/payrolls", #{participant_id => P, name => <<"Bonus">>, day_of_month => 1, items => Items}, owner(MP)),
    ?assertEqual(0, al_payroll:due()),                                   % saved after this month's day: next month
    {ok, _} = al_db:query("UPDATE payroll_schedules SET created_at = now() - interval '40 days'", []),
    ?assertEqual(2, al_payroll:due()),
    ?assertEqual(0, al_payroll:due()),                                   % once a month
    {200, #{<<"runs">> := Runs}} = req(get, "/v1/payroll-runs?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
    [Run] = [R || #{<<"schedule_id">> := X, <<"run_id">> := R, <<"state">> := <<"due">>} <- Runs, X =:= S],
    [Run2] = [R || #{<<"schedule_id">> := X, <<"run_id">> := R} <- Runs, X =:= S2],
    {ok, [{2}]} = al_db:query("SELECT count(*)::int FROM outbox WHERE event_type = 'ledger.payroll.due' AND data->>'payer_id' = $1", [P]),
    {200, #{<<"state">> := <<"skipped">>}} = post("/v1/payroll-runs/" ++ binary_to_list(Run2) ++ "/skip", #{participant_id => P}, owner(MP)),
    C0 = Bal(C), Pl0 = Bal(Pl),
    {202, #{<<"run_id">> := Run, <<"batch_id">> := Batch, <<"operation_id">> := Op1, <<"message">> := M1}} =
        post("/v1/payroll-runs/" ++ binary_to_list(Run) ++ "/approve", #{participant_id => P}, owner(MP)),
    ?assertMatch({409, #{<<"code">> := <<"awaiting_signature">>}}, post("/v1/payroll-runs/" ++ binary_to_list(Run) ++ "/approve", #{participant_id => P}, owner(MP))),
    {200, #{<<"state">> := <<"final">>}} = Sign(Op1, M1),
    %% The funding, prepared by the Ledger: the firm's second signature.
    BatchView = fun() -> {200, B} = req(get, "/v1/bulk-payments/" ++ binary_to_list(Batch) ++ "?participant_id=" ++ binary_to_list(P), undefined, owner(MP)), B end,
    ok = until(fun() -> maps:get(<<"fund_op">>, BatchView()) =/= null end),
    FundOp = maps:get(<<"fund_op">>, BatchView()),
    {202, #{<<"operation_id">> := FundOp, <<"message">> := M2}} =                % asking again gives the same funding
        post("/v1/bulk-payments/" ++ binary_to_list(Batch) ++ "/fund", #{participant_id => P}, owner(MP)),
    {200, #{<<"state">> := <<"final">>}} = Sign(FundOp, M2),
    ok = until_balance(C, C0 + 20000),
    ok = until_balance(Pl, Pl0 + 10000),
    ok = until(fun() ->
        {200, #{<<"runs">> := Rs}} = req(get, "/v1/payroll-runs?participant_id=" ++ binary_to_list(P), undefined, owner(MP)),
        [<<"paid">>] =:= [St || #{<<"run_id">> := R, <<"state">> := St} <- Rs, R =:= Run]
    end),
    #{<<"purpose">> := <<"Wages, ", _/binary>>} = BatchView(),
    ?assertMatch({409, #{<<"code">> := <<"not_approvable">>}}, post("/v1/payroll-runs/" ++ binary_to_list(Run) ++ "/approve", #{participant_id => P}, owner(MP))),
    {200, #{<<"active">> := false}} = post("/v1/payrolls/" ++ binary_to_list(S) ++ "", #{participant_id => P, active => false}, owner(MP)),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).

%% Monthly statements (P-4): the payee's month from the journal, its CSV's fingerprint, its PDF; others' refused.
statements(C, Balance, OtherCompany) ->
    Base = "/v1/accounts/" ++ binary_to_list(C) ++ "/statements",
    {200, #{<<"months">> := [#{<<"month">> := M, <<"provisional">> := true} | _]}} = req(get, Base, undefined, admin()),
    {200, S} = req(get, Base ++ "/" ++ binary_to_list(M), undefined, admin()),
    #{<<"opening_balance">> := O, <<"closing_balance">> := Cl, <<"lines">> := Ls, <<"fingerprint">> := Fp} = S,
    ?assertEqual(binary_to_integer(Cl), binary_to_integer(O) + lists:sum([binary_to_integer(X) || #{<<"amount">> := X} <- Ls])),
    ?assertEqual(Balance, binary_to_integer(Cl)),
    ?assert(lists:any(fun(#{<<"title">> := T, <<"amount">> := A}) -> T =:= <<"You received a bulk payment">> andalso A =:= <<"100000">> end, Ls)),
    {200, CsvH, Csv} = raw(Base ++ "/" ++ binary_to_list(M) ++ "?format=csv", admin()),
    "text/csv; charset=utf-8" = proplists:get_value("content-type", CsvH),
    ?assertEqual(Fp, binary:encode_hex(crypto:hash(sha256, Csv), lowercase)),
    ?assertEqual(length(Ls) + 3, length(binary:split(Csv, <<"\r\n">>, [global])) - 1),   % header, opening, lines, closing
    {200, _, <<"%PDF-1.4", _/binary>> = Pdf} = raw(Base ++ "/" ++ binary_to_list(M) ++ "?format=pdf", admin()),
    <<"%%EOF\n">> = binary:part(Pdf, byte_size(Pdf) - 6, 6),
    ?assertMatch({400, #{<<"code">> := <<"bad_month">>}}, req(get, Base ++ "/2999-01", undefined, admin())),
    ?assertMatch({404, _}, req(get, Base ++ "/" ++ binary_to_list(M), undefined, owner(OtherCompany))),
    {200, #{<<"ok">> := true, <<"differences">> := []}} = post("/v1/admin/reconciliation/run", #{}, admin()).
