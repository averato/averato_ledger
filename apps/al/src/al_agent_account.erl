%%%-------------------------------------------------------------------
%%% @doc A person opens an AVER account for their own agent, whose chain key the
%%% agent holds (Messenger protocol 2.3 §9.3). The Ledger never has the key:
%%%   challenge: a text naming the owner and the agent, valid 10 minutes;
%%%   open:      the agent's account (ak_), its Ed25519 signature on that text's
%%%              UTF-8 bytes (hex), checked by the gateway, then the account is
%%%              allowed, funded for gas, linked to the owner (limits 0 until the
%%%              owner sets them) and recorded as the owner's agent.
%%% Each later step (MarketEscrow, transfers) is prepared here and signed by the
%%% agent: the operation gives `sign_bytes` (network_id || BLAKE2b-256(tx)) and `tx`.
%%% @end
%%%-------------------------------------------------------------------
-module(al_agent_account).
-export([challenge/2, open/3]).

-define(VALID_S, 600).

challenge(OwnerId, B) ->
    Name = maps:get(<<"name">>, B, null),
    case {al_participant:find(OwnerId), is_binary(Name) andalso byte_size(Name) >= 1 andalso byte_size(Name) =< 80} of
        {{ok, #{type := <<"person">>}}, true} ->
            Nonce = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
            Until = erlang:system_time(second) + ?VALID_S,
            Msg = iolist_to_binary(["Averato Ledger: open an AVER account for an agent of ", OwnerId, ", named \"", Name, "\".\n",
                                    "The account's key is the agent's own; the Ledger never holds it.\n",
                                    "Nonce: ", Nonce, "\nValid until: ", calendar:system_time_to_rfc3339(Until, [{offset, "Z"}])]),
            {ok, 1} = al_db:query("INSERT INTO agent_account_challenges (nonce, owner_id, name, message, expires_at) "
                                  "VALUES ($1, $2::text::uuid, $3, $4, to_timestamp($5))", [Nonce, OwnerId, Name, Msg, Until]),
            {ok, 201, #{nonce => Nonce, message => Msg, sign_bytes => binary:encode_hex(Msg, lowercase)}};
        {{ok, _}, _} -> {error, 400, <<"bad_request">>, <<"a person's own agent, with a name (1-80 characters)">>};
        {none, _} -> {error, 404, <<"participant_not_found">>, <<>>}
    end.

open(OwnerId, B, Caller) ->
    Nonce = maps:get(<<"nonce">>, B, null), A = maps:get(<<"account">>, B, null), Sig = maps:get(<<"signature">>, B, null),
    Valid = is_binary(Nonce) andalso is_binary(A) andalso re:run(A, "^ak_[1-9A-HJ-NP-Za-km-z]{30,60}$") =/= nomatch
            andalso is_binary(Sig) andalso re:run(Sig, "^[0-9a-f]{128}$") =/= nomatch,
    case Valid andalso al_db:query("UPDATE agent_account_challenges SET used_at = now() WHERE nonce = $1 AND owner_id = $2::text::uuid "
                                   "AND used_at IS NULL AND expires_at > now() RETURNING name, message", [Nonce, OwnerId]) of
        false -> {error, 400, <<"bad_request">>, <<"nonce, account (ak_), signature (128 hex characters)">>};
        {ok, [{Name, Msg}]} ->
            {ok, Owner} = al_participant:find(OwnerId),
            case al_participant:by_account(A) of
                {ok, _} -> {error, 409, <<"account_taken">>, <<"this account is already a participant">>};
                _ -> al_participant:create_own_agent(Owner, #{account => A, text => Msg, signature => Sig, name => Name}, Caller)
            end;
        {ok, []} -> {error, 409, <<"challenge_used_or_expired">>, <<"ask for a new text">>}
    end.
