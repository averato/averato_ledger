%%%-------------------------------------------------------------------
%%% @doc The key process (averato_pq keyd) over its local socket: the Ledger's
%%% attestation issuer key lives there, never in this VM. One request, one answer.
%%% @end
%%%-------------------------------------------------------------------
-module(al_keyd).
-export([call/1]).

call(Req) ->
    Path = application:get_env(al, keyd_socket, "/run/averato-pq/keyd.sock"),
    case gen_tcp:connect({local, Path}, 0, [binary, {packet, line}, {active, false}, {buffer, 262144}], 5000) of
        {ok, S} ->
            ok = gen_tcp:send(S, [json:encode(Req), $\n]),
            R = read(S, <<>>),
            gen_tcp:close(S),
            case R of
                {ok, Line} -> case json:decode(Line) of #{<<"ok">> := true} = M -> {ok, M}; #{<<"error">> := E} -> {error, E} end;
                E -> E
            end;
        {error, E} -> {error, {keyd_unreachable, E}}
    end.

%% A long line (an ML-DSA signature, a feed) may come in several pieces.
read(S, Acc) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, Data} ->
            All = <<Acc/binary, Data/binary>>,
            case binary:last(All) of $\n -> {ok, All}; _ -> read(S, All) end;
        {error, E} -> {error, {keyd, E}}
    end.
