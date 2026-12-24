%%%-------------------------------------------------------------------
%%% @doc Merchant keys (P-9): a company's website or point of sale asks for payments to one of its payees without a
%%% person's login. A key (avk_…) may only create payment requests to that payee, read and cancel them, and subscribe
%%% to their webhook; it never moves money (refunds stay with the company's own people). Created and revoked by the
%%% company's owner or operator; shown once, kept as a hash.
%%% @end
%%%-------------------------------------------------------------------
-module(al_merchant_key).
-export([create/2, list/1, revoke/3, verify/1]).

create(#{participant_id := Payee, merchant_id := M}, B) when M =/= null ->
    case maps:get(<<"label">>, B, null) of
        L when is_binary(L), byte_size(L) >= 1, byte_size(L) =< 80 ->
            Key = <<"avk_", (binary:encode_hex(crypto:strong_rand_bytes(24), lowercase))/binary>>,
            Id = al_util:uuid(),
            {ok, 1} = al_db:query("INSERT INTO merchant_keys (key_id, payee_id, merchant_id, label, key_hash, hint, created_by) "
                                  "VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, $4, $5, $6, $7)",
                                  [Id, Payee, M, L, hash(Key), binary:part(Key, 0, 10), maps:get(caller, B)]),
            {ok, 201, #{key_id => Id, key => Key, label => L, payee_id => Payee,
                        note => <<"the key is shown once; keep it on the shop's server or point of sale only">>}};
        _ -> {error, 400, <<"bad_label">>, <<"label: 1 to 80 characters, e.g. \"Web shop\" or \"Till 1\"">>}
    end;
create(_, _) -> {error, 400, <<"not_a_company">>, <<"merchant keys are for a company's payee">>}.

list(#{participant_id := Payee}) ->
    {ok, Rows} = al_db:query("SELECT key_id::text, label, hint, created_by, created_at, last_used_at, revoked_at FROM merchant_keys "
                             "WHERE payee_id = $1::text::uuid ORDER BY created_at DESC", [Payee]),
    {ok, 200, #{keys => [#{key_id => Id, label => L, hint => <<H/binary, "…"/utf8>>, created_by => By, created_at => al_util:ts(At),
                           last_used_at => al_util:ts(U), revoked_at => al_util:ts(R)} || {Id, L, H, By, At, U, R} <- Rows]}}.

revoke(#{participant_id := Payee}, KeyId, Caller) ->
    case al_db:query("UPDATE merchant_keys SET revoked_at = now(), revoked_by = $3 WHERE key_id = $1::text::uuid "
                     "AND payee_id = $2::text::uuid AND revoked_at IS NULL", [KeyId, Payee, Caller]) of
        {ok, 1} -> {ok, 200, #{key_id => KeyId, revoked => true}};
        _ -> {error, 404, <<"no_key">>, <<"no such active key">>}
    end.

%% A presented key: the caller it stands for, as claims (roles merchant.checkout, the payee it serves).
verify(<<"avk_", _/binary>> = Key) ->
    case catch al_db:query("UPDATE merchant_keys SET last_used_at = now() WHERE key_hash = $1 AND revoked_at IS NULL "
                           "RETURNING key_id::text, payee_id::text, merchant_id::text", [hash(Key)]) of
        {ok, [{Id, Payee, M}]} -> {ok, #{<<"sub">> => <<"merchant-key:", Id/binary>>, <<"roles">> => [<<"merchant.checkout">>],
                                              <<"checkout_payee">> => Payee, <<"checkout_merchant">> => M}};
        _ -> {error, invalid_key}
    end;
verify(_) -> {error, invalid_key}.

hash(Key) -> binary:encode_hex(crypto:hash(sha256, Key), lowercase).
