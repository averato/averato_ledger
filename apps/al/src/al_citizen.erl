%%%-------------------------------------------------------------------
%%% @doc Citizens sign in with their own wallet (docs/AVERATO_TRANSACTIONS_
%%% INTERFACE.md §3, D23-D24). A person's AVER account is bound to its
%%% Ethereum wallet; the same wallet opens the person's view, with no
%%% password account:
%%%   1. `challenge': a one-time Sign-In with Ethereum (EIP-4361) text for
%%%      the wallet's address, valid 10 minutes;
%%%   2. `session': the wallet's signature of that text, checked (aver-gateway
%%%      recovers the signer), the text used once, and a session token for
%%%      that one person (role `citizen', 8 hours), signed like the platform's
%%%      other tokens.
%%% The session sees and acts only for its own participant (al_api).
%%%
%%% A platform service (GeoGame) opens a person's account the same way
%%% (`link_challenge', `link'): the text names the person and the service,
%%% the person signs it with the wallet, and only then is the account
%%% opened, bound to that wallet. No service can bind a wallet that is not
%%% the person's own.
%%% @end
%%%-------------------------------------------------------------------
-module(al_citizen).

-export([verify_own/3, challenge/1, session/1, link_challenge/2, link/2]).

-define(VALID_S, 600).
-define(SESSION_S, 8 * 3600).

