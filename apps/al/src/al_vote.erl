%%% Voting in the Consumer Ring (the governance document v0.1.1, ring level; owner's decisions 14-16 Dec 2026;
%%% averato_payment_messenger docs/VOTING.md). One ring for now: 'AVER', the Consumer Ring.
%%%   - Members: verified people with AVER, admitted by the platform with who checked their identity and how. One
%%%     person, one vote; companies and agents never vote (a ballot is signed by the person's own wallet).
%%%   - Proposals: opened by the platform's admins; the voter register is fixed when a proposal opens (§2.1).
%%%   - Ballots: public only to the ring's members -- never to operators, never readable on the chain (GV-01, §3.3);
%%%     shown to members after closure, or live if the proposal says so; a correction before closure keeps the history.
%%%   - Mandatory participation, for now: reminders and a final notice, and non-voters recorded (members only); no
%%%     suspension or exclusion, and nothing here ever touches accounts, electricity or credit (GV-10).
%%%   - At closure: the tally under the proposal's rule, the non-voters, and the ballot record sealed: only its Merkle
%%%     root goes on the chain (VoteAnchor, through the gateway).
-module(al_vote).
-export([rename_ring/3, create_ring/2, ring/0, creator/0, admit/2, set_member/2, members/1, propose/2, list/1, get/2, prepare/3, cast/3,
         close_due/0, close/1, member_of/1]).

-define(RING, <<"AVER">>).
-define(TEXT_TTL_S, 900).                       % a ballot text must be signed within 15 minutes
-define(DEFAULT_OPTIONS, [<<"approve">>, <<"reject">>, <<"abstain">>]).

%%--------------------------------------------------------------------
%% The member register (admin)

%% The ring and its creator (owner, 16 Dec 2026): the creator checks that members are real people and admits them.
%% A platform admin records, once, who created the ring; the creator becomes its first member.
create_ring(B, Caller) ->
    case {ring(), al_participant:find(maps:get(<<"creator_id">>, B, <<>>)), maps:get(<<"name">>, B, null)} of
        {#{}, _, _} -> {error, 409, <<"ring_exists">>, <<"this ring already has its creator">>};
        {_, none, _} -> {error, 404, <<"participant_not_found">>, <<"creator_id: the person who created the ring">>};
        {_, {ok, #{type := T}}, _} when T =/= <<"person">> -> {error, 400, <<"not_a_person">>, <<"a ring's creator is a person">>};
        {_, _, N} when not is_binary(N); N =:= <<>> -> {error, 400, <<"name_required">>, <<"name: the ring's name">>};
        {none, {ok, #{participant_id := Id} = P}, N} ->
            case check_name(N, admin) of
                {error, _, _, _} = E -> E;
                ok -> create_ring(N, Id, P, Caller)
            end
    end.

create_ring(N, Id, P, Caller) ->
            al_db:tx(fun(Q) ->
                {ok, [{Num}]} = Q("SELECT coalesce(max(number), 0) + 1 FROM rings", []),
                {ok, 1} = Q("INSERT INTO rings (ring, name, creator_id, created_by, number) VALUES ($1, $2, $3::text::uuid, $4, $5)",
                            [?RING, N, Id, Caller, Num]),
                {ok, 1} = Q("INSERT INTO ring_names (ring, name, set_by) VALUES ($1, $2, $3)", [?RING, N, Caller]),
                {ok, _} = Q("INSERT INTO ring_members (ring, participant_id, verified_by, verification) VALUES ($1, $2::text::uuid, $3, $4) "
                            "ON CONFLICT (ring, participant_id) DO UPDATE SET state = 'active', updated_at = now()",
                            [?RING, Id, al_participant:name_of(P), <<"the ring's creator">>]),
                ok = al_audit:log(Q, Caller, <<"ring.create">>, Id, null, #{ring => ?RING, name => N})
            end),
            {ok, 201, ring()}.

%% The creator (at most once in 30 days) or a platform admin renames the ring; its number never changes, and every
%% earlier name is kept. Who: {creator, Pid} | admin.
rename_ring(B, Who, Caller) ->
    N = maps:get(<<"name">>, B, null),
    case {ring(), Who} of
        {none, _} -> {error, 404, <<"no_ring">>, <<"this ring has no creator recorded yet">>};
        {#{creator_id := C}, {creator, Pid}} when C =/= Pid -> {error, 403, <<"not_the_creator">>, <<"only the ring's creator renames it">>};
        {#{name := N}, _} -> {ok, 200, ring()};
        {_, _} ->
            Kind = case Who of admin -> admin; _ -> creator end,
            case {check_name(N, Kind), Kind =:= admin orelse renamed_lately()} of
                {{error, _, _, _} = E, _} -> E;
                {ok, true} when Kind =:= creator -> {error, 409, <<"renamed_lately">>, <<"a ring's name changes at most once in 30 days">>};
                {ok, _} ->
                    try al_db:tx(fun(Q) ->
                            {ok, 1} = Q("UPDATE rings SET name = $2 WHERE ring = $1", [?RING, N]),
                            {ok, 1} = Q("INSERT INTO ring_names (ring, name, set_by) VALUES ($1, $2, $3)", [?RING, N, Caller]),
                            ok = al_audit:log(Q, Caller, <<"ring.rename">>, ?RING, null, #{ring => ?RING, name => N})
                         end) of
                        _ -> {ok, 200, ring()}
                    catch error:{badmatch, {error, {error, error, _, unique_violation, _, _}}} ->
                        {error, 409, <<"name_taken">>, <<"another ring in this city has that name">>}
                    end
            end
    end.

renamed_lately() ->
    {ok, [{X}]} = al_db:query("SELECT count(*) > 1 AND max(set_at) > now() - interval '30 days' FROM ring_names WHERE ring = $1", [?RING]),
    X =:= true.

%% A ring's name: 3–40 characters, letters of any script, digits, spaces and hyphens; names that would pass a ring off as
%% the platform or an institution are reserved (a platform admin may use them, e.g. "Averato Developers Ring").
check_name(N, Kind) when is_binary(N) ->
    T = string:trim(N),
    Len = string:length(T),
    Shape = re:run(T, "^[\\p{L}\\p{N}][\\p{L}\\p{N} \\-]*$", [unicode, ucp]) =/= nomatch,
    Lower = string:lowercase(T),
    Reserved = [R || R <- [<<"averato">>, <<"official">>, <<"bank">>, <<"state">>, <<"government">>, <<"municipality">>,
                           <<"община">>, <<"държава">>, <<"банка">>, <<"официален">>, <<"официална">>],
                     string:find(Lower, R) =/= nomatch],
    if
        T =/= N -> {error, 400, <<"bad_name">>, <<"no spaces at the start or end">>};
        Len < 3 orelse Len > 40 -> {error, 400, <<"bad_name">>, <<"a ring's name is 3 to 40 characters">>};
        not Shape -> {error, 400, <<"bad_name">>, <<"letters, digits, spaces and hyphens only">>};
        Reserved =/= [], Kind =/= admin -> {error, 400, <<"reserved_name">>, <<"names that pass a ring off as the platform or an institution are reserved">>};
        true -> ok
    end;
check_name(_, _) -> {error, 400, <<"name_required">>, <<"name: the ring's name">>}.

ring() ->
    case al_db:query("SELECT r.name, r.creator_id::text, p.display_name, r.created_at, r.number FROM rings r JOIN participants p "
                     "ON p.participant_id = r.creator_id WHERE r.ring = $1", [?RING]) of
        {ok, [{N, Cid, CName, At, Num}]} ->
            {ok, Names} = al_db:query("SELECT name, set_at FROM ring_names WHERE ring = $1 ORDER BY set_at", [?RING]),
            Id = iolist_to_binary([prefix(), "-", integer_to_binary(Num)]),
            #{ring => ?RING, id => Id, number => Num, title => <<"Averato Ring ", (integer_to_binary(Num))/binary>>,
              name => N, names => [#{name => X, from => al_util:ts(T)} || {X, T} <- Names],
              creator_id => Cid, creator => CName, created_at => al_util:ts(At)};
        _ -> none
    end.

%% AR on the live chain; ART (Averato Ring, Test) on any other, so a test ring is never taken for a real one.
prefix() -> case catch network() of <<"aver">> -> <<"AR">>; _ -> <<"ART">> end.

creator() -> case ring() of #{creator_id := C} -> C; none -> none end.

%% The creator admits a person it has checked is real (B: participant_id, verification = how it checked).
admit(B, Creator) ->
    %% the person by participant_id, or by the account (ak_) a person can show the creator, e.g. as a QR code
    Who = case maps:get(<<"account">>, B, null) of
              A when is_binary(A) -> al_participant:by_account(A);
              _ -> al_participant:find(maps:get(<<"participant_id">>, B, <<>>))
          end,
    case {Who, al_participant:find(Creator), maps:get(<<"verification">>, B, null)} of
        {none, _, _} -> {error, 404, <<"participant_not_found">>, <<"no such participant">>};
        {{ok, #{type := T}}, _, _} when T =/= <<"person">> ->
            {error, 400, <<"not_a_person">>, <<"only people are members who vote; companies and agents never vote">>};
        {_, _, W} when not is_binary(W); W =:= <<>> ->
            {error, 400, <<"verification_required">>, <<"verification: how you checked that this person is real">>};
        {{ok, #{participant_id := Id}}, {ok, CP}, W} ->
            V = <<(al_participant:name_of(CP))/binary, " (the ring's creator)">>,
            Caller = <<"citizen:", Creator/binary>>,
            al_db:tx(fun(Q) ->
                {ok, _} = Q("INSERT INTO ring_members (ring, participant_id, verified_by, verification) VALUES ($1, $2::text::uuid, $3, $4) "
                            "ON CONFLICT (ring, participant_id) DO UPDATE SET state = 'active', verified_by = $3, verification = $4, "
                            "updated_at = now()", [?RING, Id, V, W]),
                ok = al_audit:log(Q, Caller, <<"ring.admit">>, Id, null, #{ring => ?RING, verified_by => V, verification => W})
            end),
            member_view(Id)
    end.

%% Suspend, record an exit, remove or reinstate a member (the creator; under the Charter -- never for how one voted).
set_member(B, Creator) ->
    Caller = <<"citizen:", Creator/binary>>,
    Id = maps:get(<<"participant_id">>, B, <<>>),
    St = maps:get(<<"state">>, B, null),
    case lists:member(St, [<<"active">>, <<"suspended">>, <<"left">>, <<"removed">>]) of
        false -> {error, 400, <<"bad_state">>, <<"state: active, suspended, left or removed">>};
        true when St =/= <<"active">> ->
            case ring() of
                #{creator_id := Id} -> {error, 409, <<"creator_fixed">>, <<"the ring's creator is fixed for as long as the ring exists, and stays a member">>};
                _ -> set_member_state(Id, St, B, Caller)
            end;
        true -> set_member_state(Id, St, B, Caller)
    end.

set_member_state(Id, St, B, Caller) ->
            R = al_db:tx(fun(Q) ->
                case Q("UPDATE ring_members SET state = $3, updated_at = now() WHERE ring = $1 AND participant_id = $2::text::uuid "
                       "RETURNING state", [?RING, Id, St]) of
                    {ok, [_]} -> ok = al_audit:log(Q, Caller, <<"ring.member_state">>, Id, null, #{ring => ?RING, state => St, reason => maps:get(<<"reason">>, B, null)});
                    _ -> none
                end
            end),
            case R of none -> {error, 404, <<"not_a_member">>, <<"no such member">>}; _ -> member_view(Id) end.

%% The register: who may vote is public inside the ring (its members, the creator among them).
members(_) ->
    {ok, Rows} = al_db:query("SELECT m.participant_id::text, p.account, p.display_name, m.state, m.admitted_at FROM ring_members m "
                             "JOIN participants p USING (participant_id) WHERE m.ring = $1 ORDER BY m.admitted_at", [?RING]),
    {ok, 200, #{ring => ?RING, members => [#{participant_id => Id, member => A, name => N, state => S, admitted_at => al_util:ts(At)}
                                           || {Id, A, N, S, At} <- Rows]}}.

member_view(Id) ->
    {ok, [{S, V, W, At}]} = al_db:query("SELECT state, verified_by, verification, admitted_at FROM ring_members "
                                         "WHERE ring = $1 AND participant_id = $2::text::uuid", [?RING, Id]),
    {ok, 200, #{ring => ?RING, participant_id => Id, state => S, verified_by => V, verification => W, admitted_at => al_util:ts(At)}}.

%% Whether a participant is an active member now.
member_of(Id) ->
    case al_db:query("SELECT 1 FROM ring_members WHERE ring = $1 AND participant_id = $2::text::uuid AND state = 'active'", [?RING, Id]) of
        {ok, [_]} -> true;
        _ -> false
    end.

%%--------------------------------------------------------------------
%% Proposals (admin opens; members read)

propose(B, Caller) ->
    Options = maps:get(<<"options">>, B, ?DEFAULT_OPTIONS),
    Rule = maps:get(<<"rule">>, B, <<"majority">>),
    Visible = maps:get(<<"ballots_visible">>, B, <<"after_close">>),
    Dur = maps:get(<<"duration_s">>, B, null),
    case {maps:get(<<"title">>, B, null), maps:get(<<"body">>, B, null)} of
        {T, Bd} when not is_binary(T); T =:= <<>>; not is_binary(Bd); Bd =:= <<>> ->
            {error, 400, <<"bad_proposal">>, <<"title and body are needed">>};
        _ when not is_list(Options) -> {error, 400, <<"bad_options">>, <<"options: a list of option ids">>};
        _ ->
            case {valid_options(Options), lists:member(Rule, [<<"majority">>, <<"two_thirds">>]),
                  lists:member(Visible, [<<"after_close">>, <<"live">>]), is_integer(Dur) andalso Dur >= 1} of
                {false, _, _, _} -> {error, 400, <<"bad_options">>, <<"option ids: lower-case letters, digits and _; 'approve' and 'reject' and 'abstain' always present">>};
                {_, false, _, _} -> {error, 400, <<"bad_rule">>, <<"rule: majority or two_thirds">>};
                {_, _, false, _} -> {error, 400, <<"bad_visibility">>, <<"ballots_visible: after_close or live">>};
                {_, _, _, false} -> {error, 400, <<"bad_duration">>, <<"duration_s: how long the vote is open, in seconds">>};
                _ ->
                    {{Y, Mo, D}, _} = calendar:universal_time(),
                    Id = iolist_to_binary(io_lib:format("prop-~4..0B~2..0B~2..0B-~s", [Y, Mo, D, binary:encode_hex(crypto:strong_rand_bytes(3), lowercase)])),
                    N = al_db:tx(fun(Q) ->
                        {ok, 1} = Q("INSERT INTO vote_proposals (proposal_id, ring, title, body, options, rule, ballots_visible, closes_at, created_by) "
                                    "VALUES ($1, $2, $3, $4, $5::text::jsonb, $6, $7, now() + make_interval(secs => $8), $9)",
                                    [Id, ?RING, maps:get(<<"title">>, B), maps:get(<<"body">>, B), jsx:encode(Options), Rule, Visible, Dur, Caller]),
                        %% the register, fixed now (§2.1): the active members at opening
                        {ok, Count} = Q("INSERT INTO vote_register (proposal_id, participant_id, member) SELECT $1, m.participant_id, p.account "
                                        "FROM ring_members m JOIN participants p USING (participant_id) WHERE m.ring = $2 AND m.state = 'active'", [Id, ?RING]),
                        ok = al_audit:log(Q, Caller, <<"vote.propose">>, Id, null, #{ring => ?RING, voters => Count}),
                        Count
                    end),
                    {ok, 201, (proposal(Id))#{voters => N}}
            end
    end.

valid_options(Os) ->
    lists:all(fun(O) -> is_binary(O) andalso re:run(O, "^[a-z0-9_]{1,32}$") =/= nomatch end, Os)
        andalso lists:all(fun(O) -> lists:member(O, Os) end, ?DEFAULT_OPTIONS)
        andalso length(lists:usort(Os)) =:= length(Os).

%% The proposals of the ring: for a member, with its own status; for an operator, the proposals and outcomes only.
list(Who) ->
    close_due(),
    {ok, Rows} = al_db:query("SELECT proposal_id FROM vote_proposals WHERE ring = $1 ORDER BY created_at DESC", [?RING]),
    {ok, 200, #{ring => ?RING, proposals => [view(Id, Who) || {Id} <- Rows]}}.

get(Id, Who) ->
    close_due(),
    case al_db:query("SELECT 1 FROM vote_proposals WHERE proposal_id = $1", [Id]) of
        {ok, [_]} -> {ok, 200, view(Id, Who)};
        _ -> {error, 404, <<"no_such_proposal">>, <<"no such proposal">>}
    end.

%% What one may see of a proposal: everyone who may read it gets the text and the outcome; a member of the ring's
%% register also gets its own ballot, the reminder stage, and -- after closure (or live, if the proposal says so) --
%% every member's ballot, the tally and the non-voters. An operator (admin, service) never sees a ballot (§3.1).
view(Id, Who) ->
    P = proposal(Id),
    Outcome = case maps:get(result, P) of null -> null; R -> maps:with([<<"outcome">>], R) end,
    Base = maps:without([result], P#{outcome => maps:get(<<"outcome">>, case Outcome of null -> #{}; O -> O end, null)}),
    case Who of
        {member, Pid} ->
            case in_register(Id, Pid) of
                false -> Base#{you => #{in_register => false}};
                true ->
                    Mine = current_ballot(Id, Pid),
                    Open = maps:get(state, P) =:= <<"open">>,
                    Shown = (not Open) orelse maps:get(ballots_visible, P) =:= <<"live">>,
                    Base#{you => #{in_register => true, ballot => Mine,
                                   notice => case {Open, Mine} of {true, null} -> notice(P); _ -> null end},
                          ballots => case Shown of true -> ballots(Id); false -> null end,
                          result => case Open of true -> null; false -> maps:get(result, P) end}
            end;
        operator -> Base
    end.

proposal(Id) ->
    {ok, [{Ring, V, T, Bd, Os, Rule, Vis, Op, Cl, St, CAt, R, Root, Tx, Fin}]} =
        al_db:query("SELECT ring, version, title, body, options::text, rule, ballots_visible, opens_at, closes_at, state, closed_at, "
                    "result::text, root, anchor_tx, anchor_final FROM vote_proposals WHERE proposal_id = $1", [Id]),
    #{proposal_id => Id, ring => Ring, version => V, title => T, body => Bd, options => jsx:decode(Os), rule => Rule,
      ballots_visible => Vis, opens_at => al_util:ts(Op), closes_at => al_util:ts(Cl), state => St, closed_at => al_util:ts(CAt),
      result => case R of null -> null; _ -> jsx:decode(R, [return_maps]) end, root => Root, anchor_tx => Tx,
      %% none: no ballots or not yet written; pending: on the chain, its block not yet final; final: finalized, same root
      seal => case {Root, Tx, Fin} of {null, _, _} -> <<"none">>; {_, null, _} -> <<"none">>; {_, _, true} -> <<"final">>; _ -> <<"pending">> end}.

in_register(Id, Pid) ->
    case al_db:query("SELECT 1 FROM vote_register WHERE proposal_id = $1 AND participant_id = $2::text::uuid", [Id, Pid]) of
        {ok, [_]} -> true;
        _ -> false
    end.

current_ballot(Id, Pid) ->
    case al_db:query("SELECT choice, cast_at, nonce, text FROM vote_ballots WHERE proposal_id = $1 AND participant_id = $2::text::uuid "
                     "AND current", [Id, Pid]) of
        {ok, [{C, At, N, Tx}]} -> #{choice => C, cast_at => al_util:ts(At), nonce => N, text => Tx};
        _ -> null
    end.

%% Every member's current ballot and its correction history count (public inside the ring, §3.1).
ballots(Id) ->
    {ok, Rows} = al_db:query("SELECT r.member, p.display_name, b.choice, b.cast_at, b.nonce, b.text, "
                             "(SELECT count(*) FROM vote_ballots x WHERE x.proposal_id = b.proposal_id AND x.participant_id = b.participant_id) "
                             "FROM vote_ballots b JOIN vote_register r ON r.proposal_id = b.proposal_id AND r.participant_id = b.participant_id "
                             "JOIN participants p ON p.participant_id = b.participant_id WHERE b.proposal_id = $1 AND b.current "
                             "ORDER BY b.cast_at", [Id]),
    [#{member => M, name => N, choice => C, cast_at => al_util:ts(At), nonce => No, text => Tx, versions => Vs}
     || {M, N, C, At, No, Tx, Vs} <- Rows].

%% Where a member who has not voted stands (§4.3): the opening notice, reminders at half and four fifths of the
%% period, and the final notice in its last tenth. The messenger shows it; nobody is suspended or excluded (owner).
notice(#{opens_at := O, closes_at := C}) ->
    Now = erlang:system_time(second),
    Op = secs(O), Cl = secs(C), F = (Now - Op) / max(1, Cl - Op),
    if F >= 0.9 -> <<"final">>; F >= 0.8 -> <<"reminder_2">>; F >= 0.5 -> <<"reminder_1">>; true -> <<"opening">> end.

secs(Ts) -> calendar:datetime_to_gregorian_seconds(iso_to_dt(Ts)) - 62167219200.
iso_to_dt(<<Y:4/binary, "-", Mo:2/binary, "-", D:2/binary, "T", H:2/binary, ":", Mi:2/binary, ":", S:2/binary, _/binary>>) ->
    {{b2i(Y), b2i(Mo), b2i(D)}, {b2i(H), b2i(Mi), b2i(S)}}.
b2i(B) -> binary_to_integer(B).

%%--------------------------------------------------------------------
%% Ballots: the member asks for the text, signs it with its own wallet, sends the signature

prepare(Id, #{participant_id := Pid, account := A, type := <<"person">>}, B) ->
    close_due(),
    Choice = maps:get(<<"choice">>, B, null),
    case {proposal_state(Id), in_register(Id, Pid)} of
        {none, _} -> {error, 404, <<"no_such_proposal">>, <<"no such proposal">>};
        {{_, <<"closed">>, _, _}, _} -> {error, 409, <<"closed">>, <<"this vote is closed">>};
        {_, false} -> {error, 403, <<"not_in_register">>, <<"you are not in this vote's register">>};
        {{Ring, <<"open">>, V, Os}, true} ->
            case is_binary(Choice) andalso lists:member(Choice, Os) of
                false -> {error, 400, <<"bad_choice">>, #{options => Os}};
                true ->
                    Nonce = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
                    Text = iolist_to_binary(["Averato ballot|", Ring, "|", Id, "|", integer_to_binary(V), "|", A, "|", Choice, "|", Nonce, "|", network()]),
                    {ok, 1} = al_db:query("INSERT INTO vote_ballot_texts (nonce, proposal_id, participant_id, choice, text, expires_at) "
                                          "VALUES ($1, $2, $3::text::uuid, $4, $5, now() + make_interval(secs => $6))",
                                          [Nonce, Id, Pid, Choice, Text, ?TEXT_TTL_S]),
                    {ok, 200, #{proposal_id => Id, choice => Choice, nonce => Nonce, text => Text,
                                note => <<"sign this text with your own wallet (personal_sign) and send the signature">>}}
            end
    end;
prepare(_, _, _) -> {error, 403, <<"not_a_person">>, <<"only a person votes, with its own wallet">>}.

cast(Id, #{participant_id := Pid, eth_address := Eth, type := <<"person">>}, B) when is_binary(Eth) ->
    Nonce = maps:get(<<"nonce">>, B, null), Sig = maps:get(<<"signature">>, B, null),
    case is_binary(Nonce) andalso al_db:query("SELECT choice, text FROM vote_ballot_texts WHERE nonce = $1 AND proposal_id = $2 "
                                              "AND participant_id = $3::text::uuid AND used_at IS NULL AND expires_at > now()", [Nonce, Id, Pid]) of
        {ok, [{Choice, Text}]} ->
            case al_gateway:post("/v1/eth-signer", #{message => Text, signature => Sig}) of
                {ok, #{<<"address">> := Signer}} ->
                    case string:lowercase(Signer) =:= string:lowercase(Eth) of
                        false -> {error, 401, <<"not_your_wallet">>, <<"the ballot was not signed by your wallet">>};
                        true ->
                            R = al_db:tx(fun(Q) ->
                                {ok, [{St}]} = Q("SELECT state FROM vote_proposals WHERE proposal_id = $1 FOR UPDATE", [Id]),
                                case St =:= <<"open">> andalso Q("UPDATE vote_ballot_texts SET used_at = now() WHERE nonce = $1 AND used_at IS NULL", [Nonce]) of
                                    {ok, 1} ->
                                        {ok, _} = Q("UPDATE vote_ballots SET current = false WHERE proposal_id = $1 AND participant_id = $2::text::uuid AND current", [Id, Pid]),
                                        {ok, 1} = Q("INSERT INTO vote_ballots (proposal_id, participant_id, choice, nonce, text, signature) "
                                                    "VALUES ($1, $2::text::uuid, $3, $4, $5, $6)", [Id, Pid, Choice, Nonce, Text, Sig]),
                                        ok;
                                    _ -> closed
                                end
                            end),
                            case R of
                                ok -> {ok, 200, #{proposal_id => Id, ballot => current_ballot(Id, Pid)}};
                                closed -> {error, 409, <<"closed">>, <<"this vote closed before the ballot arrived">>}
                            end
                    end;
                {error, _, Code, D} -> {error, 400, Code, D}
            end;
        _ -> {error, 401, <<"ballot_text_invalid">>, <<"unknown, used or expired ballot text; ask for a new one">>}
    end;
cast(_, _, _) -> {error, 403, <<"not_a_person">>, <<"only a person votes, with its own wallet">>}.

proposal_state(Id) ->
    case al_db:query("SELECT ring, state, version, options::text FROM vote_proposals WHERE proposal_id = $1", [Id]) of
        {ok, [{R, S, V, Os}]} -> {R, S, V, jsx:decode(Os)};
        _ -> none
    end.

%%--------------------------------------------------------------------
%% Closure: the tally, the non-voters, the sealed record

close_due() ->
    {ok, Due} = al_db:query("SELECT proposal_id FROM vote_proposals WHERE state = 'open' AND closes_at <= now()", []),
    [close(Id) || {Id} <- Due],
    seal_due(Due =/= []),
    ok.

%% Closed votes whose seal is not yet final: written (again) when the chain has no root for them, and final once the
%% chain has finalized the anchoring block with the same root. At most once a minute; a chain that does not answer
%% leaves them pending.
seal_due(JustClosed) ->
    Now = erlang:monotonic_time(second),
    case persistent_term:get({?MODULE, sealed_at}, undefined) of
        T when is_integer(T), Now - T < 60, not JustClosed -> ok;
        _ ->
            persistent_term:put({?MODULE, sealed_at}, Now),
            {ok, Rows} = al_db:query("SELECT proposal_id FROM vote_proposals WHERE state = 'closed' AND NOT anchor_final "
                                     "AND EXISTS (SELECT 1 FROM vote_ballots b WHERE b.proposal_id = vote_proposals.proposal_id AND b.current)", []),
            [catch seal_check(Id) || {Id} <- Rows],
            ok
    end.

seal_check(Id) ->
    {ok, [{Ring, V, Root, H}]} = al_db:query("SELECT ring, version, root, anchor_height FROM vote_proposals WHERE proposal_id = $1", [Id]),
    case al_gateway:post("/v1/votes/anchor", #{ring => Ring, proposal => Id, version => V}) of
        {error, 404, _, _} -> reseal(Id, Ring, V);
        {ok, #{<<"root">> := Root}} when Root =/= null ->
            case al_gateway:get("/v1/chain") of
                {ok, #{<<"finalized_height">> := F}} when is_integer(F), is_integer(H), F >= H -> mark_final(Id);
                {ok, #{<<"finalized_height">> := null}} -> mark_final(Id);       % a chain without finality: inclusion is all there is
                _ -> ok
            end;
        {ok, #{<<"root">> := Other}} ->
            logger:error("vote ~s: the chain holds root ~s, the ballots give ~p", [Id, Other, Root]);
        _ -> ok
    end.

reseal(Id, Ring, V) ->
    {ok, Bs} = al_db:query("SELECT text FROM vote_ballots WHERE proposal_id = $1 AND current", [Id]),
    case al_gateway:post("/v1/votes/seal", #{ring => Ring, proposal => Id, version => V, ballots => [T || {T} <- Bs]}) of
        {ok, #{<<"root">> := R} = S} ->
            {Tx, H} = anchor_of(S),
            {ok, _} = al_db:query("UPDATE vote_proposals SET root = $2, anchor_tx = $3, anchor_height = $4 WHERE proposal_id = $1",
                                  [Id, R, Tx, H]),
            ok;
        _ -> ok
    end.

mark_final(Id) ->
    {ok, _} = al_db:query("UPDATE vote_proposals SET anchor_final = true WHERE proposal_id = $1", [Id]), ok.

anchor_of(#{<<"outcome">> := #{<<"hash">> := T} = O}) -> {T, maps:get(<<"height">>, O, null)};
anchor_of(_) -> {null, null}.

close(Id) ->
    {ok, [{Ring, V, Os, Rule}]} = al_db:query("SELECT ring, version, options::text, rule FROM vote_proposals WHERE proposal_id = $1", [Id]),
    {ok, Bs} = al_db:query("SELECT choice, text FROM vote_ballots WHERE proposal_id = $1 AND current", [Id]),
    {ok, NonVoters} = al_db:query("SELECT r.member FROM vote_register r WHERE r.proposal_id = $1 AND NOT EXISTS "
                                  "(SELECT 1 FROM vote_ballots b WHERE b.proposal_id = r.proposal_id AND b.participant_id = r.participant_id AND b.current) "
                                  "ORDER BY r.member", [Id]),
    {ok, [{Registered}]} = al_db:query("SELECT count(*) FROM vote_register WHERE proposal_id = $1", [Id]),
    Counts = maps:from_list([{O, length([x || {C, _} <- Bs, C =:= O])} || O <- jsx:decode(Os)]),
    Approve = maps:get(<<"approve">>, Counts, 0), Reject = maps:get(<<"reject">>, Counts, 0), Cast = Approve + Reject,
    Outcome = if
                  Cast =:= 0 -> <<"no_decision">>;
                  Rule =:= <<"two_thirds">>, Approve * 3 >= Cast * 2 -> <<"approved">>;
                  Rule =:= <<"majority">>, Approve * 2 > Cast -> <<"approved">>;
                  true -> <<"rejected">>
              end,
    {Root, Tx, AH} = case Bs of
                     [] -> {null, null, null};
                     _ -> case al_gateway:post("/v1/votes/seal", #{ring => Ring, proposal => Id, version => V, ballots => [T || {_, T} <- Bs]}) of
                              {ok, #{<<"root">> := R} = S} -> {Tx0, H0} = anchor_of(S), {R, Tx0, H0};
                              _ -> {null, null, null}      % sealed later (seal_due): the root is computed again from the same ballots
                          end
                 end,
    Result = #{outcome => Outcome, rule => Rule, counts => Counts, registered => Registered, voted => length(Bs),
               non_voters => [M || {M} <- NonVoters]},
    {ok, _} = al_db:query("UPDATE vote_proposals SET state = 'closed', closed_at = now(), result = $2::text::jsonb, root = $3, anchor_tx = $4, "
                          "anchor_height = $5 WHERE proposal_id = $1 AND state = 'open'", [Id, jsx:encode(Result), Root, Tx, AH]),
    ok.

network() ->
    case persistent_term:get({?MODULE, network}, undefined) of
        undefined -> case al_gateway:get("/v1/chain/contracts") of
                         {ok, #{<<"network_id">> := N}} -> persistent_term:put({?MODULE, network}, N), N;
                         _ -> error(chain_unavailable)
                     end;
        N -> N
    end.
