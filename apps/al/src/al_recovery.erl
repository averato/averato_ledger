%%%-------------------------------------------------------------------
%%% @doc Account security (owner, 20 Dec 2026).
%%%  * Recovery without the recovery words (P-6), on PersonAuth: the person chooses trusted contacts (its own
%%%    signature); after a lost phone, one contact asks for the person's new wallet (scanned from the new phone), and
%%%    contacts confirm by signing the recovery text with their own wallets. When enough have, the Ledger starts the
%%%    recovery on the chain; after the waiting period (3 days) it finishes it, and the person signs in with the new
%%%    wallet. The old phone sees it and can cancel during the wait. Averato decides nothing in it.
%%%  * Key watch: every wallet account's key on the chain is compared with the Ledger's record; a change the Ledger did
%%%    not make (CompanyAuth let anyone replace a key) is flagged at once (risk flag key_changed, ledger.security event).
%%%  * Moving an account off CompanyAuth (admin): a new address on the same wallet; the old one disallowed and refused
%%%    (ACCOUNT_MOVED); only an account holding nothing.
%%%  * A company's signers (FirmAuth): its owner sets which members sign and how many must.
%%% @end
%%%-------------------------------------------------------------------
-module(al_recovery).
-export([move/3, on_final/3, pending_for/1, public_status/1, view/1, set_contacts/3, cancel/3, change_key/3, ask/3, confirm/3, sweep/0, watch/0, move/2, moved/1, previous/1, set_signers/3]).

-define(EXPIRE_DAYS, 7).

%% -- the person ---------------------------------------------------------------------------------------------------

view(#{participant_id := Me, account := A, eth_address := MyEth}) ->
    Auth = auth(A),
    {ok, Asks} = al_db:query("SELECT request_id::text FROM recovery_requests WHERE state IN ('open', 'started') "
                             "AND $1 = ANY(contacts) AND person_id <> $2::text::uuid ORDER BY created_at DESC", [lower(MyEth), Me]),
    {ok, 200, #{auth => maps:get(<<"auth">>, Auth, null),
                contacts => [contact(E) || E <- maps:get(<<"contacts">>, Auth, [])], needed => maps:get(<<"needed">>, Auth, 0),
                waiting_days => case maps:get(<<"delay_ms">>, Auth, null) of null -> null; D -> D / 86400000 end,
                recovery => case mine(Me) of none -> null; R -> R end,
                asked_of_me => [request(Id) || {Id} <- Asks]}}.

