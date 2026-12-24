%%%-------------------------------------------------------------------
%%% @doc Company members (P-10, first step): the people who act for a company from the Averato Messenger. A member's
%%% role decides what it may do there (al_api may_act / may_manage); the company's wallet still signs whatever moves
%%% its AVER. Added by a platform admin or one of the company's owners; a company keeps at least one owner once it has
%%% one.
%%% @end
%%%-------------------------------------------------------------------
-module(al_members).
-export([role/2, list/1, add/3, remove/3, companies/1]).

%% The person's role in the company, or none.
role(Person, Company) when is_binary(Person), is_binary(Company) ->
    case catch al_db:query("SELECT role FROM company_members WHERE person_id = $1::text::uuid AND company_id = $2::text::uuid "
                           "AND removed_at IS NULL", [Person, Company]) of
        {ok, [{R}]} -> binary_to_atom(R);
        _ -> none
    end;
role(_, _) -> none.

list(#{participant_id := Company}) ->
    {ok, Rows} = al_db:query("SELECT person_id::text, role, added_by, added_at FROM company_members "
                             "WHERE company_id = $1::text::uuid AND removed_at IS NULL ORDER BY added_at", [Company]),
    {ok, 200, #{members => [#{person_id => P, name => name(P), role => R, added_by => By, added_at => al_util:ts(At)}
                            || {P, R, By, At} <- Rows]}}.

add(#{participant_id := Company, type := T}, B, Caller) when T =/= <<"person">> ->
    Role = maps:get(<<"role">>, B, null),
    case {al_participant:find(maps:get(<<"person_id">>, B, <<>>)), lists:member(Role, [<<"owner">>, <<"operator">>, <<"viewer">>])} of
        {_, false} -> {error, 400, <<"bad_role">>, <<"role: owner, operator or viewer">>};
        {{ok, #{type := <<"person">>, participant_id := Person}}, true} ->
            R = al_db:tx(fun(Q) ->
                Before = owners(Q, Company),
                {ok, _} = Q("UPDATE company_members SET removed_at = now(), removed_by = $3 WHERE company_id = $1::text::uuid "
                            "AND person_id = $2::text::uuid AND removed_at IS NULL", [Company, Person, Caller]),
                {ok, 1} = Q("INSERT INTO company_members (company_id, person_id, role, added_by) VALUES ($1::text::uuid, $2::text::uuid, $3, $4)",
                            [Company, Person, Role, Caller]),
                case owner_left(Q, Company, Before) of ok -> ok; E -> {rollback, E} end
            end),
            case R of
                ok -> {ok, 201, #{company_id => Company, person_id => Person, name => name(Person), role => Role}};
                E -> E
            end;
        _ -> {error, 400, <<"not_a_person">>, <<"person_id: a person's participant id">>}
    end;
add(_, _, _) -> {error, 400, <<"not_a_company">>, <<"members are for a company, not a person">>}.

remove(#{participant_id := Company}, Person, Caller) ->
    al_db:tx(fun(Q) ->
        Before = owners(Q, Company),
        case Q("UPDATE company_members SET removed_at = now(), removed_by = $3 WHERE company_id = $1::text::uuid "
               "AND person_id = $2::text::uuid AND removed_at IS NULL", [Company, Person, Caller]) of
            {ok, 1} ->
                case owner_left(Q, Company, Before) of
                    ok -> {ok, 200, #{company_id => Company, person_id => Person, removed => true}};
                    E -> {rollback, E}
                end;
            _ -> {error, 404, <<"not_a_member">>, <<"no such member">>}
        end
    end).

%% A change never takes away a company's last owner.
owner_left(Q, Company, Before) ->
    case Before > 0 andalso owners(Q, Company) =:= 0 of
        true -> {error, 409, <<"last_owner">>, <<"a company keeps at least one owner">>};
        false -> ok
    end.

owners(Q, Company) ->
    {ok, [{N}]} = Q("SELECT count(*) FROM company_members WHERE company_id = $1::text::uuid AND removed_at IS NULL AND role = 'owner'", [Company]),
    N.

%% The companies a person acts for, with its role in each.
companies(Person) ->
    {ok, Rows} = al_db:query("SELECT company_id::text, role FROM company_members WHERE person_id = $1::text::uuid AND removed_at IS NULL "
                             "ORDER BY added_at", [Person]),
    [#{participant_id => C, name => name(C), role => R} || {C, R} <- Rows].

name(Id) -> case al_participant:find(Id) of {ok, P} -> al_participant:name_of(P); none -> null end.
