%%%-------------------------------------------------------------------
%%% @doc aver-gateway, the Ledger's only way to Averato Chain (gateway/,
%%% docs/AVERATO_LEDGER_SPEC.md §4.4, §5, §6). JSON over HTTP with the
%%% gateway's bearer token. Amounts travel as decimal strings of µAVER.
%%% Returns {ok, Map} | {error, Status, Code, Detail}; a contract's refusal
%%% is a 422 with the contract's own code (e.g. <<"OVER_DEBT">>).
%%% @end
%%%-------------------------------------------------------------------
-module(al_gateway).

-export([get/1, post/2]).

get(Path) -> request(get, Path, undefined).

post(Path, Body) -> request(post, Path, Body).

request(Method, Path, Body) ->
    Url = application:get_env(al, gateway_url, "http://127.0.0.1:8140") ++ Path,
    H = [{"authorization", "Bearer " ++ binary_to_list(application:get_env(al, gateway_token, <<>>))}],
    Req = case Method of
        get -> {Url, H};
        post -> {Url, H, "application/json", jsx:encode(Body)}
    end,
    %% Company operations wait for the chain (up to ~90 s) once signed.
    case httpc:request(Method, Req, [{timeout, 120000}, {connect_timeout, 3000}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Resp}} -> {ok, jsx:decode(Resp, [return_maps])};
        {ok, {{_, S, _}, _, Resp}} ->
            case catch jsx:decode(Resp, [return_maps]) of
                #{<<"code">> := C} = P -> {error, S, C, maps:get(<<"detail">>, P, <<>>)};
                _ -> {error, S, <<"GATEWAY_ERROR">>, <<"unexpected answer from the gateway">>}
            end;
        {error, R} -> {error, 503, <<"CHAIN_UNAVAILABLE">>, iolist_to_binary(io_lib:format("~p", [R]))}
    end.