%% The person's own signature: its trusted contacts (participants who are people) and how many must confirm.
set_contacts(#{participant_id := Me, type := <<"person">>} = P, B, Caller) ->
    Ids = maps:get(<<"contacts">>, B, []), N = maps:get(<<"needed">>, B, 2),
    Eths = [E || Id <- Ids, {ok, #{type := <<"person">>, eth_address := E, participant_id := X}} <- [al_participant:find(Id)], X =/= Me, E =/= null],
    case is_list(Ids) andalso length(Eths) =:= length(Ids) andalso length(Ids) =< 5 andalso is_integer(N)
         andalso ((Ids =:= [] andalso N =:= 0) orelse (N >= 1 andalso N =< length(Ids))) of
        false -> {error, 400, <<"bad_contacts">>, <<"contacts: up to 5 other people (participant ids); needed: 1 to their number (0 with none)">>};
        true -> own(P, Caller, recovery_contacts, #{contacts => Eths, needed => N})
    end;
set_contacts(_, _, _) -> {error, 400, <<"not_a_person">>, <<"recovery through contacts is for a person's account">>}.

%% The old phone (its current key): not me, stop the recovery.
cancel(P, _B, Caller) -> own(P, Caller, recovery_cancel, #{}).

%% The person's own new wallet (signed with the current one).
change_key(P, B, Caller) ->
    case maps:get(<<"new_eth">>, B, null) of
        <<"0x", H/binary>> = E when byte_size(H) =:= 40 -> own(P, Caller, key_change, #{new_eth => E}, <<"new wallet ", (lower(E))/binary>>);
        _ -> {error, 400, <<"bad_eth_address">>, <<"new_eth: the new wallet's address (0x…)">>}
    end.

%% A trusted contact asks for the person's new wallet; its own confirmation can come with it.
ask(#{participant_id := Me, eth_address := MyEth} = P, B, Caller) ->
    case {al_participant:find(maps:get(<<"person_id">>, B, <<>>)), maps:get(<<"new_eth">>, B, null)} of
        {{ok, #{type := <<"person">>, account := A, participant_id := Person}}, <<"0x", H/binary>> = NewEth} when byte_size(H) =:= 40, Person =/= Me ->
            InUse = al_db:query("SELECT count(*) FROM participants WHERE lower(eth_address) = lower($1)", [NewEth]),
            Auth = case InUse of {ok, [{0}]} -> auth(A); _ -> in_use end,
            ask_with(Auth, A, Person, NewEth, Me, MyEth, P, B, Caller);
        _ -> {error, 400, <<"bad_request">>, <<"person_id (another person) and new_eth (0x…) are needed">>}
    end.

ask_with(in_use, _, _, _, _, _, _, _, _) ->
    {error, 409, <<"wallet_in_use">>, <<"this wallet already has its own account; the new phone needs a wallet that opened no account">>};
ask_with(Auth, A, Person, NewEth, Me, MyEth, P, B, Caller) ->
            Contacts = maps:get(<<"contacts">>, Auth, []),
            case lists:member(lower(MyEth), Contacts) of
                false -> {error, 403, <<"not_a_contact">>, <<"only one of this person's trusted contacts may ask">>};
                true ->
                    {ok, #{<<"text">> := Text}} = al_gateway:get("/v1/accounts/" ++ binary_to_list(A) ++ "/recovery-text/" ++ binary_to_list(NewEth)),
                    Id = al_util:uuid(),
                    case catch al_db:query("INSERT INTO recovery_requests (request_id, person_id, account, new_eth, text, contacts, needed, asked_by) "
                                           "VALUES ($1::text::uuid, $2::text::uuid, $3, $4, $5, $6, $7, $8::text::uuid)",
                                           [Id, Person, A, lower(NewEth), Text, Contacts, maps:get(<<"needed">>, Auth), Me]) of
                        {ok, 1} ->
                            %% the person and each trusted contact (to confirm in their own Messenger)
                            {ok, Cs} = al_db:query("SELECT participant_id::text FROM participants WHERE type = 'person' "
                                                   "AND lower(eth_address) = ANY($1::text[])", [Contacts]),
                            _ = al_db:tx(fun(Q) -> al_outbox:emit(Q, <<"ledger.recovery.asked">>, <<"recovery:", Id/binary>>, [], <<"payments">>,
                                                                  #{request_id => Id, person_id => Person, contact_ids => [C || {C} <- Cs]}) end),
                            case maps:get(<<"signature">>, B, null) of
                                null -> {ok, 201, request(Id)};
                                Sig -> confirm(P, #{<<"request_id">> => Id, <<"signature">> => Sig}, Caller)
                            end;
                        _ -> {error, 409, <<"recovery_under_way">>, <<"a recovery of this account is already under way">>}
                    end
            end.

%% At once when the person's own transaction is final (not at the next sweep): a cancel ends its recovery; a key
%% change is taken into the record.
on_final(Q, <<"recovery_cancel">>, Op) ->
    {ok, _} = Q("UPDATE recovery_requests SET state = 'cancelled', updated_at = now() WHERE state IN ('open', 'started') "
                "AND person_id = (SELECT participant_id FROM operations WHERE operation_id = $1::text::uuid)", [Op]),
    ok;
on_final(Q, <<"key_change">>, Op) ->
    {ok, _} = Q("UPDATE participants p SET eth_address = substring(o.purpose FROM 12) FROM operations o "
                "WHERE o.operation_id = $1::text::uuid AND p.participant_id = o.participant_id AND o.purpose LIKE 'new wallet 0x%'", [Op]),
    ok;
on_final(_, _, _) -> ok.

%% Is a recovery onto this wallet under way? {pending, RequestId} or none.
pending_for(Eth) ->
    case al_db:query("SELECT request_id::text FROM recovery_requests WHERE new_eth = lower($1) AND state IN ('open', 'started') LIMIT 1", [Eth]) of
        {ok, [{R}]} -> {pending, R};
        _ -> none
    end.

%% For the new phone, which has no account yet: the state of the recovery onto its wallet (public, by the wallet; no
%% name, no account).
public_status(Eth) ->
    case al_db:query("SELECT request_id::text, state, needed, ready_at, (SELECT count(*) FROM recovery_confirmations c WHERE c.request_id = r.request_id) "
                     "FROM recovery_requests r WHERE new_eth = lower($1) ORDER BY created_at DESC LIMIT 1", [Eth]) of
        {ok, [{R, S, N, At, C}]} -> {ok, 200, #{request_id => R, state => S, needed => N, confirmed => C, ready_at => al_util:ts(At)}};
        _ -> {error, 404, <<"no_recovery">>, <<"no recovery onto this wallet">>}
    end.

%% A trusted contact confirms with its own wallet's signature of the request's text; with enough, the recovery starts.
confirm(#{participant_id := Me, eth_address := MyEth}, #{<<"request_id">> := Id} = B, _Caller) ->
    case row(Id) of
        #{state := <<"open">>, text := Text, contacts := Cs, needed := N, account := A, new_eth := NewEth} ->
            Sig = maps:get(<<"signature">>, B, null),
            Signer = case al_gateway:post("/v1/eth-signer", #{message => Text, signature => Sig}) of
                         {ok, #{<<"address">> := Ad}} -> lower(Ad);
                         _ -> none
                     end,
            case Signer =:= lower(MyEth) andalso lists:member(Signer, Cs) of
                false -> {error, 400, <<"bad_confirmation">>, <<"the signature must be your own wallet's, of this request's text, and you one of the contacts">>};
                true ->
                    {ok, _} = al_db:query("INSERT INTO recovery_confirmations (request_id, contact_id, signature) VALUES ($1::text::uuid, $2::text::uuid, $3) "
                                          "ON CONFLICT DO NOTHING", [Id, Me, Sig]),
                    {ok, Sigs} = al_db:query("SELECT signature FROM recovery_confirmations WHERE request_id = $1::text::uuid", [Id]),
                    case length(Sigs) >= N of
                        false -> {ok, 200, request(Id)};
                        true ->
                            case al_gateway:post("/v1/recovery/start", #{account => A, new_eth => NewEth, confirmations => [S || {S} <- Sigs]}) of
                                {ok, _} ->
                                    ReadyMs = case auth(A) of #{<<"pending">> := #{<<"ready_at">> := R}} -> R; _ -> erlang:system_time(millisecond) end,
                                    {ok, _} = al_db:query("UPDATE recovery_requests SET state = 'started', ready_at = to_timestamp($2 / 1000.0), updated_at = now() "
                                                          "WHERE request_id = $1::text::uuid", [Id, ReadyMs]),
                                    {ok, [{Pers}]} = al_db:query("SELECT person_id::text FROM recovery_requests WHERE request_id = $1::text::uuid", [Id]),
                                    _ = al_db:tx(fun(Q) -> al_outbox:emit(Q, <<"ledger.recovery.started">>, <<"recovery:", Id/binary>>, [], <<"payments">>,
                                                                          #{request_id => Id, account => A, person_id => Pers}) end),
                                    {ok, 200, request(Id)};
                                {error, S, C, D} -> {error, S, C, D}
                            end
                    end
            end;
        #{state := St} -> {error, 409, <<"not_open">>, <<"this recovery is ", St/binary>>};
        none -> {error, 404, <<"no_request">>, <<"no such recovery request">>}
    end.

%% Every few minutes: started recoveries finished after their wait (or found cancelled), stale asks expired.
sweep() ->
    {ok, _} = al_db:query("UPDATE recovery_requests SET state = 'expired', updated_at = now() WHERE state = 'open' "
                          "AND created_at < now() - make_interval(days => $1)", [?EXPIRE_DAYS]),
    {ok, Rows} = al_db:query("SELECT request_id::text, person_id::text, account, new_eth, ready_at <= now() FROM recovery_requests WHERE state = 'started'", []),
    [case catch follow(Id, Person, A, NewEth, Due) of
         {'EXIT', Why} -> logger:warning("recovery ~s: following it failed: ~0p", [Id, Why]);
         _ -> ok
     end || {Id, Person, A, NewEth, Due} <- Rows],
    ok.

follow(Id, Person, A, NewEth, Due) ->
    Auth = auth(A),
    case {maps:get(<<"pending">>, Auth, null), maps:get(<<"eth">>, Auth, null)} of
        {null, NewEth} -> finished(Id, Person, NewEth);
        {null, _} -> {ok, _} = al_db:query("UPDATE recovery_requests SET state = 'cancelled', updated_at = now() WHERE request_id = $1::text::uuid", [Id]);
        {_, _} when Due ->
            case al_gateway:post("/v1/recovery/finish", #{account => A}) of
                {ok, _} -> finished(Id, Person, NewEth);
                %% not finished this time (e.g. TOO_EARLY: the chain's clock is behind); said, and tried again next sweep
                Refused -> logger:notice("recovery ~s: the chain did not finish it yet: ~0p", [Id, Refused])
            end;
        _ -> ok
    end.

finished(Id, Person, NewEth) ->
    al_db:tx(fun(Q) ->
        {ok, _} = Q("UPDATE recovery_requests SET state = 'finished', updated_at = now() WHERE request_id = $1::text::uuid", [Id]),
        {ok, 1} = Q("UPDATE participants SET eth_address = $2 WHERE participant_id = $1::text::uuid", [Person, NewEth]),
        ok = al_audit:log(Q, <<"system:recovery">>, <<"account.recovered">>, Person, null, #{request_id => Id, new_eth => NewEth}),
        _ = al_outbox:emit(Q, <<"ledger.recovery.finished">>, <<"recovery:", Id/binary>>, [], <<"payments">>, #{request_id => Id, person_id => Person}),
        ok
    end).

%% -- the key watch ------------------------------------------------------------------------------------------------

%% Each wallet account's key on the chain against the Ledger's record. A key the person changed with its own
%% signature (key_change, final) is taken into the record; any other change is flagged once.
watch() ->
    {ok, Rows} = al_db:query("SELECT participant_id::text, account, lower(eth_address) FROM participants "
                             "WHERE type IN ('person', 'company') AND auth_contract IS NOT NULL AND account IS NOT NULL", []),
    length([x || {Id, A, Eth} <- Rows, watch_one(Id, A, Eth) =:= flagged]).

watch_one(Id, A, Eth) ->
    case catch auth(A) of
        #{<<"auth">> := <<"firm">>} -> ok;
        #{<<"eth">> := Eth} -> ok;
        #{<<"eth">> := Chain} when is_binary(Chain) ->
            case al_db:query("SELECT count(*) FROM operations WHERE participant_id = $1::text::uuid AND kind = 'key_change' AND state = 'final' "
                             "AND purpose = $2", [Id, <<"new wallet ", Chain/binary>>]) of
                {ok, [{N}]} when N > 0 ->
                    {ok, 1} = al_db:query("UPDATE participants SET eth_address = $2 WHERE participant_id = $1::text::uuid", [Id, Chain]), ok;
                _ ->
                    case al_db:query("SELECT count(*) FROM risk_flags WHERE participant_id = $1::text::uuid AND rule = 'key_changed' AND state = 'open'", [Id]) of
                        {ok, [{0}]} ->
                            al_db:tx(fun(Q) ->
                                {ok, _} = Q("INSERT INTO risk_flags (rule, participant_id, detail) VALUES ('key_changed', $1::text::uuid, $2::text::jsonb)",
                                            [Id, jsx:encode(#{account => A, ledger => Eth, chain => Chain})]),
                                _ = al_outbox:emit(Q, <<"ledger.security.key_changed">>, <<"participant:", Id/binary>>, [], <<"monitoring">>,
                                                   #{participant_id => Id, account => A}),
                                ok
                            end),
                            flagged;
                        _ -> ok
                    end
            end;
        _ -> ok
    end.

%% -- moving an account off CompanyAuth (admin) --------------------------------------------------------------------

move(PId, Caller) -> move(PId, Caller, #{}).

%% Opts: energy => true moves a producer or consumer too and re-registers it in EnergyMint on its new address (test
%% city only: application:set_env(al, move_energy, true); its energy debt stays with the old address).
move(PId, Caller, Opts) ->
    Energy = maps:get(energy, Opts, false) =:= true andalso application:get_env(al, move_energy, false) =:= true,
    case al_participant:find(PId) of
        {ok, #{energy_role := Role} = P} when Role =/= null, Energy ->
            case move(PId, Caller, #{}, energy_ok) of
                {ok, 200, V} -> reregister(P, Caller, V);
                Err -> Err
            end;
        _ -> move(PId, Caller, Opts, check)
    end.

reregister(#{participant_id := Id, energy_role := <<"producer">>, meter_key := M, capacity_w := Cap, licence_ref := L}, Caller, V) ->
    case al_operation:set_producer(#{<<"participant_id">> => Id, <<"meter_key">> => M, <<"capacity_w">> => Cap, <<"licence_ref">> => L}, Caller) of
        {ok, _, #{state := <<"final">>}} -> {ok, 200, V#{energy => producer}};
        R -> {error, 500, <<"reregister_failed">>, iolist_to_binary(io_lib:format("moved, but not re-registered: ~p", [R]))}
    end;
reregister(#{participant_id := Id, energy_role := <<"consumer">>, meter_key := M, producer_id := Pr, type := T}, Caller, V) ->
    case al_operation:set_consumer(#{<<"participant_id">> => Id, <<"meter_key">> => M, <<"producer_id">> => Pr,
                                     <<"household">> => T =:= <<"person">>}, Caller) of
        {ok, _, #{state := <<"final">>}} -> {ok, 200, V#{energy => consumer}};
        R -> {error, 500, <<"reregister_failed">>, iolist_to_binary(io_lib:format("moved, but not re-registered: ~p", [R]))}
    end.

move(PId, Caller, _Opts, Mode) ->
    case al_participant:find(PId) of
        {ok, #{energy_role := Role}} when Role =/= null, Mode =:= check ->
            {error, 409, <<"energy_participant">>, <<"EnergyMint knows this account by its address: re-register it there first">>};
        {ok, #{type := T, account := Old, auth_contract := OldCt, eth_address := Eth}} when (T =:= <<"person">> orelse T =:= <<"company">>), Old =/= null ->
            Auth = auth(Old),
            {ok, Bal} = al_gateway:get("/v1/accounts/" ++ binary_to_list(Old) ++ "/balances"),
            Leave = application:get_env(al, move_leaving_balance, false) =:= true,
            case {maps:get(<<"auth">>, Auth, null), binary_to_integer(maps:get(<<"balance">>, Bal, <<"0">>)), al_recon:balance(Old)} of
                {Kind, _, _} when Kind =:= <<"person">>; Kind =:= <<"firm">> -> {error, 409, <<"already_safe">>, <<"this account is already on ", Kind/binary>>};
                %% Holding AVER: refused, unless this Ledger allows leaving it behind (test city only, set at run time:
                %% application:set_env(al, move_leaving_balance, true); the old account is disallowed and its test AVER
                %% stays there, re-funded on the new account by the faucet).
                {_, B, L} when (B =/= 0 orelse L =/= 0) andalso not Leave -> {error, 409, <<"has_balance">>, <<"the account holds AVER; move it first">>};
                _ ->
                    AuthKind = case T of <<"person">> -> person; _ -> firm end,
                    case al_gateway:post("/v1/accounts", #{kind => company, eth => Eth, auth => AuthKind}) of
                        {ok, #{<<"account">> := New, <<"auth_contract">> := Ct}} ->
                            {ok, _} = al_gateway:post("/v1/accounts/" ++ binary_to_list(Old) ++ "/disallow", #{}),
                            al_db:tx(fun(Q) ->
                                {ok, 1} = Q("UPDATE participants SET account = $2, auth_contract = $3 WHERE participant_id = $1::text::uuid", [PId, New, Ct]),
                                {ok, 1} = Q("INSERT INTO participants_moved (participant_id, old_account, old_auth_contract, new_account, moved_by) "
                                            "VALUES ($1::text::uuid, $2, $3, $4, $5)", [PId, Old, OldCt, New, Caller]),
                                ok = al_audit:log(Q, Caller, <<"account.moved">>, PId, #{account => Old}, #{account => New, auth => AuthKind}),
                                _ = al_outbox:emit(Q, <<"ledger.account.moved">>, <<"participant:", PId/binary>>, [], <<"payments">>,
                                                   #{participant_id => PId, old_account => Old, new_account => New}),
                                ok
                            end),
                            %% its agents answer to the new address (their limits are signed again by the principal)
                            ok = al_agents:follow_principal(PId, New),
                            {ok, 200, #{participant_id => PId, old_account => Old, new_account => New, auth => AuthKind}};
                        Err -> Err
                    end
            end;
        {ok, _} -> {error, 400, <<"not_a_wallet_account">>, <<"only a person's or company's wallet account moves">>};
        none -> {error, 404, <<"participant_not_found">>, <<>>}
    end.

%% Is this an old, moved account? {moved, Participant} or false.
moved(A) when is_binary(A) ->
    case al_db:query("SELECT participant_id::text FROM participants_moved WHERE old_account = $1", [A]) of
        {ok, [{P}]} -> {moved, P};
        _ -> false
    end;
moved(_) -> false.

previous(PId) ->
    {ok, Rows} = al_db:query("SELECT old_account FROM participants_moved WHERE participant_id = $1::text::uuid ORDER BY moved_at", [PId]),
    [A || {A} <- Rows].

%% -- a company's signers (FirmAuth) -------------------------------------------------------------------------------

%% Which members sign for the company and how many must: an owner's choice, signed by the company's current signers.
set_signers(#{type := <<"company">>} = P, B, Caller) ->
    Ids = maps:get(<<"members">>, B, []), N = maps:get(<<"threshold">>, B, 1),
    Eths = [E || Id <- Ids, {ok, #{type := <<"person">>, eth_address := E}} <- [al_participant:find(Id)], E =/= null],
    case is_list(Ids) andalso Ids =/= [] andalso length(Eths) =:= length(Ids) andalso length(Ids) =< 7 andalso is_integer(N) andalso N >= 1 andalso N =< length(Ids) of
        false -> {error, 400, <<"bad_signers">>, <<"members: 1 to 7 people (participant ids); threshold: 1 to their number">>};
        true -> own(P, Caller, firm_keys, #{keys => Eths, threshold => N})
    end;
set_signers(_, _, _) -> {error, 400, <<"not_a_company">>, <<"signers are for a company's account">>}.

%% -- helpers ------------------------------------------------------------------------------------------------------

own(P, Caller, Action, Fields) -> own(P, Caller, Action, Fields, null).
own(#{account := A} = P, Caller, Action, Fields, Purpose) ->
    al_operation:start(Action, P, undefined, null, Purpose, Caller, fun(_) -> Fields#{action => Action, from => A} end, fun(_, _) -> ok end).

auth(A) ->
    case al_gateway:get("/v1/accounts/" ++ binary_to_list(A) ++ "/auth") of
        {ok, M} -> M;
        _ -> #{}
    end.

contact(Eth) ->
    case al_db:query("SELECT participant_id::text FROM participants WHERE type = 'person' AND lower(eth_address) = $1 LIMIT 1", [Eth]) of
        {ok, [{Id}]} -> {ok, P} = al_participant:find(Id), #{participant_id => Id, name => al_participant:name_of(P), wallet => Eth};
        _ -> #{participant_id => null, name => null, wallet => Eth}
    end.

mine(Person) ->
    case al_db:query("SELECT request_id::text FROM recovery_requests WHERE person_id = $1::text::uuid AND state IN ('open', 'started') LIMIT 1", [Person]) of
        {ok, [{Id}]} -> request(Id);
        _ -> none
    end.

row(Id) ->
    case catch al_db:query("SELECT state, text, contacts, needed, account, new_eth FROM recovery_requests WHERE request_id = $1::text::uuid", [Id]) of
        {ok, [{S, T, Cs, N, A, E}]} -> #{state => S, text => T, contacts => Cs, needed => N, account => A, new_eth => E};
        _ -> none
    end.

request(Id) ->
    {ok, [{P, E, T, N, S, R, Asked, At}]} =
        al_db:query("SELECT person_id::text, new_eth, text, needed, state, ready_at, asked_by::text, created_at FROM recovery_requests "
                    "WHERE request_id = $1::text::uuid", [Id]),
    {ok, Cs} = al_db:query("SELECT contact_id::text FROM recovery_confirmations WHERE request_id = $1::text::uuid", [Id]),
    {ok, Person} = al_participant:find(P),
    #{request_id => Id, person => #{participant_id => P, name => al_participant:name_of(Person)}, new_eth => E, text => T,
      needed => N, confirmed => length(Cs), confirmed_by => [C || {C} <- Cs], state => S, ready_at => al_util:ts(R),
      asked_by => Asked, created_at => al_util:ts(At)}.

lower(null) -> null;
lower(B) -> string:lowercase(B).
