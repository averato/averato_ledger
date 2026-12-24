%%%-------------------------------------------------------------------
%%% @doc Callers carry a Core-issued JWT (shared HS256 secret), as for the
%%% other platform services (docs/AVERATO_LEDGER_SPEC.md §10):
%%%   * a company user -- `merchant_id' + merchant.owner | operator | viewer;
%%%     acts for its own company's participants;
%%%   * a business-unit service -- a `service.<unit>' role; `service.meters'
%%%     is the meter gateway, the only service that submits readings;
%%%   * a platform admin -- platform.admin.
%%% @end
%%%-------------------------------------------------------------------
-module(al_auth).

-export([platform/1, desk_company/1, checkout_payee/1, is_support/1, merchant_id/1, is_admin/1, is_vclaw/1, citizen/1, service/1, is_owner/1, can_write/1, sub/1, caller/1]).

platform(Req) ->
    case cowboy_req:header(<<"authorization">>, Req) of
        <<"Bearer avs_", Rest/binary>> ->                     % the support eAgent's key (al_support_key)
            case {al_support_key:verify(<<"avs_", Rest/binary>>), support_path(cowboy_req:path(Req))} of
                {{ok, C}, true} -> {true, C};
                {{ok, _}, false} -> deny(not_for_a_support_key);
                {{error, R}, _} -> deny(R)
            end;
        <<"Bearer avk_", Rest/binary>> ->                     % a merchant key (al_merchant_key, P-9)
            case {al_merchant_key:verify(<<"avk_", Rest/binary>>), key_path(cowboy_req:path(Req))} of
                {{ok, C}, true} -> {true, C};
                {{ok, _}, false} -> deny(not_for_a_merchant_key);
                {{error, R}, _} -> deny(R)
            end;
        <<"Bearer ", T/binary>> when T =/= <<>> ->
            case verify(T) of
                {ok, #{<<"desk_company">> := Co} = C} ->           % the energy desk's session (al_desk): its paths only
                    case desk_path(cowboy_req:method(Req), cowboy_req:path(Req), Co) of
                        true -> {true, C};
                        false -> deny(not_for_the_desk)
                    end;
                {ok, C} -> {true, C};
                {error, R} -> deny(R)
            end;
        _ -> deny(missing_token)
    end.

%% The one payee a merchant key serves, or undefined.
checkout_payee(C) -> maps:get(<<"checkout_payee">>, C, undefined).

%% What a merchant key may reach: its payment requests and their webhook, nothing else.
key_path(<<"/v1/payment-requests", _/binary>>) -> true;
key_path(<<"/v1/payment-request-codes/", _/binary>>) -> true;
key_path(<<"/v1/webhook-subscriptions", _/binary>>) -> true;
key_path(_) -> false.

%% What the energy desk's session may reach: its company's energy, customers, meters, balance, history and exports
%% (reading), the company list, and linking a customer to a meter (a trader's step). Nothing that moves AVER.
desk_path(<<"GET">>, <<"/v1/me/participants">>, _) -> true;
desk_path(<<"POST">>, <<"/v1/energy/consumers">>, _) -> true;          % the handler checks the trader is the desk's
desk_path(<<"GET">>, Path, Co) ->
    lists:any(fun(Pre) -> P = <<Pre/binary, Co/binary>>,
                          Path =:= P orelse binary:longest_common_prefix([Path, <<P/binary, "/">>]) =:= byte_size(P) + 1 end,
              [<<"/v1/producers/">>, <<"/v1/traders/">>, <<"/v1/accounts/">>, <<"/v1/participants/">>]);
desk_path(_, _, _) -> false.

%% The company a desk session was opened for, or undefined.
desk_company(C) -> maps:get(<<"desk_company">>, C, undefined).

%% What a support key may reach: the support queue and the support events.
support_path(<<"/v1/support/queue", _/binary>>) -> true;
support_path(<<"/v1/webhook-subscriptions", _/binary>>) -> true;
support_path(<<"/v1/events", _/binary>>) -> true;
support_path(_) -> false.

merchant_id(C) ->
    case maps:get(<<"merchant_id">>, C, null) of
        M when is_binary(M), M =/= <<>> -> M;
        _ -> undefined
    end.

is_admin(C) -> role(<<"platform.admin">>, C).
%% Averato's customer support (al_support): its own role, or a platform admin.
is_support(C) -> is_admin(C) orelse role(<<"support.agent">>, C) orelse support_person(citizen(C)).

%% A person who takes escalated cases from its own Messenger (support_people).
support_person(undefined) -> false;
support_person(P) ->
    case catch al_db:query("SELECT 1 FROM support_people WHERE participant_id = $1::text::uuid", [P]) of
        {ok, [_]} -> true;
        _ -> false
    end.
%% A citizen's session (al_citizen): the one participant it may see, or undefined.
citizen(C) ->
    case role(<<"citizen">>, C) of
        true -> case maps:get(<<"participant_id">>, C, undefined) of P when is_binary(P) -> P; _ -> undefined end;
        false -> undefined
    end.

%% VClaw, keeper of the projects' books of partners (AVERi retirements).
is_vclaw(C) -> role(<<"legal.vclaw">>, C).
is_owner(C) -> role(<<"merchant.owner">>, C).
can_write(C) -> is_admin(C) orelse role(<<"merchant.owner">>, C) orelse role(<<"merchant.operator">>, C).
sub(C) -> maps:get(<<"sub">>, C, null).

%% @doc The service a caller is (`<<"vending">>' for service.vending), or undefined.
service(C) ->
    case [S || <<"service.", S/binary>> <- roles(C)] of
        [S | _] -> S;
        [] -> undefined
    end.

%% @doc Who is calling, for idempotency and the register.
caller(C) ->
    case {service(C), merchant_id(C), is_admin(C)} of
        _ when is_binary(map_get(<<"sub">>, C)), binary_part(map_get(<<"sub">>, C), 0, min(8, byte_size(map_get(<<"sub">>, C)))) =:= <<"citizen:">> ->
            map_get(<<"sub">>, C);
        _ when is_map_key(<<"checkout_payee">>, C); is_map_key(<<"support_ai">>, C) -> map_get(<<"sub">>, C);
        {S, _, _} when S =/= undefined -> <<"service:", S/binary>>;
        {_, M, _} when M =/= undefined -> <<"merchant:", M/binary>>;
        {_, _, true} -> <<"admin:", (to_bin(sub(C)))/binary>>;
        _ ->
            case maps:get(agent_client, C, undefined) of
                Id when is_integer(Id) -> <<"agent:", (integer_to_binary(Id))/binary>>;
                _ -> <<"unknown">>
            end
    end.

roles(C) ->
    case maps:get(<<"roles">>, C, []) of
        L when is_list(L) -> L;
        _ -> []
    end.

role(R, C) -> lists:member(R, roles(C)).

to_bin(null) -> <<"?">>;
to_bin(B) when is_binary(B) -> B.

verify(Token) ->
    Secret = application:get_env(al, jwt_secret, <<"dev-only-insecure-secret">>),
    try jose_jwt:verify(jose_jwk:from_oct(Secret), Token) of
        {true, Jwt, _} ->
            {_, Claims} = jose_jwt:to_map(Jwt),
            case maps:get(<<"exp">>, Claims, 0) >= erlang:system_time(second) of
                true -> {ok, Claims};
                false -> {error, expired}
            end;
        {false, _, _} -> {error, invalid_signature}
    catch _:_ -> {error, malformed}
    end.

deny(Reason) ->
    {false, 401, #{<<"content-type">> => <<"application/problem+json">>},
     jsx:encode(#{type => <<"about:blank">>, title => <<"Unauthorized">>, status => 401,
                  code => atom_to_binary(Reason)})}.
