%%%-------------------------------------------------------------------
%%% @doc Averato Payments, for AVERi purchases (spec §7b): the investor's
%%% euros are asked for with a payment request straight to the project's
%%% company (kind averi_investment, no payer party), and Payments' event
%%% feed tells when it is paid (al_payments_follower). The Ledger calls
%%% Payments as `service.ledger', with a token it signs with the platform's
%%% shared secret, as the other services do.
%%% Off when `payments_url' is not configured (purchases are then marked
%%% paid by hand, /v1/averi/purchases/{id}/paid).
%%% @end
%%%-------------------------------------------------------------------
-module(al_payments).

-export([enabled/0, create_request/4, create_request/5, cancel_request/1, events/1]).

%% Off when unset or empty (the container's LEDGER_PAYMENTS_URL left blank).
enabled() -> not lists:member(application:get_env(al, payments_url, undefined), [undefined, ""]).

%% {ok, #{request_id, reference, pay_to}} | {error, Status, Code, Detail}
create_request(PurchaseId, PayeeMerchant, EurAmount, ProjectId) ->
    create_request(PurchaseId, PayeeMerchant, EurAmount, <<"averi_investment">>, <<"AVERi for ", ProjectId/binary>>).

%% Kind: averi_investment (to a project's company) | aver_purchase (to a producer).
create_request(SourceRef, PayeeMerchant, EurAmount, Kind, Description) ->
    case request(post, "/v1/payment-requests", #{payee_id => PayeeMerchant, business_unit => <<"ledger">>, kind => Kind,
                                                 income_type => Kind, source_ref => SourceRef, amount => EurAmount,
                                                 invoice => #{description => Description}},
                 SourceRef) of
        {ok, #{<<"request_id">> := Id} = R} ->
            {ok, #{request_id => integer_to_binary(Id), reference => maps:get(<<"reference">>, R, null), pay_to => maps:get(<<"pay_to">>, R, null)}};
        Err -> Err
    end.

cancel_request(RequestId) ->
    request(post, "/v1/payment-requests/" ++ binary_to_list(RequestId) ++ "/cancel", #{}, <<"cancel:", RequestId/binary>>).

events(After) ->
    request(get, "/v1/events?after=" ++ integer_to_list(After) ++ "&limit=100", undefined, undefined).

request(Method, Path, Body, Key) ->
    Url = application:get_env(al, payments_url, "") ++ Path,
    H = [{"authorization", "Bearer " ++ binary_to_list(token())}] ++
        case Key of undefined -> []; _ -> [{"idempotency-key", binary_to_list(Key)}] end,
    Req = case Method of get -> {Url, H}; post -> {Url, H, "application/json", jsx:encode(Body)} end,
    case httpc:request(Method, Req, [{timeout, 15000}, {connect_timeout, 3000}], [{body_format, binary}]) of
        {ok, {{_, S, _}, _, Resp}} when S >= 200, S < 300 -> {ok, jsx:decode(Resp, [return_maps])};
        {ok, {{_, S, _}, _, Resp}} ->
            case catch jsx:decode(Resp, [return_maps]) of
                #{<<"code">> := C} = P -> {error, S, code(C), maps:get(<<"detail">>, P, <<>>)};
                _ -> {error, 502, <<"PAYMENTS_ERROR">>, <<"unexpected answer from Averato Payments">>}
            end;
        {error, R} -> {error, 503, <<"PAYMENTS_UNAVAILABLE">>, iolist_to_binary(io_lib:format("~p", [R]))}
    end.

code(C) when is_binary(C) -> C;
code(C) -> iolist_to_binary(io_lib:format("~p", [C])).

token() ->
    Now = erlang:system_time(second),
    Claims = #{<<"sub">> => <<"service:ledger">>, <<"roles">> => [<<"service.ledger">>], <<"iat">> => Now, <<"exp">> => Now + 300},
    {_, S} = jose_jwt:sign(jose_jwk:from_oct(application:get_env(al, jwt_secret, <<>>)), #{<<"alg">> => <<"HS256">>}, jose_jwt:from_map(Claims)),
    {_, T} = jose_jws:compact(S),
    T.
