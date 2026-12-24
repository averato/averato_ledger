%%%-------------------------------------------------------------------
%%% @doc Fraud monitoring, first step (P-7, owner 20 Dec 2026). After each final transfer, a few patterns are checked
%%% and, when one fits, a flag is written for a person to review (ledger.risk.flagged to monitoring). A flag never
%%% blocks or reverses a payment; transfers stay final. The rules (thresholds in the app's env, `risk'):
%%%   large       one payment of at least `large' µAVER (default 1000 AVER);
%%%   unusual     at least 10 times the payer's usual payment (median of its last 90 days, with at least 5 payments);
%%%   velocity    at least `velocity' payments (default 20) by one payer within 10 minutes;
%%%   new_payees  at least `new_payees' payees (default 10) paid for the first time within 24 hours;
%%%   pass_through  most of what an account received in the last hour sent on at once (at least 50 AVER; a young
%%%               account, under 30 days): the pattern of an account used to move someone else's money.
%%% Each rule flags a participant at most once per its window.
%%% @end
%%%-------------------------------------------------------------------
-module(al_risk).
-export([check/1, list/1, review/3]).

-define(AVER, 1000000).

cfg(K, D) -> maps:get(K, application:get_env(al, risk, #{}), D).

check(Op) ->
    case al_db:query("SELECT o.kind, o.participant_id::text, o.counterparty_id::text, o.amount, p.account, p.created_at > now() - interval '30 days' "
                     "FROM operations o JOIN participants p ON p.participant_id = o.participant_id "
                     "WHERE o.operation_id = $1::text::uuid AND o.state = 'final'", [Op]) of
        {ok, [{<<"transfer">>, Payer, Payee, Amt, Acct, Young}]} when Amt =/= null ->
            A = to_int(Amt),
            Flags = large(A) ++ unusual(Payer, Op, A) ++ velocity(Payer) ++ new_payees(Payer) ++ pass_through(Acct, Op, A, Young),
            [flag(R, Payer, Op, D#{payee_id => Payee, amount => integer_to_binary(A)}) || {R, D} <- Flags],
            length(Flags);
        _ -> 0
    end.

large(A) ->
    L = cfg(large, 1000 * ?AVER),
    [{<<"large">>, #{threshold => integer_to_binary(L)}} || A >= L].

unusual(Payer, Op, A) ->
    {ok, [{N, Med}]} = al_db:query("SELECT count(*), percentile_cont(0.5) WITHIN GROUP (ORDER BY amount) FROM operations "
                                   "WHERE participant_id = $1::text::uuid AND kind = 'transfer' AND state = 'final' "
                                   "AND operation_id <> $2::text::uuid AND created_at > now() - interval '90 days'", [Payer, Op]),
    case N >= 5 andalso Med =/= null andalso A >= 10 * Med andalso A >= 10 * ?AVER of
        true -> [{<<"unusual">>, #{usual => integer_to_binary(round(Med)), payments_90d => N}}];
        false -> []
    end.

velocity(Payer) ->
    V = cfg(velocity, 20),
    {ok, [{N}]} = al_db:query("SELECT count(*) FROM operations WHERE participant_id = $1::text::uuid AND kind = 'transfer' "
                              "AND state = 'final' AND created_at > now() - interval '10 minutes'", [Payer]),
    [{<<"velocity">>, #{payments_10min => N}} || N >= V, not recent(Payer, <<"velocity">>, "10 minutes")].

new_payees(Payer) ->
    M = cfg(new_payees, 10),
    {ok, [{N}]} = al_db:query(
        "SELECT count(DISTINCT o.counterparty_id) FROM operations o WHERE o.participant_id = $1::text::uuid AND o.kind = 'transfer' "
        "AND o.state = 'final' AND o.created_at > now() - interval '24 hours' "
        "AND NOT EXISTS (SELECT 1 FROM operations e WHERE e.participant_id = o.participant_id AND e.counterparty_id = o.counterparty_id "
        "                AND e.kind = 'transfer' AND e.state = 'final' AND e.created_at <= now() - interval '24 hours')", [Payer]),
    [{<<"new_payees">>, #{new_payees_24h => N}} || N >= M, not recent(Payer, <<"new_payees">>, "24 hours")].

pass_through(Acct, Op, A, Young) ->
    {ok, [{In}]} = al_db:query("SELECT COALESCE(sum(delta), 0) FROM journal WHERE ledger_account = $1 AND delta > 0 "
                               "AND operation_id <> $2::text::uuid AND created_at > now() - interval '1 hour'", [Acct, Op]),
    Received = to_int(In),
    [{<<"pass_through">>, #{received_1h => integer_to_binary(Received)}}
     || Young, Received >= 50 * ?AVER, A * 10 >= Received * 9].

recent(Payer, Rule, Window) ->
    {ok, [{N}]} = al_db:query("SELECT count(*) FROM risk_flags WHERE participant_id = $1::text::uuid AND rule = $2 "
                              "AND created_at > now() - interval '" ++ Window ++ "'", [Payer, Rule]),
    N > 0.

flag(Rule, Payer, Op, Detail) ->
    al_db:tx(fun(Q) ->
        {ok, [{Id}]} = Q("INSERT INTO risk_flags (rule, participant_id, operation_id, detail) VALUES ($1, $2::text::uuid, $3::text::uuid, $4::text::jsonb) "
                         "RETURNING flag_id", [Rule, Payer, Op, jsx:encode(Detail)]),
        _ = al_outbox:emit(Q, <<"ledger.risk.flagged">>, <<"participant:", Payer/binary>>, [], <<"monitoring">>,
                           #{flag_id => Id, rule => Rule, participant_id => Payer, operation_id => Op}),
        ok
    end).

%% For a reviewer (admin): open flags first.
list(State) ->
    {ok, Rows} = al_db:query("SELECT f.flag_id, f.rule, f.participant_id::text, f.operation_id::text, f.detail::text, f.state, "
                             "f.reviewed_by, f.note, f.created_at FROM risk_flags f WHERE ($1::text IS NULL OR f.state = $1) "
                             "ORDER BY (f.state = 'open') DESC, f.created_at DESC LIMIT 200", [State]),
    {ok, 200, #{flags => [#{flag_id => Id, rule => R, participant => who(P), operation_id => Op, detail => jsx:decode(D, [return_maps]),
                            state => S, reviewed_by => By, note => N, created_at => al_util:ts(At)}
                          || {Id, R, P, Op, D, S, By, N, At} <- Rows]}}.

%% A reviewer's conclusion: cleared (nothing wrong) or confirmed (acted on, e.g. the payer told), with a note.
review(Id, B, Caller) ->
    St = maps:get(<<"state">>, B, null), Note = maps:get(<<"note">>, B, null),
    case lists:member(St, [<<"cleared">>, <<"confirmed">>]) andalso is_binary(Note) andalso Note =/= <<>> of
        false -> {error, 400, <<"bad_review">>, <<"state cleared|confirmed, and a note">>};
        true ->
            al_db:tx(fun(Q) ->
                case Q("UPDATE risk_flags SET state = $2, note = $3, reviewed_by = $4, reviewed_at = now() WHERE flag_id = $1 AND state = 'open'",
                       [Id, St, Note, Caller]) of
                    {ok, 1} -> ok = al_audit:log(Q, Caller, <<"risk.review">>, integer_to_binary(Id), null, #{state => St, note => Note}),
                               {ok, 200, #{flag_id => Id, state => St}};
                    _ -> {error, 409, <<"not_open">>, <<"no such open flag">>}
                end
            end)
    end.

who(Id) -> case al_participant:find(Id) of {ok, P} -> #{participant_id => Id, name => al_participant:name_of(P), type => maps:get(type, P)}; none -> null end.
to_int(N) when is_integer(N) -> N;
to_int(F) when is_float(F) -> round(F);
to_int(B) when is_binary(B) -> binary_to_integer(B).
