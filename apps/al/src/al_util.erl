-module(al_util).
-export([ts/1, json/2, problem/3, body/1, money/1, dec/1, cents/1, uuid/0, qs/2, int_qs/3]).

ts(null) -> null;
ts({{Y, Mo, D}, {H, Mi, S}}) ->
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0BZ", [Y, Mo, D, H, Mi, trunc(S)]));
ts({Y, Mo, D}) ->
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, Mo, D])).

json(Status, Body) -> {json, Status, #{}, Body}.

%% RFC 9457 problem details, with a machine-readable `code' (docs/AVERATO_LEDGER_SPEC.md §10, §11).
problem(Status, Code, Detail) ->
    {status, Status, #{<<"content-type">> => <<"application/problem+json">>},
     jsx:encode(#{type => <<"https://averato.com/problems/ledger/", (code(Code))/binary>>,
                  title => title(Status), status => Status, code => code(Code), detail => Detail})}.

%% Codes are atoms here, binaries from the gateway (a contract's own code).
code(C) when is_atom(C) -> atom_to_binary(C);
code(C) when is_binary(C) -> C.

title(400) -> <<"Bad request">>;
title(403) -> <<"Forbidden">>;
title(404) -> <<"Not found">>;
title(409) -> <<"Conflict">>;
title(422) -> <<"Unprocessable">>;
title(502) -> <<"Bad gateway">>;
title(503) -> <<"Unavailable">>;
title(_) -> <<"Error">>.

body(Req) -> maps:get(json, Req, #{}).

%% Decimal text with two places, from a decimal binary (as the DB returns it).
money(null) -> null;
money(B) when is_binary(B) ->
    C = cents(B), iolist_to_binary(io_lib:format("~s~B.~2..0B", [case C < 0 of true -> "-"; false -> "" end,
                                                                abs(C) div 100, abs(C) rem 100])).

%% A decimal given by a caller (number or text) as validated text, or error.
dec(N) when is_integer(N) -> {ok, integer_to_binary(N)};
dec(F) when is_float(F) -> {ok, float_to_binary(F, [{decimals, 6}, compact])};
dec(B) when is_binary(B) ->
    case re:run(B, "^\\d{1,12}(\\.\\d{1,6})?$") of
        {match, _} -> {ok, B};
        nomatch -> error
    end;
dec(_) -> error.

%% "12.5" -> 1250 (rounded half up on the third decimal).
cents(B) when is_binary(B) ->
    case binary:split(B, <<".">>) of
        [I] -> binary_to_integer(I) * 100;
        [I, F] ->
            Sign = case I of <<"-", _/binary>> -> -1; _ -> 1 end,
            F3 = binary:part(<<F/binary, "000">>, 0, 3),
            <<Two:2/binary, Third:1/binary>> = F3,
            Sign * (abs(binary_to_integer(I)) * 100 + binary_to_integer(Two)
                    + case Third >= <<"5">> of true -> 1; false -> 0 end)
    end.

uuid() ->
    <<A:32, B:16, C:16, D:16, E:48>> = crypto:strong_rand_bytes(16),
    iolist_to_binary(io_lib:format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
                                   [A, B, C band 16#fff, (D band 16#3fff) bor 16#8000, E])).

qs(Req, K) -> proplists:get_value(K, cowboy_req:parse_qs(Req)).

int_qs(Req, K, Default) ->
    case catch binary_to_integer(qs(Req, K)) of
        N when is_integer(N) -> N;
        _ -> Default
    end.
