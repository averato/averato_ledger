%%%-------------------------------------------------------------------
%%% @doc Customer support (P-8, 20 Dec 2026). A person, or a company's member for its company, opens a case from the
%%% Messenger (a topic, a subject, the first message, and optionally one of its own operations) and writes with
%%% Averato's support in the case's thread. Support (role support.agent, or a platform admin) sees the queue and each
%%% case with only what was attached: the participant's name and type, and the attached operation; never the rest of
%%% its history. Support never moves AVER and never asks for recovery words or keys (the Messenger says so on every
%%% case). Each reply is told to the person (ledger.support.reply); every support view of a case is audited.
%%% @end
%%%-------------------------------------------------------------------
-module(al_support).
-export([add_person/2, remove_person/2, open/3, mine/1, view/2, write/3, close/3, queue/1, case_for_support/2, reply/3, set_state/3]).

-define(TOPICS, [<<"payment">>, <<"account">>, <<"recovery">>, <<"electricity">>, <<"shop">>, <<"other">>]).

%% -- the person ---------------------------------------------------------------------------------------------------

open(#{participant_id := Me}, B, Caller) ->
    Topic = maps:get(<<"topic">>, B, null), Subject = text(maps:get(<<"subject">>, B, null), 120), Msg = text(maps:get(<<"message">>, B, null), 4000),
    Op = maps:get(<<"operation_id">>, B, null),
    Lang = maps:get(<<"language">>, B, <<"en">>),      % the language selected in the person's Messenger
    case {lists:member(Topic, ?TOPICS), Subject, Msg, own_op(Me, Op)} of
        _ when Lang =/= <<"bg">>, Lang =/= <<"en">> -> {error, 400, <<"bad_language">>, <<"language: bg or en">>};
        {false, _, _, _} -> {error, 400, <<"bad_topic">>, <<"topic: payment, account, recovery, electricity, shop or other">>};
        {_, null, _, _} -> {error, 400, <<"bad_subject">>, <<"subject: 1 to 120 characters">>};
        {_, _, null, _} -> {error, 400, <<"bad_message">>, <<"message: 1 to 4000 characters">>};
        {_, _, _, false} -> {error, 400, <<"not_your_operation">>, <<"operation_id: one of your own operations">>};
        _ ->
            Id = al_util:uuid(),
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("INSERT INTO support_cases (case_id, participant_id, topic, subject, operation_id, opened_by, language) "
                            "VALUES ($1::text::uuid, $2::text::uuid, $3, $4, $5::text::uuid, $6, $7)", [Id, Me, Topic, Subject, Op, Caller, Lang]),
                {ok, 1} = Q("INSERT INTO support_messages (case_id, from_support, author, body) VALUES ($1::text::uuid, false, $2, $3)", [Id, Caller, Msg]),
                _ = al_outbox:emit(Q, <<"ledger.support.opened">>, <<"support:", Id/binary>>, [], <<"support">>, #{case_id => Id, topic => Topic}),
                ok
            end),
            {ok, 201, case_view(Id, person)}
    end.

mine(#{participant_id := Me}) ->
    {ok, Rows} = al_db:query("SELECT case_id::text FROM support_cases WHERE participant_id = $1::text::uuid ORDER BY updated_at DESC LIMIT 50", [Me]),
    {ok, 200, #{cases => [summary(Id) || {Id} <- Rows]}}.

view(#{participant_id := Me}, Id) ->
    case owner(Id) of Me -> {ok, 200, case_view(Id, person)}; _ -> {error, 404, <<"no_case">>, <<"no such case">>} end.

write(#{participant_id := Me}, #{<<"case_id">> := Id} = B, Caller) ->
    case {owner(Id), text(maps:get(<<"message">>, B, null), 4000)} of
        {Me, null} -> {error, 400, <<"bad_message">>, <<"message: 1 to 4000 characters">>};
        {Me, Msg} ->
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("INSERT INTO support_messages (case_id, from_support, author, body) VALUES ($1::text::uuid, false, $2, $3)", [Id, Caller, Msg]),
                %% the person wrote: it is support's turn again (a resolved case reopens; an escalated one stays with a person);
                %% the Messenger's language may have changed since
                Lang = case maps:get(<<"language">>, B, null) of L when L =:= <<"bg">>; L =:= <<"en">> -> L; _ -> null end,
                {ok, 1} = Q("UPDATE support_cases SET state = CASE WHEN state = 'escalated' THEN 'escalated' ELSE 'open' END, "
                            "language = COALESCE($2, language), resolved_at = NULL, updated_at = now() WHERE case_id = $1::text::uuid", [Id, Lang]),
                ok
            end),
            {ok, 200, case_view(Id, person)};
        _ -> {error, 404, <<"no_case">>, <<"no such case">>}
    end.

close(#{participant_id := Me}, #{<<"case_id">> := Id}, _Caller) ->
    case owner(Id) of
        Me -> {ok, 1} = al_db:query("UPDATE support_cases SET state = 'resolved', resolved_at = now(), updated_at = now() WHERE case_id = $1::text::uuid", [Id]),
              {ok, 200, case_view(Id, person)};
        _ -> {error, 404, <<"no_case">>, <<"no such case">>}
    end.

%% -- support ------------------------------------------------------------------------------------------------------

%% Waiting for support first (oldest first), then waiting for the person, then resolved.
queue(State) ->
    {ok, Rows} = al_db:query("SELECT case_id::text FROM support_cases WHERE ($1::text IS NULL OR state = $1) "
                             "ORDER BY (state = 'escalated') DESC, (state = 'open') DESC, (state = 'waiting_for_you') DESC, "
                             "CASE WHEN state IN ('escalated', 'open') THEN updated_at END ASC, updated_at DESC LIMIT 200", [State]),
    {ok, 200, #{cases => [summary(Id) || {Id} <- Rows]}}.

case_for_support(Id, Caller) ->
    case owner(Id) of
        none -> {error, 404, <<"no_case">>, <<"no such case">>};
        _ -> al_db:tx(fun(Q) -> al_audit:log(Q, Caller, <<"support.view">>, Id, null, #{}) end),
             {ok, 200, case_view(Id, support)}
    end.

reply(Id, B, Caller) ->
    Ai = binary:match(Caller, <<"support-key:">>) =:= {0, 12},     % the support eAgent's replies are an AI's
    case {owner(Id), text(maps:get(<<"message">>, B, null), 4000)} of
        {none, _} -> {error, 404, <<"no_case">>, <<"no such case">>};
        {_, null} -> {error, 400, <<"bad_message">>, <<"message: 1 to 4000 characters">>};
        {P, Msg} ->
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("INSERT INTO support_messages (case_id, from_support, author, body, by_ai) VALUES ($1::text::uuid, true, $2, $3, $4)", [Id, Caller, Msg, Ai]),
                {ok, 1} = Q("UPDATE support_cases SET state = 'waiting_for_you', assigned_to = COALESCE(assigned_to, $2), "
                            "first_reply_at = COALESCE(first_reply_at, now()), updated_at = now() WHERE case_id = $1::text::uuid", [Id, Caller]),
                {ok, Part} = al_participant:find(P),
                _ = al_outbox:emit(Q, <<"ledger.support.reply">>, <<"support:", Id/binary>>,
                                   [X || X <- [maps:get(merchant_id, Part, null)], X =/= null], <<"support">>,
                                   #{case_id => Id, participant_id => P}),
                ok
            end),
            {ok, 200, case_view(Id, support)}
    end.

set_state(Id, B, Caller) ->
    case {owner(Id), maps:get(<<"state">>, B, null)} of
        {none, _} -> {error, 404, <<"no_case">>, <<"no such case">>};
        %% the eAgent (or anyone in support) hands the case to a person, saying why
        {P, <<"escalated">>} ->
            case text(maps:get(<<"note">>, B, null), 500) of
                null -> {error, 400, <<"note_required">>, <<"note: why a person should take this case">>};
                Note ->
                    al_db:tx(fun(Q) ->
                        {ok, 1} = Q("UPDATE support_cases SET state = 'escalated', escalation_note = $2, updated_at = now() WHERE case_id = $1::text::uuid", [Id, Note]),
                        _ = al_outbox:emit(Q, <<"ledger.support.escalated">>, <<"support:", Id/binary>>, [], <<"support">>,
                                           #{case_id => Id, participant_id => P, by => Caller}),
                        ok
                    end),
                    {ok, 200, case_view(Id, support)}
            end;
        {_, S} when S =:= <<"resolved">>; S =:= <<"open">> ->
            {ok, 1} = al_db:query("UPDATE support_cases SET state = $2, assigned_to = COALESCE(assigned_to, $3), "
                                  "resolved_at = CASE WHEN $2 = 'resolved' THEN now() END, updated_at = now() WHERE case_id = $1::text::uuid",
                                  [Id, S, Caller]),
            {ok, 200, case_view(Id, support)};
        _ -> {error, 400, <<"bad_state">>, <<"state: resolved or open">>}
    end.

%% The people who take escalated cases from their own Messenger (a platform admin adds and removes them).
add_person(PId, Caller) ->
    case al_participant:find(PId) of
        {ok, #{type := <<"person">>}} ->
            {ok, _} = al_db:query("INSERT INTO support_people (participant_id, added_by) VALUES ($1::text::uuid, $2) ON CONFLICT DO NOTHING", [PId, Caller]),
            {ok, 200, #{participant_id => PId, support => true}};
        _ -> {error, 400, <<"not_a_person">>, <<"participant_id: a person">>}
    end.
remove_person(PId, _Caller) ->
    {ok, _} = al_db:query("DELETE FROM support_people WHERE participant_id = $1::text::uuid", [PId]),
    {ok, 200, #{participant_id => PId, support => false}}.

%% -- helpers ------------------------------------------------------------------------------------------------------

own_op(_, null) -> true;
own_op(Me, Op) when is_binary(Op) ->
    case catch al_db:query("SELECT 1 FROM operations WHERE operation_id = $1::text::uuid AND (participant_id = $2::text::uuid OR counterparty_id = $2::text::uuid)", [Op, Me]) of
        {ok, [_]} -> true;
        _ -> false
    end;
own_op(_, _) -> false.

owner(Id) ->
    case catch al_db:query("SELECT participant_id::text FROM support_cases WHERE case_id = $1::text::uuid", [Id]) of
        {ok, [{P}]} -> P;
        _ -> none
    end.

summary(Id) ->
    {ok, [{N, P, T, S, St, At, Up, Last, Lang}]} = al_db:query(
        "SELECT c.number, c.participant_id::text, c.topic, c.subject, c.state, c.created_at, c.updated_at, "
        "(SELECT from_support FROM support_messages m WHERE m.case_id = c.case_id ORDER BY message_id DESC LIMIT 1), c.language "
        "FROM support_cases c WHERE c.case_id = $1::text::uuid", [Id]),
    #{case_id => Id, number => N, participant => who(P), topic => T, subject => S, state => St, language => Lang,
      last_from => case Last of true -> support; _ -> person end, created_at => al_util:ts(At), updated_at => al_util:ts(Up)}.

case_view(Id, For) ->
    {ok, [{Op}]} = al_db:query("SELECT operation_id::text FROM support_cases WHERE case_id = $1::text::uuid", [Id]),
    {ok, Ms} = al_db:query("SELECT from_support, author, body, created_at, by_ai FROM support_messages WHERE case_id = $1::text::uuid ORDER BY message_id", [Id]),
    {ok, [{Note}]} = al_db:query("SELECT escalation_note FROM support_cases WHERE case_id = $1::text::uuid", [Id]),
    (summary(Id))#{
        operation => case Op of null -> null; _ -> operation(Op) end,
        messages => [#{from => case S of true -> support; false -> person end,
                       %% a person sees "Averato support" (or, from the eAgent, that it is an AI), never a login
                       author => case {S, For, Ai} of
                                     {true, person, true} -> <<"Averato support assistant (AI)">>;
                                     {true, person, _} -> <<"Averato support">>;
                                     _ -> A
                                 end,
                       ai => Ai =:= true, body => Body, at => al_util:ts(At)} || {S, A, Body, At, Ai} <- Ms],
        escalation_note => case For of support -> Note; person -> null end,
        notice => <<"Averato support never asks for your recovery words or keys, and cannot move or reverse a payment.">>}.

operation(Op) ->
    case al_operation:find(Op) of
        {ok, O} -> maps:with([operation_id, kind, amount, purpose, state, error, tx_hash, created_at], O);
        _ -> null
    end.

who(P) -> case al_participant:find(P) of {ok, X} -> #{participant_id => P, name => al_participant:name_of(X), type => maps:get(type, X)}; none -> null end.

text(B, Max) when is_binary(B) ->
    case string:trim(B) of <<>> -> null; T -> case string:length(T) =< Max of true -> T; false -> null end end;
text(_, _) -> null.