challenge(B) ->
    case address(maps:get(<<"eth_address">>, B, null)) of
        error -> {error, 400, <<"bad_address">>, <<"eth_address: the wallet's 0x address">>};
        Addr ->
            case person(Addr) of
                none -> {error, 404, <<"not_a_citizen">>, <<"no AVER account is bound to this wallet">>};
                {ok, _} ->
                    Nonce = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
                    Now = erlang:system_time(second),
                    Origin = application:get_env(al, citizen_origin, <<"https://city.averato.com">>),
                    Host = hd(tl(binary:split(Origin, <<"://">>))),
                    Msg = iolist_to_binary([Host, " wants you to sign in with your Ethereum account:\n", Addr, "\n\n",
                                            "Sign in to Averato AVER to see your account. This signature costs nothing and moves nothing.\n\n",
                                            "URI: ", Origin, "/aver\nVersion: 1\nChain ID: 1\nNonce: ", Nonce, "\n",
                                            "Issued At: ", iso(Now), "\nExpiration Time: ", iso(Now + ?VALID_S)]),
                    {ok, 1} = al_db:query("INSERT INTO citizen_challenges (nonce, eth_address, message, expires_at) "
                                          "VALUES ($1, $2, $3, to_timestamp($4))", [Nonce, Addr, Msg, Now + ?VALID_S]),
                    {ok, 200, #{nonce => Nonce, message => Msg, expires_at => iso(Now + ?VALID_S)}}
            end
    end.

session(B) ->
    Nonce = maps:get(<<"nonce">>, B, null), Sig = maps:get(<<"signature">>, B, null),
    case is_binary(Nonce) andalso al_db:query("UPDATE citizen_challenges SET used_at = now() WHERE nonce = $1 AND used_at IS NULL "
                                             "AND purpose = 'sign_in' AND expires_at > now() RETURNING eth_address, message", [Nonce]) of
        {ok, [{Addr, Msg}]} ->
            case al_gateway:post("/v1/eth-signer", #{message => Msg, signature => Sig}) of
                {ok, #{<<"address">> := Signer}} ->
                    case string:lowercase(Signer) =:= string:lowercase(Addr) andalso person(Addr) of
                        {ok, #{participant_id := Id} = P} ->
                            Exp = erlang:system_time(second) + ?SESSION_S,
                            {ok, 200, #{token => token(Id, Exp), expires_at => iso(Exp), participant => P}};
                        _ -> {error, 401, <<"not_your_wallet">>, <<"the text was not signed by this account's wallet">>}
                    end;
                {error, _, Code, D} -> {error, 400, Code, D}
            end;
        _ -> {error, 401, <<"challenge_invalid">>, <<"unknown, used or expired sign-in text; ask for a new one">>}
    end.

%% A service asks for the text a person signs to open their AVER account:
%% eth_address, display_name (the full name, D25), external_id (the
%% service's id of the person), origin (the site the person is on, so the
%% wallet shows the right domain).
link_challenge(B, Caller) ->
    Name = case maps:get(<<"display_name">>, B, null) of
        N when is_binary(N) -> case string:trim(N) of T when byte_size(T) >= 3, byte_size(T) =< 120 -> T; _ -> null end;
        _ -> null
    end,
    Ext = maps:get(<<"external_id">>, B, null),
    Origin = maps:get(<<"origin">>, B, null),
    case {address(maps:get(<<"eth_address">>, B, null)), Name, is_binary(Ext) andalso byte_size(Ext) =< 200, origin(Origin)} of
        {error, _, _, _} -> {error, 400, <<"bad_address">>, <<"eth_address: the wallet's 0x address">>};
        {_, null, _, _} -> {error, 400, <<"name_required">>, <<"display_name: the person's full name">>};
        {_, _, false, _} -> {error, 400, <<"external_id_required">>, <<"external_id: the service's id of the person">>};
        {_, _, _, error} -> {error, 400, <<"bad_origin">>, <<"origin: the https site the person is on">>};
        {Addr, Name, true, Host} ->
            Nonce = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
            Now = erlang:system_time(second),
            Service = case Caller of <<"service:", S/binary>> -> S; _ -> Caller end,
            Msg = iolist_to_binary([Host, " wants you to sign in with your Ethereum account:\n", Addr, "\n\n",
                                    "Open my Averato AVER account in the name of ", Name, ", bound to this wallet, for ", Service,
                                    ". This signature costs nothing and moves nothing.\n\n",
                                    "URI: ", Origin, "\nVersion: 1\nChain ID: 1\nNonce: ", Nonce, "\n",
                                    "Issued At: ", iso(Now), "\nExpiration Time: ", iso(Now + ?VALID_S)]),
            {ok, 1} = al_db:query("INSERT INTO citizen_challenges (nonce, eth_address, message, expires_at, purpose, display_name, "
                                  "external_id, requested_by) VALUES ($1, $2, $3, to_timestamp($4), 'link', $5, $6, $7)",
                                  [Nonce, Addr, Msg, Now + ?VALID_S, Name, Ext, Caller]),
            {ok, 200, #{nonce => Nonce, message => Msg, expires_at => iso(Now + ?VALID_S)}}
    end.

%% The person's signature of that text: the account is opened (or, if this
%% wallet already has one, that account is returned, under its own name).
link(B, Caller) ->
    Nonce = maps:get(<<"nonce">>, B, null), Sig = maps:get(<<"signature">>, B, null),
    case is_binary(Nonce) andalso al_db:query("UPDATE citizen_challenges SET used_at = now() WHERE nonce = $1 AND used_at IS NULL "
                                             "AND purpose = 'link' AND requested_by = $2 AND expires_at > now() "
                                             "RETURNING eth_address, message, display_name, external_id", [Nonce, Caller]) of
        {ok, [{Addr, Msg, Name, Ext}]} ->
            case al_gateway:post("/v1/eth-signer", #{message => Msg, signature => Sig}) of
                {ok, #{<<"address">> := Signer}} ->
                    case string:lowercase(Signer) =:= string:lowercase(Addr) of
                        false -> {error, 401, <<"not_your_wallet">>, <<"the text was not signed by this wallet">>};
                        true ->
                            case {person(Addr), al_recovery:pending_for(Addr)} of
                                {{ok, P}, _} -> {ok, 200, P};
                                %% a wallet being recovered onto an existing account: it gets that account, not a new one
                                {none, {pending, R}} -> {error, 409, <<"recovery_pending">>,
                                                         <<"this wallet is taking over an account being recovered (", R/binary, "); sign in when it finishes">>};
                                {none, none} -> al_participant:create(#{<<"type">> => <<"person">>, <<"eth_address">> => Addr,
                                                                <<"display_name">> => Name, <<"external_id">> => Ext}, Caller)
                            end
                    end;
                {error, _, Code, D} -> {error, 400, Code, D}
            end;
        _ -> {error, 401, <<"challenge_invalid">>, <<"unknown, used or expired text; ask for a new one">>}
    end.

%% The site's host (with its port), for the text's first line: https, or
%% http on this machine (development).
origin(O) when is_binary(O) ->
    case uri_string:parse(O) of
        #{scheme := S, host := H, path := P} = U when P =:= <<>>; P =:= <<"/">> ->
            Host = case U of #{port := Port} -> <<H/binary, ":", (integer_to_binary(Port))/binary>>; _ -> H end,
            case {S, H} of
                {<<"https">>, _} when H =/= <<>> -> Host;
                {<<"http">>, L} when L =:= <<"localhost">>; L =:= <<"127.0.0.1">> -> Host;
                _ -> error
            end;
        _ -> error
    end;
origin(_) -> error.

%% A person bound to this wallet (case-insensitive).
person(Addr) ->
    case al_db:query("SELECT participant_id::text FROM participants WHERE type = 'person' AND lower(eth_address) = lower($1) "
                     "AND state = 'active' ORDER BY created_at LIMIT 1", [Addr]) of
        {ok, [{Id}]} -> al_participant:find(Id);
        {ok, []} -> none
    end.

address(A) when is_binary(A) ->
    case re:run(A, "^0x[0-9a-fA-F]{40}$") of
        {match, _} -> A;
        nomatch -> error
    end;
address(_) -> error.

%% Signed like the platform's tokens (HS256, the shared secret); the
%% `citizen' role and the participant it may see.
%% Did this person's current wallet sign this text? For services that keep a person's signed statement (the
%% Investment Platform's mandates): asked with the person's own session, so it answers only about them.
verify_own(Id, Msg, Sig) when is_binary(Msg), is_binary(Sig), byte_size(Msg) =< 4096 ->
    case al_participant:find(Id) of
        {ok, #{eth_address := Eth}} when is_binary(Eth) ->
            case al_gateway:post("/v1/eth-signer", #{message => Msg, signature => Sig}) of
                {ok, #{<<"address">> := Signer}} ->
                    {ok, 200, #{valid => string:lowercase(Signer) =:= string:lowercase(Eth), eth_address => Eth}};
                {error, _, _, _} -> {ok, 200, #{valid => false, eth_address => Eth}}
            end;
        _ -> {error, 404, <<"no_wallet">>, <<"this account has no wallet">>}
    end;
verify_own(_, _, _) -> {error, 400, <<"bad_request">>, <<"message (at most 4096 bytes) and signature are needed">>}.

token(Id, Exp) ->
    Claims = #{<<"sub">> => <<"citizen:", Id/binary>>, <<"roles">> => [<<"citizen">>], <<"participant_id">> => Id,
               <<"iat">> => erlang:system_time(second), <<"exp">> => Exp},
    {_, S} = jose_jwt:sign(jose_jwk:from_oct(application:get_env(al, jwt_secret, <<>>)), #{<<"alg">> => <<"HS256">>},
                           jose_jwt:from_map(Claims)),
    {_, T} = jose_jws:compact(S),
    T.

iso(S) -> list_to_binary(calendar:system_time_to_rfc3339(S, [{offset, "Z"}])).
