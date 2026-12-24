%%%-------------------------------------------------------------------
%%% @doc Idempotency (docs/AVERATO_LEDGER_SPEC.md §10, §11): every POST carries an Idempotency-Key; the
%%% first response for (caller, key) is stored and returned again for the
%%% same body; a different body with the same key is a conflict. Server
%%% errors (5xx) are not stored, so they can be retried.
%%% @end
%%%-------------------------------------------------------------------
-module(al_idem).
-export([wrap/2]).

wrap(#{auth_data := C} = Req, Fun) ->
    case cowboy_req:header(<<"idempotency-key">>, Req) of
        undefined -> al_util:problem(400, idempotency_key_required, <<"Idempotency-Key header is required">>);
        Key when byte_size(Key) > 200 -> al_util:problem(400, idempotency_key_too_long, <<"at most 200 characters">>);
        Key ->
            Caller = al_auth:caller(C),
            Hash = binary:encode_hex(crypto:hash(sha256, [cowboy_req:path(Req), 0,
                                                          jsx:encode(al_util:body(Req))]), lowercase),
            case al_db:query("SELECT body_hash, status, response::text FROM idempotency WHERE caller = $1 AND key = $2",
                             [Caller, Key]) of
                {ok, [{Hash, Status, Resp}]} -> {json, Status, #{<<"idempotent-replay">> => <<"true">>},
                                                 jsx:decode(Resp, [return_maps])};
                {ok, [{_, _, _}]} -> al_util:problem(409, idempotency_conflict,
                                                     <<"this Idempotency-Key was used with a different request">>);
                {ok, []} ->
                    Res = Fun(),
                    case Res of
                        {json, Status, _, Body} when Status < 500 ->
                            {ok, _} = al_db:query("INSERT INTO idempotency (caller, key, body_hash, status, response) "
                                                  "VALUES ($1, $2, $3, $4, $5::text::jsonb) ON CONFLICT DO NOTHING",
                                                  [Caller, Key, Hash, Status, jsx:encode(Body)]);
                        _ -> ok
                    end,
                    Res
            end
    end.
