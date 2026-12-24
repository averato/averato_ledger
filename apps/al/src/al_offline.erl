%%% Offline payments (averato_payment_rings docs/OFFLINE_PAYMENTS.md v0.2; findings F-28, F-30; owner's approval
%%% 16 Dec 2026): a person or company sets AVER aside in its offline purse while online; offline, its phone signs payment
%%% notes with its own wallet and hands them over as QR codes; back online, anyone redeems a note, once, never beyond the
%%% purse. The owner takes the purse back after the notice period (3 days). No fee, no interest.
-module(al_offline).
-export([open/3, fund/3, release_request/3, release/3, view/1, redeem/2, redeemed/3]).

%% The owner opens its purse naming the wallet that signs its notes (its own; its own signed transaction).
open(#{eth_address := Eth} = P, _B, Caller) when is_binary(Eth) ->
    al_operation:start(purse_open, P, undefined, null, null, Caller,
                       fun(_) -> #{action => purse_open, from => acct(P), eth => Eth} end, fun(_, _) -> ok end);
open(_, _, _) -> {error, 400, <<"no_wallet">>, <<"an offline purse belongs to a person or company that signs with its own wallet">>}.

fund(P, B, Caller) ->
    with_amount(B, fun(X) ->
        al_operation:start(purse_fund, P, undefined, X, null, Caller,
                           fun(Op) -> #{action => purse_fund, from => acct(P), amount => integer_to_binary(X), ref => Op} end,
                           fun(_, _) -> ok end)
    end).

release_request(P, B, Caller) ->
    with_amount(B, fun(X) ->
        al_operation:start(purse_release_request, P, undefined, X, null, Caller,
                           fun(_) -> #{action => purse_release_request, from => acct(P), amount => integer_to_binary(X)} end,
                           fun(_, _) -> ok end)
    end).

release(P, _B, Caller) ->
    al_operation:start(purse_release, P, undefined, null, null, Caller,
                       fun(_) -> #{action => purse_release, from => acct(P)} end, fun(_, _) -> ok end).

%% Which of the owner's own notes ({device, seq}, up to 200) the chain has already redeemed, by anyone; the phone drops
%% those from "handed out, not yet redeemed". The chain is asked, not our records: a note may be redeemed straight on it.
redeemed(P, B, _Caller) ->
    case maps:get(<<"notes">>, B, null) of
        Notes when is_list(Notes), length(Notes) =< 200 ->
            case al_gateway:post("/v1/offline/redeemed", #{owner => acct(P), notes => Notes}) of
                {ok, M} -> {ok, 200, M};
                {error, S, C, D} -> {error, S, C, D}
            end;
        _ -> {error, 400, <<"bad_notes">>, <<"notes: a list of up to 200 {device, seq}">>}
    end.

%% The owner's purse and the dated statement its phone carries offline.
view(#{account := A}) ->
    case al_gateway:get("/v1/offline/purses/" ++ binary_to_list(A)) of
        {ok, M} -> {ok, 200, M};
        {error, 404, _, _} -> {error, 404, <<"no_purse">>, <<"no offline purse is open for this account">>};
        {error, S, C, D} -> {error, S, C, D}
    end.

%% A note redeemed: whoever holds it submits it (the payee, usually); recorded and journaled like any operation.
redeem(B, Caller) ->
    Fields = [<<"owner">>, <<"device">>, <<"seq">>, <<"payee">>, <<"amount">>, <<"issued_at">>, <<"signature">>],
    case lists:all(fun(K) -> maps:is_key(K, B) end, Fields) of
        false -> {error, 400, <<"bad_note">>, <<"owner, device, seq, payee, amount, issued_at and signature are needed">>};
        true ->
            case bad_field(B) of
                none -> redeem_note(B, Fields, Caller);
                {K, What} -> {error, 400, <<"bad_note">>, iolist_to_binary([K, " must be ", What])}
            end
    end.

%% A note's fields as the signed text has them: whole numbers in decimal (issued_at in milliseconds since 1970).
bad_field(B) ->
    Checks = [{<<"seq">>, fun(V) -> pos(V) end, <<"a whole number from 1">>},
              {<<"amount">>, fun(V) -> pos(V) end, <<"a whole number of µAVER from 1">>},
              {<<"issued_at">>, fun(V) -> nonneg(V) end, <<"a whole number of milliseconds since 1970 (as signed in the note)">>},
              {<<"device">>, fun(V) -> is_binary(V) andalso byte_size(V) > 0 andalso byte_size(V) =< 64 andalso
                                          binary:match(V, <<"|">>) =:= nomatch end, <<"1 to 64 characters, without |">>},
              {<<"owner">>, fun(V) -> is_ak(V) end, <<"an ak_ account">>},
              {<<"payee">>, fun(V) -> is_ak(V) end, <<"an ak_ account">>},
              {<<"signature">>, fun(V) -> is_binary(V) end, <<"the wallet's signature, hex">>}],
    case [{K, W} || {K, F, W} <- Checks, not F(maps:get(K, B))] of
        [] -> none;
        [First | _] -> First
    end.
pos(V) -> case int(V) of N when is_integer(N) -> N >= 1; _ -> false end.
nonneg(V) -> case int(V) of N when is_integer(N) -> N >= 0; _ -> false end.
int(N) when is_integer(N) -> N;
int(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N) -> N; _ -> null end;
int(_) -> null.
is_ak(<<"ak_", _/binary>>) -> true;
is_ak(_) -> false.

redeem_note(B, Fields, Caller) ->
            Note = maps:with(Fields, B),
            case al_gateway:post("/v1/offline/redeem", Note) of
                {ok, Outcome} ->
                    Payee = case al_participant:by_account(maps:get(<<"payee">>, B)) of {ok, #{participant_id := Id}} -> Id; none -> null end,
                    Op = al_util:uuid(),
                    {ok, 1} = al_db:query("INSERT INTO operations (operation_id, kind, participant_id, amount, purpose, state, caller) "
                                          "VALUES ($1::text::uuid, 'offline_redeem', $2::text::uuid, $3, $4, 'submitted', $5)",
                                          [Op, Payee, amount(maps:get(<<"amount">>, B)),
                                           iolist_to_binary(["offline note ", maps:get(<<"device">>, B), " #", to_bin(maps:get(<<"seq">>, B))]), Caller]),
                    al_operation:outcome(Op, Outcome),
                    {ok, 200, al_operation:view(Op)};
                {error, S, C, D} -> {error, S, C, D}
            end.

with_amount(B, Fun) ->
    case amount(maps:get(<<"amount">>, B, null)) of
        null -> {error, 400, <<"bad_amount">>, <<"amount is a positive integer of µAVER">>};
        X -> Fun(X)
    end.

amount(N) when is_integer(N), N > 0 -> N;
amount(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N > 0 -> N; _ -> null end;
amount(_) -> null.
to_bin(N) when is_integer(N) -> integer_to_binary(N);
to_bin(B) when is_binary(B) -> B.
acct(#{account := A}) -> A.
