%%%-------------------------------------------------------------------
%%% @doc Monthly statements (P-4, owner 20 Dec 2026) for people and firms alike: a month's movements on an account's
%%% AVER, from the journal (final movements only, as the chain confirmed them), with the opening and closing balance
%%% and, for an electricity consumer, the energy owed. As JSON, CSV or PDF. Months are calendar months in Bulgarian
%%% time (Europe/Sofia); the current month is provisional. A closed month's statement never changes, and its
%%% fingerprint (SHA-256 of its CSV) lets anyone it is given to compare it with the Ledger's.
%%% @end
%%%-------------------------------------------------------------------
-module(al_statement).
-export([months/1, month/2, csv/1, pdf/1]).

-define(TZ, "Europe/Sofia").

%% The months with movements, newest first, and the current month.
months(#{account := null}) -> #{months => []};
months(#{account := A}) ->
    {ok, Rows} = al_db:query("SELECT DISTINCT to_char(created_at AT TIME ZONE '" ?TZ "', 'YYYY-MM') FROM journal "
                             "WHERE ledger_account IN ($1, 'energy.debt:' || $1) ORDER BY 1 DESC", [A]),
    Now = current(),
    Ms = [M || {M} <- Rows],
    #{months => [#{month => M, provisional => M =:= Now} || M <- lists:usort(fun(X, Y) -> X >= Y end, [Now | Ms])]}.

%% One month's statement.
month(#{account := null}, _) -> {error, 404, <<"no_account">>, <<"this participant has no AVER account">>};
month(#{account := A} = P, Month) ->
    case valid(Month) of
        false -> {error, 400, <<"bad_month">>, <<"month: YYYY-MM, not in the future">>};
        true ->
            Start = <<Month/binary, "-01">>,
            Bal = fun(Acct, Before) ->
                {ok, [{S}]} = al_db:query("SELECT COALESCE(sum(delta), 0)::text FROM journal WHERE ledger_account = $1 "
                                          "AND created_at < ($2::text::date + $3::text::interval)::timestamp AT TIME ZONE '" ?TZ "'",
                                          [Acct, Start, Before]),
                binary_to_integer(S)
            end,
            Debt = <<"energy.debt:", A/binary>>,
            {ok, Rows} = al_db:query(
                "SELECT o.operation_id::text, o.kind, o.participant_id::text, o.counterparty_id::text, o.purpose, o.rule_id, o.tx_hash, "
                "  to_char(max(j.created_at) AT TIME ZONE '" ?TZ "', 'YYYY-MM-DD HH24:MI'), "
                "  COALESCE(sum(j.delta) FILTER (WHERE j.ledger_account = $1), 0)::text, "
                "  COALESCE(sum(j.delta) FILTER (WHERE j.ledger_account = $2), 0)::text "
                "FROM journal j JOIN operations o USING (operation_id) "
                "WHERE j.ledger_account IN ($1, $2) "
                "  AND j.created_at >= $3::text::date::timestamp AT TIME ZONE '" ?TZ "' "
                "  AND j.created_at < ($3::text::date + interval '1 month')::timestamp AT TIME ZONE '" ?TZ "' "
                "GROUP BY o.operation_id ORDER BY max(j.created_at), min(j.line_id)",
                [A, Debt, Start]),
            Open = Bal(A, <<"0 days">>),
            {Lines, Close} = lists:mapfoldl(fun(R, Run) -> line(P, R, Run) end, Open, Rows),
            Lines1 = [L || L = #{amount := Am, energy_debt_change := D} <- Lines, Am =/= 0 orelse D =/= 0],
            In = lists:sum([X || #{amount := X} <- Lines1, X > 0]),
            Out = lists:sum([X || #{amount := X} <- Lines1, X < 0]),
            DebtOpen = Bal(Debt, <<"0 days">>), DebtClose = Bal(Debt, <<"1 month">>),
            S = #{participant_id => maps:get(participant_id, P), name => al_participant:name_of(P), type => maps:get(type, P),
                  account => A, month => Month, timezone => <<?TZ>>, provisional => Month =:= current(),
                  opening_balance => Open, received => In, paid => Out, closing_balance => Close,
                  energy_owed_opening => DebtOpen, energy_owed_closing => DebtClose,
                  energy => DebtOpen =/= 0 orelse DebtClose =/= 0 orelse lists:any(fun(#{energy_debt_change := D}) -> D =/= 0 end, Lines1),
                  lines => Lines1, generated_at => al_util:ts(calendar:universal_time())},
            {ok, S#{fingerprint => fingerprint(S)}}
    end.

line(#{participant_id := Me}, {Op, Kind, Payer, Payee, Purpose, Rule, Tx, At, Delta, DebtD}, Run) ->
    D = binary_to_integer(Delta),
    Role = if Payer =:= Me -> payer; Payee =:= Me -> payee; D > 0 -> payee; true -> payer end,
    Other = case Role of payer when Payee =/= Me -> Payee; payee when Payer =/= Me -> Payer; _ -> null end,
    Cp = case al_activity:counterparty(Other, Me) of null -> null; #{name := N} -> N end,
    {#{operation_id => Op, at => At, kind => Kind, title => al_activity:title(Kind, Role, D, Kind =:= <<"reading">> andalso D > 0, Rule),
       counterparty => Cp, purpose => Purpose, amount => D, balance => Run + D,
       energy_debt_change => binary_to_integer(DebtD), tx_hash => Tx}, Run + D}.

%% -- CSV --------------------------------------------------------------------------------------------------------------

csv(#{month := M, opening_balance := O, closing_balance := C, lines := Ls}) ->
    Head = <<"date,operation_id,kind,description,counterparty,purpose,amount_aver,balance_aver,energy_owed_change_kwh,tx_hash\r\n">>,
    Row = fun(Fs) -> [lists:join(",", [cell(F) || F <- Fs]), "\r\n"] end,
    iolist_to_binary([Head,
        Row([<<M/binary, "-01">>, <<>>, <<"opening_balance">>, <<"Opening balance">>, <<>>, <<>>, <<>>, aver(O), <<>>, <<>>]),
        [Row([At, Op, K, T, nz(Cp), nz(Pu), aver(Am), aver(B), case D of 0 -> <<>>; _ -> aver(D) end, nz(Tx)])
         || #{at := At, operation_id := Op, kind := K, title := T, counterparty := Cp, purpose := Pu, amount := Am, balance := B,
              energy_debt_change := D, tx_hash := Tx} <- Ls],
        Row([<<M/binary, "-end">>, <<>>, <<"closing_balance">>, <<"Closing balance">>, <<>>, <<>>, <<>>, aver(C), <<>>, <<>>])]).

cell(B) ->
    case binary:match(B, [<<",">>, <<"\"">>, <<"\n">>, <<"\r">>]) of
        nomatch -> B;
        _ -> [$", binary:replace(B, <<"\"">>, <<"\"\"">>, [global]), $"]
    end.

fingerprint(S) -> binary:encode_hex(crypto:hash(sha256, csv(S)), lowercase).

%% -- PDF --------------------------------------------------------------------------------------------------------------

-define(L, 40).          % left margin
-define(R, 555).         % right edge
-define(AMT, 445).       % the amount column's right edge
-define(DESC, 118).      % the description column

pdf(S = #{name := Name, account := A, month := M, provisional := Prov, lines := Ls, fingerprint := Fp}) ->
    Sum = summary_rows(S),
    Header = [{text, ?L, 800, 16, <<"Averato: account statement">>},
              {text, ?L, 780, 11, Name},
              {text, ?L, 766, 8, <<"Account ", A/binary>>, 0.35},
              {text, ?L, 750, 10, <<(month_name(M))/binary, "   (times are Bulgarian time)",
                                    (case Prov of true -> <<"   PROVISIONAL: the month is not over">>; false -> <<>> end)/binary>>}]
             ++ lists:append([[{text, ?L, Y, 10, K}, {text, ?AMT - al_pdf:width(V, 10), Y, 10, V}]
                              || {{K, V}, Y} <- lists:zip(Sum, lists:seq(726, 726 - 16 * (length(Sum) - 1), -16))]),
    First = 726 - 16 * length(Sum) - 12,
    Pages = paginate(lists:append([entry(L) || L <- Ls]), First - 18, 780 - 18, []),
    N = length(Pages),
    al_pdf:render(
      [(case P of 1 -> Header; _ -> [{text, ?L, 800, 9, <<Name/binary, ", ", (month_name(M))/binary, " (continued)">>, 0.35}] end)
       ++ table_head(case P of 1 -> First; _ -> 780 end) ++ Body
       ++ [{rule, ?L, 40, ?R, 40, 0.4},
           {text, ?L, 29, 7, <<"Final movements as confirmed by Averato Chain. Amounts in AVER (1 AVER = 1 kWh).">>, 0.35},
           {text, ?L, 19, 7, <<"Fingerprint (SHA-256 of this statement's CSV): ", Fp/binary>>, 0.35},
           {text, ?R - al_pdf:width(<<"Page 99 / 99">>, 7), 29, 7, iolist_to_binary(io_lib:format("Page ~B / ~B", [P, N])), 0.35}]
       || {P, Body} <- lists:zip(lists:seq(1, N), Pages)]).

summary_rows(#{opening_balance := O, received := I, paid := Pd, closing_balance := C, energy := E,
               energy_owed_opening := DO, energy_owed_closing := DC}) ->
    [{<<"Opening balance">>, aver(O)}, {<<"Received">>, aver(I)}, {<<"Paid">>, aver(Pd)}, {<<"Closing balance">>, aver(C)}]
    ++ case E of
           true -> [{<<"Energy owed at the start (kWh)">>, aver(DO)}, {<<"Energy owed at the end (kWh)">>, aver(DC)}];
           false -> []
       end.

table_head(Y) ->
    [{text, ?L, Y, 8, <<"Date">>, 0.35}, {text, ?DESC, Y, 8, <<"Description">>, 0.35},
     {text, ?AMT - al_pdf:width(<<"Amount">>, 8), Y, 8, <<"Amount">>, 0.35},
     {text, ?R - al_pdf:width(<<"Balance">>, 8), Y, 8, <<"Balance">>, 0.35},
     {rule, ?L, Y - 5, ?R, Y - 5, 0.4}].

%% One movement: two rows (what, then who and why), as {Height, fun(Y) -> items}.
entry(#{at := At, title := T, counterparty := Cp, purpose := Pu, amount := Am, balance := B, energy_debt_change := D, tx_hash := Tx}) ->
    Amount = case Am of 0 -> <<>>; _ -> signed(Am) end,
    Second = iolist_to_binary(lists:join(<<"  ·  "/utf8>>,
               [X || X <- [Cp, Pu, case D of 0 -> null; _ -> <<"energy owed ", (signed(D))/binary, " kWh">> end,
                           case Tx of null -> null; _ -> <<"tx ", (binary:part(Tx, 0, min(14, byte_size(Tx))))/binary, "…"/utf8>> end],
                     X =/= null, X =/= <<>>])),
    [{24, fun(Y) ->
        [{text, ?L, Y, 8, At}, {text, ?DESC, Y, 9, al_pdf:fit(T, 9, ?AMT - ?DESC - 70)},
         {text, ?AMT - al_pdf:width(Amount, 9), Y, 9, Amount},
         {text, ?R - al_pdf:width(aver(B), 9), Y, 9, aver(B)}]
        ++ [{text, ?DESC, Y - 10, 7, al_pdf:fit(Second, 7, ?R - ?DESC), 0.4} || Second =/= <<>>]
    end}].

paginate([], _, _, Acc) -> [lists:reverse(Acc)];
paginate(Rows, Y, Top, Acc) ->
    case Rows of
        [{H, F} | Rest] when Y - H >= 50 -> paginate(Rest, Y - H, Top, lists:reverse(F(Y)) ++ Acc);
        [_ | _] -> [lists:reverse(Acc) | paginate(Rows, Top, Top, [])]
    end.

%% -- helpers ---------------------------------------------------------------------------------------------------------

%% µAVER as AVER: at least two decimals, up to six.
aver(N) ->
    Sign = case N < 0 of true -> <<"-">>; false -> <<>> end,
    A = abs(N),
    Frac = string:trim(io_lib:format("~6..0B", [A rem 1000000]), trailing, "0"),
    F = case length(Frac) < 2 of true -> string:left(Frac, 2, $0); false -> Frac end,
    iolist_to_binary([Sign, integer_to_list(A div 1000000), ".", F]).

signed(N) when N > 0 -> <<"+", (aver(N))/binary>>;
signed(N) -> aver(N).

nz(null) -> <<>>;
nz(B) -> B.

valid(<<Y:4/binary, "-", Mo:2/binary>> = M) ->
    case {catch binary_to_integer(Y), catch binary_to_integer(Mo)} of
        {YY, MM} when is_integer(YY), is_integer(MM), YY >= 2020, MM >= 1, MM =< 12 -> M =< current();
        _ -> false
    end;
valid(_) -> false.

current() ->
    {ok, [{M}]} = al_db:query("SELECT to_char(now() AT TIME ZONE '" ?TZ "', 'YYYY-MM')", []),
    M.

month_name(<<Y:4/binary, "-", Mo:2/binary>>) ->
    Names = {"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"},
    iolist_to_binary([element(binary_to_integer(Mo), Names), " ", Y]).
