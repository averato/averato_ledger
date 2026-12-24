%%%-------------------------------------------------------------------
%%% @doc Signing in to the energy desk with the Averato Messenger (migration
%%% 0033; owner, 23 Dec 2026). No password: the desk shows a QR code
%%% ("averato-desk:<login_id>"); a member of a producer or trader company
%%% scans it in the Messenger, sees what is asking, and approves for that
%%% company; the desk, holding a secret only it has, collects a session once.
%%%
%%% The desk's session is a person's session narrowed to one company and the
%%% desk's own paths (al_auth:desk_path/2): it reads the company's energy,
%%% customers, meters, balance, history and exports, and links customers to
%%% meters (a trader's step). It cannot move AVER: anything the company's
%%% wallet must sign is still signed on a member's phone.
%%% @end
%%%-------------------------------------------------------------------
-module(al_desk).

-export([start/0, show/1, decide/4, collect/2]).

-define(LOGIN_S, 300).              % the QR code is good for 5 minutes
-define(SESSION_S, 8 * 3600).       % a working day

%% The desk asks: a login id (in the QR code) and its secret (the desk keeps it).
start() ->
    {ok, _} = al_db:query("DELETE FROM desk_logins WHERE expires_at < now() - interval '1 day'", []),
    Id = al_util:uuid(),
    Secret = binary:encode_hex(crypto:strong_rand_bytes(24), lowercase),
    {ok, 1} = al_db:query("INSERT INTO desk_logins (login_id, secret_hash, expires_at) "
                          "VALUES ($1::text::uuid, $2, now() + make_interval(secs => $3))", [Id, crypto:hash(sha256, Secret), ?LOGIN_S]),
    {ok, 201, #{login_id => Id, secret => Secret, qr => <<"averato-desk:", Id/binary>>, expires_in => ?LOGIN_S}}.

%% What the phone shows before approving: what asks, when, and the companies this person may open it for.
show(Id) ->
    case row(Id) of
        none -> {error, 404, <<"login_not_found">>, <<"no such desk sign-in">>};
        {St, _, _, Expired, Created} ->
            {ok, 200, #{login_id => Id, what => <<"Averato energy desk">>, state => state(St, Expired), created_at => al_util:ts(Created)}}
    end.

%% A member approves (for one company) or declines, from its own Messenger session.
decide(Id, Person, Company, Approve) ->
    case row(Id) of
        none -> {error, 404, <<"login_not_found">>, <<"no such desk sign-in">>};
        {St, _, _, Expired, _} when St =/= <<"waiting">>; Expired -> {error, 409, <<"login_not_waiting">>, <<"already decided, used or expired">>};
        _ when not Approve ->
            {ok, _} = al_db:query("UPDATE desk_logins SET state = 'declined', person_id = $2::text::uuid, decided_at = now() "
                                  "WHERE login_id = $1::text::uuid AND state = 'waiting'", [Id, Person]),
            {ok, 200, #{login_id => Id, state => <<"declined">>}};
        _ ->
            case may_open(Person, Company) of
                false -> {error, 403, <<"not_a_member">>, <<"only a member of a producer or trader company may open its desk">>};
                true ->
                    ok = al_db:tx(fun(Q) ->
                        {ok, 1} = Q("UPDATE desk_logins SET state = 'approved', person_id = $2::text::uuid, company_id = $3::text::uuid, "
                                    "decided_at = now() WHERE login_id = $1::text::uuid AND state = 'waiting'", [Id, Person, Company]),
                        al_audit:log(Q, <<"citizen:", Person/binary>>, <<"desk.login">>, Company, null, #{login_id => Id})
                    end),
                    {ok, 200, #{login_id => Id, state => <<"approved">>}}
            end
    end.

%% The desk collects its session once, with its secret.
collect(Id, Secret) when is_binary(Secret) ->
    case row(Id) of
        none -> {error, 404, <<"login_not_found">>, <<"no such desk sign-in">>};
        {St, Hash, _, Expired, _} ->
            case crypto:hash(sha256, Secret) =:= Hash of
                false -> {error, 401, <<"bad_secret">>, <<"not this desk's sign-in">>};
                true when St =:= <<"waiting">>, not Expired -> {ok, 202, #{state => <<"waiting">>}};
                true when St =:= <<"approved">> ->
                    case al_db:query("UPDATE desk_logins SET state = 'used' WHERE login_id = $1::text::uuid AND state = 'approved' "
                                     "RETURNING person_id::text, company_id::text", [Id]) of
                        {ok, [{Person, Company}]} ->
                            Exp = erlang:system_time(second) + ?SESSION_S,
                            {ok, P} = al_participant:find(Person), {ok, C} = al_participant:find(Company),
                            {ok, 200, #{state => <<"signed_in">>, token => token(Person, Company, Exp), expires_at => al_producer:iso(Exp),
                                        person => #{participant_id => Person, name => al_participant:name_of(P)},
                                        company => #{participant_id => Company, name => al_participant:name_of(C),
                                                     producer => maps:get(energy_role, C) =:= <<"producer">>,
                                                     trader => al_trader:is_trader(Company),
                                                     role => al_members:role(Person, Company)}}};
                        _ -> {error, 409, <<"login_used">>, <<"this sign-in was already collected">>}
                    end;
                true -> {error, 409, <<"login_not_waiting">>, state(St, Expired)}
            end
    end;
collect(_, _) -> {error, 400, <<"secret_required">>, <<"secret: the desk's own secret">>}.

may_open(Person, Company) ->
    lists:member(al_members:role(Person, Company), [owner, operator, viewer]) andalso
        case al_participant:find(Company) of
            {ok, #{energy_role := <<"producer">>}} -> true;
            {ok, _} -> al_trader:is_trader(Company);
            none -> false
        end.

row(Id) ->
    case catch al_db:query("SELECT state, secret_hash, company_id::text, expires_at < now(), created_at FROM desk_logins "
                           "WHERE login_id = $1::text::uuid", [Id]) of
        {ok, [R]} -> R;
        _ -> none
    end.

state(<<"waiting">>, true) -> <<"expired">>;
state(St, _) -> St.

%% A citizen token (as al_citizen) narrowed to the desk: the company it was opened for, and the desk's paths only.
token(Person, Company, Exp) ->
    Claims = #{<<"sub">> => <<"citizen:", Person/binary>>, <<"roles">> => [<<"citizen">>], <<"participant_id">> => Person,
               <<"desk_company">> => Company, <<"iat">> => erlang:system_time(second), <<"exp">> => Exp},
    {_, S} = jose_jwt:sign(jose_jwk:from_oct(application:get_env(al, jwt_secret, <<>>)), #{<<"alg">> => <<"HS256">>},
                           jose_jwt:from_map(Claims)),
    {_, T} = jose_jws:compact(S),
    T.
