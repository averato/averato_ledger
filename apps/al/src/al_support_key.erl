%%%-------------------------------------------------------------------
%%% @doc Support keys (owner, 20 Dec 2026): the dedicated eAgent that answers support cases holds one. A key (avs_…)
%%% reaches only the support queue and the support events (webhook or feed), acts as support.agent, and marks its
%%% replies as an AI's. Created and revoked by a platform admin; shown once, kept as a hash.
%%% @end
%%%-------------------------------------------------------------------
-module(al_support_key).
-export([create/2, list/0, revoke/2, verify/1]).

create(B, Caller) ->
    case maps:get(<<"label">>, B, null) of
        L when is_binary(L), byte_size(L) >= 1, byte_size(L) =< 80 ->
            Key = <<"avs_", (binary:encode_hex(crypto:strong_rand_bytes(24), lowercase))/binary>>,
            Id = al_util:uuid(),
            {ok, 1} = al_db:query("INSERT INTO support_keys (key_id, label, key_hash, hint, created_by) VALUES ($1::text::uuid, $2, $3, $4, $5)",
                                  [Id, L, hash(Key), binary:part(Key, 0, 10), Caller]),
            {ok, 201, #{key_id => Id, key => Key, label => L, note => <<"the key is shown once; give it to the support eAgent only">>}};
        _ -> {error, 400, <<"bad_label">>, <<"label: 1 to 80 characters, e.g. \"Support eAgent\"">>}
    end.

list() ->
    {ok, Rows} = al_db:query("SELECT key_id::text, label, hint, created_by, created_at, last_used_at, revoked_at FROM support_keys ORDER BY created_at DESC", []),
    {ok, 200, #{keys => [#{key_id => Id, label => L, hint => <<H/binary, "…"/utf8>>, created_by => By, created_at => al_util:ts(At),
                           last_used_at => al_util:ts(U), revoked_at => al_util:ts(R)} || {Id, L, H, By, At, U, R} <- Rows]}}.

revoke(Id, Caller) ->
    case al_db:query("UPDATE support_keys SET revoked_at = now(), revoked_by = $2 WHERE key_id = $1::text::uuid AND revoked_at IS NULL", [Id, Caller]) of
        {ok, 1} -> {ok, 200, #{key_id => Id, revoked => true}};
        _ -> {error, 404, <<"no_key">>, <<"no such active key">>}
    end.

verify(<<"avs_", _/binary>> = Key) ->
    case catch al_db:query("UPDATE support_keys SET last_used_at = now() WHERE key_hash = $1 AND revoked_at IS NULL RETURNING key_id::text", [hash(Key)]) of
        {ok, [{Id}]} -> {ok, #{<<"sub">> => <<"support-key:", Id/binary>>, <<"roles">> => [<<"support.agent">>], <<"support_ai">> => true}};
        _ -> {error, invalid_key}
    end;
verify(_) -> {error, invalid_key}.

hash(Key) -> binary:encode_hex(crypto:hash(sha256, Key), lowercase).
