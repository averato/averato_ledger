%%%-------------------------------------------------------------------
%%% @doc Automatic bill settlement (P-2, owner 19 Dec 2026). A consumer settles each cycle's electricity bill without
%%% signing every time, but only within what it allowed itself, in its own transactions:
%%%   * its standing instruction in AverToken: at most `max_per_period' of its own AVER per 30 days (0 withdraws it);
%%%   * for a household, its choice to let the rest come from its essential credit line.
%%% Every 10 minutes the Ledger asks the chain to settle each consumer with debt (EnergyMint.autosettle); the chain
%%% acts only once a cycle has closed with debt and within the instruction, and refuses otherwise (a dry run, no cost).
%%% @end
%%%-------------------------------------------------------------------
-module(al_autosettle).
-behaviour(gen_server).

-export([set/3, line/3, view/1, run/0]).
-export([start_link/0, init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

%% The consumer's own transaction: settle my bills from my AVER, at most this much (µAVER) per 30 days.
set(#{energy_role := <<"consumer">>} = P, B, Caller) ->
    case amount(maps:get(<<"max_per_period">>, B, null)) of
        error -> {error, 400, <<"bad_amount">>, <<"max_per_period: whole µAVER, 0 to withdraw">>};
        {ok, X} -> al_operation:start(autosettle_set, P, undefined, X, null, Caller,
                                      fun(_) -> #{action => autosettle_set, from => acct(P), max_per_period => integer_to_binary(X)} end,
                                      fun(_, _) -> ok end)
    end;
set(_, _, _) -> not_a_consumer().

%% A household's own transaction: let automatic settlement use its essential line for what its AVER does not cover.
line(#{energy_role := <<"consumer">>} = P, B, Caller) ->
    case maps:get(<<"use">>, B, null) of
        U when is_boolean(U) -> al_operation:start(autosettle_line, P, undefined, null, null, Caller,
                                                   fun(_) -> #{action => autosettle_line, from => acct(P), use => U} end,
                                                   fun(_, _) -> ok end);
        _ -> {error, 400, <<"bad_use">>, <<"use: true or false">>}
    end;
line(_, _, _) -> not_a_consumer().

%% The consumer's instruction as the chain holds it.
view(#{account := A, energy_role := <<"consumer">>}) ->
    case al_gateway:get("/v1/energy/autosettle/" ++ binary_to_list(A)) of
        {ok, M} -> {ok, 200, M};
        {error, S, C, D} -> {error, S, C, D}
    end;
view(_) -> not_a_consumer().

%% Each consumer with debt: the chain settles what is due and allowed. Recorded only when something was settled.
run() ->
    {ok, Rows} = al_db:query("SELECT participant_id::text, account FROM participants WHERE energy_role = 'consumer' "
                             "AND account IS NOT NULL", []),
    lists:foldl(fun({Id, A}, N) ->
        case al_recon:debt(A) > 0 of
            false -> N;
            true ->
                Op = al_util:uuid(),
                case al_gateway:post("/v1/energy/autosettle", #{account => A, ref => Op}) of
                    {ok, Outcome} ->
                        {ok, 1} = al_db:query("INSERT INTO operations (operation_id, kind, participant_id, purpose, state, caller) "
                                              "VALUES ($1::text::uuid, 'autosettle', $2::text::uuid, 'automatic settlement', "
                                              "'submitted', 'system:autosettle')", [Op, Id]),
                        al_operation:outcome(Op, Outcome),
                        %% the amount settled, from the chain's own event: own AVER plus what the line covered
                        case [int(B) + int(Cr) || #{<<"name">> := <<"SettledWithCredit">>, <<"args">> := [_, B, Cr]}
                                                                              <- maps:get(<<"events">>, Outcome, [])] of
                            [Amt | _] -> {ok, _} = al_db:query("UPDATE operations SET amount = $2 WHERE operation_id = $1::text::uuid", [Op, Amt]);
                            [] -> ok
                        end,
                        N + 1;
                    _ -> N                                      % nothing due or nothing allowed: no record
                end
        end
    end, 0, Rows).

%% -- the scheduler -------------------------------------------------------------------------------------------------

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) -> erlang:send_after(interval(), self(), tick), {ok, #{}}.
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(tick, S) ->
    _ = (catch al_bulk:sweep()),                   % funded bulk payments not yet paid out
    _ = (catch al_payroll:due()),                  % this month's payroll runs, the firms told
    _ = (catch al_recovery:sweep()),               % recoveries finished after their wait
    _ = (catch al_recovery:watch()),               % any account key changed outside the Ledger
    case catch run() of
        N when is_integer(N), N > 0 -> ?LOG_NOTICE("automatic settlement: ~p consumers settled", [N]);
        _ -> ok
    end,
    erlang:send_after(interval(), self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

interval() -> application:get_env(al, autosettle_ms, 600000).

amount(N) when is_integer(N), N >= 0 -> {ok, N};
amount(B) when is_binary(B) -> case catch binary_to_integer(B) of N when is_integer(N), N >= 0 -> {ok, N}; _ -> error end;
amount(_) -> error.
acct(#{account := A}) -> A.
int(N) when is_integer(N) -> N;
int(B) when is_binary(B) -> binary_to_integer(B).
not_a_consumer() -> {error, 400, <<"not_a_consumer">>, <<"automatic settlement is for a registered electricity consumer">>}.
