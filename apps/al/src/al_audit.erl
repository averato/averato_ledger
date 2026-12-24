%%%-------------------------------------------------------------------
%%% @doc The audit log (spec §13): append-only, each row carries the hash of
%%% the previous one, so a changed or removed row breaks the chain
%%% (`verify/0'). Written inside the caller's transaction (Q).
%%% @end
%%%-------------------------------------------------------------------
-module(al_audit).

-export([log/6, verify/0]).

log(Q, Actor, Action, Subject, Before, After) ->
    %% One writer at a time, so the chain stays linear.
    {ok, _} = Q("SELECT pg_advisory_xact_lock(424242)", []),
    Prev = case Q("SELECT hash FROM audit_log ORDER BY audit_id DESC LIMIT 1", []) of
        {ok, [{H}]} -> H;
        {ok, []} -> <<"genesis">>
    end,
    At = calendar:system_time_to_rfc3339(erlang:system_time(microsecond), [{unit, microsecond}, {offset, "Z"}]),
    Hash = hash(Prev, Actor, Action, Subject, Before, After, list_to_binary(At)),
    {ok, 1} = Q("INSERT INTO audit_log (actor, action, subject, before, after, at, prev_hash, hash) "
                "VALUES ($1, $2, $3, $4::text::jsonb, $5::text::jsonb, $6::text::timestamptz, $7, $8)",
                [Actor, Action, Subject, json(Before), json(After), list_to_binary(At), Prev, Hash]),
    ok.

%% @doc ok | {broken, AuditId}.
verify() ->
    {ok, Rows} = al_db:query("SELECT audit_id, actor, action, subject, before::text, after::text, "
                             "to_char(at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"'), prev_hash, hash "
                             "FROM audit_log ORDER BY audit_id", []),
    check(<<"genesis">>, Rows).

check(_, []) -> ok;
check(Prev, [{Id, Actor, Action, Subject, B, A, At, PrevH, H} | Rest]) ->
    Expected = hash(Prev, Actor, Action, Subject, dec(B), dec(A), At),
    case PrevH =:= Prev andalso H =:= Expected of
        true -> check(H, Rest);
        false -> {broken, Id}
    end.

hash(Prev, Actor, Action, Subject, Before, After, At) ->
    binary:encode_hex(crypto:hash(sha256, [Prev, 0, n(Actor), 0, Action, 0, Subject, 0,
                                           canon(Before), 0, canon(After), 0, At]), lowercase).

n(null) -> <<>>;
n(B) -> B.

json(null) -> null;
json(T) -> jsx:encode(T).

dec(null) -> null;
dec(J) -> jsx:decode(J, [return_maps]).

%% Canonical JSON: keys sorted at every level (jsonb reorders keys).
canon(null) -> <<"null">>;
canon(T) -> jsx:encode(sort(norm(T))).

norm(M) when is_map(M) -> maps:from_list([{to_key(K), norm(V)} || {K, V} <- maps:to_list(M)]);
norm(L) when is_list(L) -> [norm(X) || X <- L];
norm(A) when is_atom(A), A =/= true, A =/= false, A =/= null -> atom_to_binary(A);
norm(X) -> X.

to_key(K) when is_atom(K) -> atom_to_binary(K);
to_key(K) -> K.

sort(M) when is_map(M) -> [{K, sort(V)} || {K, V} <- lists:keysort(1, maps:to_list(M))];
sort(L) when is_list(L) -> [sort(X) || X <- L];
sort(X) -> X.
