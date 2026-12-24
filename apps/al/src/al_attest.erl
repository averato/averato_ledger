%%%-------------------------------------------------------------------
%%% @doc Operator attestations (docs/AGENT_NETWORK_FORMATS_v0.1.md §2.4; plan B2):
%%% the Ledger, as ONE issuer among those a verifier may accept, states that an
%%% operator key belongs to a Ledger participant with a verified name.
%%%
%%% - Asked by a signed-in citizen, with proof of holding the operator key: a
%%%   hybrid-signed `fvllmp-attest-request|<operator>|<issuer>|<participant>|<time>'.
%%% - Signed by the Ledger's issuer key in the key process (never in this VM).
%%% - Revoked by the same citizen: an entry in the Ledger's own revocation feed,
%%%   which is refreshed every 5 minutes and sent to mirrors anyone may run.
%%% The Ledger keeps which participant asked for which attestation (to revoke it);
%%% verifiers never need to ask it anything.
%%% @end
%%%-------------------------------------------------------------------
-module(al_attest).
-behaviour(gen_server).
-export([start_link/0, issuer/0, request/2, mine/1, revoke/2, publish/0, mirrors/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(YEAR, 365 * 86400).
-define(EVERY_MS, 5 * 60 * 1000).

key() -> application:get_env(al, attest_issuer_key, "ledger-issuer").
%% The mirrors the feed is sent to: a list (tests), or comma-separated (containers).
mirrors() ->
    application:get_env(al, attest_mirrors, []) ++
        [string:trim(M) || M <- string:split(application:get_env(al, attest_mirrors_csv, ""), ",", all), string:trim(M) =/= ""].

%% The issuer's public keys and identity (made once, kept by the key process).
issuer() ->
    case al_keyd:call(#{op => pub, key => list_to_binary(key())}) of
        {ok, P} -> {ok, maps:with([<<"id">>, <<"kind">>, <<"classical_pub">>, <<"ml_dsa_pub">>], P)};
        {error, <<"no_such_key">>} ->
            case al_keyd:call(#{op => new, key => list_to_binary(key()), kind => <<"ed25519">>}) of
                {ok, P} -> {ok, maps:with([<<"id">>, <<"kind">>, <<"classical_pub">>, <<"ml_dsa_pub">>], P)};
                E -> E
            end;
        E -> E
    end.

%% A citizen asks: the proof binds the operator key, this issuer, this participant and now.
request(Participant, B) ->
    Proof = maps:get(<<"proof">>, B, null),
    case {is_map(Proof) andalso averato_pq:check_item(Proof, <<"fvllmp-attest-request">>), issuer(), al_participant:find(Participant)} of
        {false, _, _} -> {error, 400, <<"proof_required">>, <<"proof: the signed fvllmp-attest-request">>};
        {{error, R}, _, _} -> {error, 422, R, <<"the proof does not verify">>};
        {_, {error, _}, _} -> {error, 503, <<"issuer_unavailable">>, <<"the key process is not reachable">>};
        {_, _, none} -> {error, 404, <<"participant_not_found">>, <<>>};
        {{ok, #{<<"fields">> := [_, Op, Iss, Part, At], <<"signer">> := Signer}}, {ok, #{<<"id">> := Issuer}}, {ok, P}} ->
            Name = al_participant:name_of(P),
            Now = erlang:system_time(second),
            Fresh = case catch calendar:rfc3339_to_system_time(binary_to_list(At)) of T when is_integer(T) -> abs(Now - T) =< 600; _ -> false end,
            if
                Signer =/= Op -> {error, 422, <<"proof_not_by_that_key">>, <<>>};
                Iss =/= Issuer -> {error, 422, <<"proof_for_another_issuer">>, <<>>};
                Part =/= Participant -> {error, 422, <<"proof_for_another_participant">>, <<>>};
                not Fresh -> {error, 422, <<"proof_too_old">>, <<"sign a new request (10 minutes)">>};
                not is_binary(Name) -> {error, 409, <<"no_verified_name">>, <<>>};
                true ->
                    case binary:match(Name, <<"|">>) of
                        nomatch -> issue(Participant, Op, Name, Issuer, Now);
                        _ -> {error, 409, <<"name_unusable">>, <<"the name contains |">>}
                    end
            end
    end.

issue(Participant, Op, Name, Issuer, Now) ->
    St = iolist_to_binary(["fvllmp-attest|", Issuer, "|", Op, "|", Name, "|ledger-participant|", iso(Now), "|", iso(Now + ?YEAR)]),
    case al_keyd:call(#{op => sign, key => list_to_binary(key()), statement => St}) of
        {ok, #{<<"classical_sig">> := CS, <<"ml_dsa_sig">> := MS}} ->
            {ok, I} = issuer(),
            Item = #{statement => St, signer => Issuer, classical => maps:get(<<"kind">>, I),
                     classical_pub => b64(maps:get(<<"classical_pub">>, I)), ml_dsa_pub => b64(maps:get(<<"ml_dsa_pub">>, I)),
                     classical_sig => b64(CS), ml_dsa_sig => b64(MS)},
            Sha = hex(crypto:hash(sha256, St)),
            {ok, 1} = al_db:query("INSERT INTO operator_attestations (statement_sha, participant_id, operator_id, statement, issued_at, not_after) "
                                  "VALUES ($1, $2::text::uuid, $3, $4, to_timestamp($5), to_timestamp($6))", [Sha, Participant, Op, St, Now, Now + ?YEAR]),
            {ok, 201, #{attestation => Item, sha => Sha}};
        {error, E} -> {error, 503, <<"issuer_unavailable">>, iolist_to_binary(io_lib:format("~p", [E]))}
    end.

mine(Participant) ->
    {ok, Rows} = al_db:query("SELECT statement_sha, operator_id, issued_at, not_after, revoked_at FROM operator_attestations "
                             "WHERE participant_id = $1::text::uuid ORDER BY issued_at DESC", [Participant]),
    {ok, 200, #{attestations => [#{sha => S, operator_id => O, issued_at => ts(I), not_after => ts(N), revoked_at => ts(R)} || {S, O, I, N, R} <- Rows]}}.

%% Only the participant it was issued to; it goes into the Ledger's feed at once.
revoke(Participant, Sha) ->
    case al_db:query("UPDATE operator_attestations SET revoked_at = now() WHERE statement_sha = $1 AND participant_id = $2::text::uuid "
                     "AND revoked_at IS NULL RETURNING statement_sha", [Sha, Participant]) of
        {ok, [_]} ->
            case al_keyd:call(#{op => feed, key => list_to_binary(key()), valid_for => 900,
                                add => [#{subject => Sha, kind => <<"attestation">>, reason => <<"ended">>}]}) of
                {ok, #{<<"feed">> := F}} -> send(F), {ok, 200, #{revoked => Sha}};
                {error, E} -> {error, 503, <<"issuer_unavailable">>, iolist_to_binary(io_lib:format("~p", [E]))}
            end;
        _ -> {error, 404, <<"not_found">>, <<"no such attestation of yours, or already revoked">>}
    end.

%% The feed, re-signed fresh and sent to every mirror configured (any of them may be down).
publish() ->
    case al_keyd:call(#{op => feed, key => list_to_binary(key()), add => [], valid_for => 900}) of
        {ok, #{<<"feed">> := F}} -> send(F);
        E -> logger:warning("ledger: attestation feed not refreshed: ~p", [E]), E
    end.
send(Feed) ->
    {ok, #{<<"id">> := <<"did:fvllmp:", H/binary>>}} = issuer(),
    Body = json:encode(Feed),
    [spawn(fun() -> httpc:request(put, {M ++ "/feeds/" ++ binary_to_list(H), [], "application/json", Body}, [{timeout, 10000}], []) end)
     || M <- mirrors()],
    ok.

%% Every 5 minutes, so privileged checks (15 minutes) always find a fresh feed.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) -> erlang:send_after(2000, self(), publish), {ok, #{}}.
handle_info(publish, S) ->
    _ = catch publish(),
    erlang:send_after(?EVERY_MS, self(), publish),
    {noreply, S}.
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

b64(Hex) -> base64:encode(binary:decode_hex(Hex)).
hex(B) -> binary:encode_hex(B, lowercase).
iso(T) -> list_to_binary(calendar:system_time_to_rfc3339(T, [{unit, second}, {offset, "Z"}])).
ts(null) -> null;
ts({{Y, Mo, D}, {H, Mi, S}}) -> iso(calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, trunc(S)}}) - 62167219200).
