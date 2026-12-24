%%%-------------------------------------------------------------------
%%% @doc The policy (docs/AVERATO_LEDGER_SPEC.md §7, §8): versioned rules.
%%%   * credit: a funded pool pays a participant for a business event, e.g.
%%%     GeoGame's pool (funded by food producers) pays a player for a relay.
%%%     Pools create nothing: a credit needs the AVER to be in the pool.
%%%   * charge: a participant pays the rule's beneficiary for a service,
%%%     signed by its wallet (or at once for an agent's held key).
%%% Applying a rule checks, in one locked transaction: the rule is in force,
%%% the caller is the rule's source, the participant is eligible, its daily
%%% and monthly limits, the rule's monthly budget, and that the business
%%% event (source_ref) was not paid before. R1: no rule refers to money.
%%% @end
%%%-------------------------------------------------------------------
-module(al_policy).

-export([propose/2, list/0, credit/2, charge/2]).

-define(COLS, "rule_id, version, effect, account_id::text, amount::text, amount_per_unit::text, max_quantity, eligible, "
              "per_participant_day::text, per_participant_month::text, budget_month::text, source, valid_from, valid_to, created_by").
-define(TYPES, [<<"company">>, <<"person">>, <<"agent">>, <<"machine">>, <<"service">>, <<"pool">>]).

%%--------------------------------------------------------------------
%% Rules (platform admin)

%% A new version of a rule, in force from `valid_from' (default: now).
propose(B, Caller) ->
    case validate(B) of
        {ok, R} ->
            al_db:tx(fun(Q) ->
                {ok, _} = Q("SELECT pg_advisory_xact_lock(hashtext($1))", [maps:get(rule_id, R)]),
                {ok, [{V}]} = Q("SELECT COALESCE(max(version), 0) + 1 FROM policy_rules WHERE rule_id = $1", [maps:get(rule_id, R)]),
                {ok, 1} = Q("INSERT INTO policy_rules (rule_id, version, effect, account_id, amount, amount_per_unit, max_quantity, eligible, "
                            "per_participant_day, per_participant_month, budget_month, source, valid_from, valid_to, created_by) "
                            "VALUES ($1, $2, $3, $4::text::uuid, $5, $6, $7, $8, $9, $10, $11, $12, "
                            "COALESCE($13::text::timestamptz, now()), $14::text::timestamptz, $15)",
                            [maps:get(K, R) || K <- [rule_id]] ++ [V | [maps:get(K, R) || K <- [effect, account_id, amount, amount_per_unit,
                             max_quantity, eligible, per_day, per_month, budget, source, valid_from, valid_to]]] ++ [Caller]),
                {ok, [Row]} = Q("SELECT " ?COLS " FROM policy_rules WHERE rule_id = $1 AND version = $2", [maps:get(rule_id, R), V]),
                Rule = to_map(Row),
                _ = al_outbox:emit(Q, <<"ledger.policy.changed">>, <<"rule:", (maps:get(rule_id, R))/binary>>, [], null, Rule),
                ok = al_audit:log(Q, Caller, <<"policy.rule">>, maps:get(rule_id, R), null, Rule),
                {ok, 201, Rule}
            end);
        Err -> Err
    end.

%% The rules in force now: the latest version of each.
list() ->
    {ok, Rows} = al_db:query("SELECT DISTINCT ON (rule_id) " ?COLS " FROM policy_rules WHERE valid_from <= now() "
                             "AND (valid_to IS NULL OR valid_to > now()) ORDER BY rule_id, version DESC", []),
    [to_map(R) || R <- Rows].

in_force(Q, RuleId) ->
    case Q("SELECT DISTINCT ON (rule_id) " ?COLS " FROM policy_rules WHERE rule_id = $1 AND valid_from <= now() "
           "AND (valid_to IS NULL OR valid_to > now()) ORDER BY rule_id, version DESC", [RuleId]) of
        {ok, [Row]} -> {ok, to_map(Row)};
        {ok, []} -> none
    end.

%%--------------------------------------------------------------------
%% Applying rules

credit(B, Caller) -> apply_rule(<<"credit">>, B, Caller).
charge(B, Caller) -> apply_rule(<<"charge">>, B, Caller).

apply_rule(Effect, B, Caller) ->
    RuleId = maps:get(<<"rule_id">>, B, null), Ref = maps:get(<<"source_ref">>, B, null),
    case {is_binary(RuleId), is_binary(Ref) andalso byte_size(Ref) =< 200, al_participant:find(maps:get(<<"participant_id">>, B, <<>>))} of
        {true, true, {ok, P}} ->
            case in_force(fun al_db:query/2, RuleId) of
                {ok, #{effect := Effect} = Rule} -> apply_rule(Rule, P, Ref, maps:get(<<"quantity">>, B, 1), Caller);
                {ok, _} -> {error, 400, <<"wrong_effect">>, <<"this rule is not a ", Effect/binary>>};
                none -> {error, 404, <<"rule_not_in_force">>, <<"no such rule in force">>}
            end;
        {_, _, none} -> {error, 404, <<"participant_not_found">>, <<"no such participant">>};
        _ -> {error, 400, <<"bad_application">>, <<"rule_id, participant_id and source_ref (at most 200 characters) are needed">>}
    end.

apply_rule(#{rule_id := RuleId, version := V, account_id := AccountId, effect := Effect} = Rule,
           #{participant_id := PId, type := T} = P, Ref, Qty, Caller) ->
    %% A credit only from its source service (or an admin); a charge also
    %% from the paying participant's own company (checked in al_api), but
    %% never from another service.
    Source = maps:get(source, Rule),
    IsService = binary:match(Caller, <<"service:">>) =:= {0, 8},
    SourceOk = Source =:= null orelse Caller =:= <<"service:", Source/binary>> orelse binary:match(Caller, <<"admin:">>) =:= {0, 6}
               orelse (Effect =:= <<"charge">> andalso not IsService),
    case {SourceOk,
          lists:member(T, maps:get(eligible, Rule)), amount_of(Rule, Qty)} of
        {false, _, _} -> {error, 403, <<"not_the_rules_source">>, <<"only ", Source/binary, " applies this rule">>};
        {_, false, _} -> {error, 403, <<"not_eligible">>, <<"this participant type is not eligible for this rule">>};
        {_, _, error} -> {error, 400, <<"bad_quantity">>, <<"quantity must be a positive integer within the rule's maximum">>};
        {true, true, {ok, Amt}} ->
            case existing(RuleId, Ref) of
                {ok, PId, Op} -> {ok, 200, al_operation:view(Op)};
                {ok, _, _} -> {error, 409, <<"source_ref_used">>, <<"this business event was already paid to someone else">>};
                none ->
                    {ok, Account} = al_participant:find(AccountId),
                    {Payer, Payee} = case Effect of <<"credit">> -> {Account, P}; <<"charge">> -> {P, Account} end,
                    Hook = fun(Q, Op) -> check_and_record(Q, Rule, P, Payer, Ref, Amt, Op) end,
                    Kind = binary_to_atom(Effect),
                    al_operation:start(Kind, Payer, Payee, Amt, <<RuleId/binary, " v", (integer_to_binary(V))/binary>>, Caller,
                                       fun(Op) -> #{action => transfer, from => maps:get(account, Payer), to => maps:get(account, Payee),
                                                    amount => integer_to_binary(Amt), ref => Op} end, Hook)
            end
    end.

%% Inside the operation's transaction, one rule at a time.
check_and_record(Q, #{rule_id := RuleId, version := V} = Rule, #{participant_id := PId}, Payer, Ref, Amt, Op) ->
    {ok, _} = Q("SELECT pg_advisory_xact_lock(hashtext($1))", [RuleId]),
    Sum = fun(Sql, Args) -> {ok, [{S}]} = Q(Sql, Args), binary_to_integer(S) end,
    Day = Sum("SELECT COALESCE(sum(amount), 0)::text FROM rule_applications WHERE rule_id = $1 AND participant_id = $2::text::uuid "
              "AND created_at >= date_trunc('day', now())", [RuleId, PId]),
    Month = Sum("SELECT COALESCE(sum(amount), 0)::text FROM rule_applications WHERE rule_id = $1 AND participant_id = $2::text::uuid "
                "AND created_at >= date_trunc('month', now())", [RuleId, PId]),
    Spent = Sum("SELECT COALESCE(sum(amount), 0)::text FROM rule_applications WHERE rule_id = $1 AND created_at >= date_trunc('month', now())",
                [RuleId]),
    Within = fun(_, null) -> true; (X, Max) -> X + Amt =< binary_to_integer(Max) end,
    Available = available(Q, Payer),
    case {Within(Day, maps:get(per_participant_day, Rule)), Within(Month, maps:get(per_participant_month, Rule)),
          Within(Spent, maps:get(budget_month, Rule)), maps:get(effect, Rule) =/= <<"credit">> orelse Available >= Amt} of
        {false, _, _, _} -> {error, 429, <<"daily_limit_reached">>, <<"this participant reached the rule's daily limit">>};
        {_, false, _, _} -> {error, 429, <<"monthly_limit_reached">>, <<"this participant reached the rule's monthly limit">>};
        {_, _, false, _} ->
            _ = al_outbox:emit(Q, <<"ledger.budget.exhausted">>, <<"rule:", RuleId/binary>>, [], null, #{rule_id => RuleId, version => V}),
            {error, 409, <<"budget_exhausted">>, <<"the rule's monthly budget is spent">>};
        {_, _, _, false} -> {error, 409, <<"pool_empty">>, <<"the pool does not hold enough AVER; pools create nothing, they are funded by transfers">>};
        {true, true, true, true} ->
            {ok, 1} = Q("UPDATE operations SET rule_id = $2, rule_version = $3 WHERE operation_id = $1::text::uuid", [Op, RuleId, V]),
            {ok, 1} = Q("INSERT INTO rule_applications (rule_id, version, source_ref, participant_id, amount, operation_id) "
                        "VALUES ($1, $2, $3, $4::text::uuid, $5, $6::text::uuid)", [RuleId, V, Ref, PId, Amt, Op]),
            ok
    end.

%% A pool's final balance less what is already on its way out.
available(Q, #{account := A, participant_id := Id}) ->
    {ok, [{Bal}]} = Q("SELECT COALESCE(sum(delta), 0)::text FROM journal WHERE ledger_account = $1", [A]),
    {ok, [{Out}]} = Q("SELECT COALESCE(sum(amount), 0)::text FROM operations WHERE participant_id = $1::text::uuid "
                      "AND kind IN ('transfer', 'settle', 'credit', 'charge') AND state IN ('awaiting_signature', 'submitted', 'included')",
                      [Id]),
    binary_to_integer(Bal) - binary_to_integer(Out).

existing(RuleId, Ref) ->
    case al_db:query("SELECT participant_id::text, operation_id::text FROM rule_applications WHERE rule_id = $1 AND source_ref = $2",
                     [RuleId, Ref]) of
        {ok, [{P, Op}]} -> {ok, P, Op};
        {ok, []} -> none
    end.

amount_of(#{amount := A}, _) when A =/= null -> {ok, binary_to_integer(A)};
amount_of(#{amount_per_unit := U, max_quantity := Max}, Qty) when is_integer(Qty), Qty >= 1, (Max =:= null orelse Qty =< Max) ->
    {ok, binary_to_integer(U) * Qty};
amount_of(_, _) -> error.

%%--------------------------------------------------------------------
%% Validation

validate(B) ->
    Money = [K || K <- maps:keys(B), re:run(K, "price|eur|euro|currency|fiat|usd|bgn|money|cash", [caseless]) =/= nomatch],
    RuleId = maps:get(<<"rule_id">>, B, null),
    Effect = maps:get(<<"effect">>, B, null),
    Account = case maps:get(<<"account_id">>, B, null) of
        null -> none;
        Id -> al_participant:find(Id)
    end,
    Eligible = maps:get(<<"eligible">>, B, []),
    Amount = opt_pos(maps:get(<<"amount">>, B, null)), PerUnit = opt_pos(maps:get(<<"amount_per_unit">>, B, null)),
    Limits = [opt_pos(maps:get(K, B, null)) || K <- [<<"per_participant_day">>, <<"per_participant_month">>, <<"budget_month">>]],
    if
        Money =/= [] -> {error, 400, <<"money_in_rule">>, <<"R1: a rule may not refer to money (", (hd(Money))/binary, ")">>};
        not is_binary(RuleId) -> {error, 400, <<"bad_rule">>, <<"rule_id is needed">>};
        Effect =/= <<"credit">>, Effect =/= <<"charge">> -> {error, 400, <<"bad_rule">>, <<"effect is credit or charge">>};
        not is_list(Eligible); Eligible =:= [] -> {error, 400, <<"bad_rule">>, <<"eligible: a list of participant types">>};
        Amount =:= bad; PerUnit =:= bad -> {error, 400, <<"bad_rule">>, <<"amounts are positive integers of µAVER">>};
        (Amount =:= null) =:= (PerUnit =:= null) -> {error, 400, <<"bad_rule">>, <<"either amount or amount_per_unit">>};
        true ->
            case {lists:all(fun(T) -> lists:member(T, ?TYPES) end, Eligible), lists:member(bad, Limits), Account} of
                {false, _, _} -> {error, 400, <<"bad_rule">>, <<"unknown participant type in eligible">>};
                {_, true, _} -> {error, 400, <<"bad_rule">>, <<"limits and budgets are positive integers of µAVER">>};
                {_, _, none} -> {error, 400, <<"bad_rule">>, <<"account_id: the pool (credit) or beneficiary (charge) participant">>};
                {_, _, {ok, #{type := AT}}} when Effect =:= <<"credit">>, AT =/= <<"pool">> ->
                    {error, 400, <<"bad_rule">>, <<"a credit is paid from a pool">>};
                {_, _, {ok, #{participant_id := AId}}} ->
                    [Day, Month, Budget] = Limits,
                    {ok, #{rule_id => RuleId, effect => Effect, account_id => AId, amount => Amount, amount_per_unit => PerUnit,
                           max_quantity => maps:get(<<"max_quantity">>, B, null), eligible => Eligible, per_day => Day, per_month => Month,
                           budget => Budget, source => maps:get(<<"source">>, B, null), valid_from => maps:get(<<"valid_from">>, B, null),
                           valid_to => maps:get(<<"valid_to">>, B, null)}}
            end
    end.

opt_pos(null) -> null;
opt_pos(N) when is_integer(N), N > 0 -> N;
opt_pos(_) -> bad.

to_map({Id, V, E, Acc, A, U, Max, El, D, M, Bu, S, F, T, By}) ->
    #{rule_id => Id, version => V, effect => E, account_id => Acc, amount => A, amount_per_unit => U, max_quantity => Max,
      eligible => El, per_participant_day => D, per_participant_month => M, budget_month => Bu, source => S,
      valid_from => al_util:ts(F), valid_to => al_util:ts(T), created_by => By}.
