%%%-------------------------------------------------------------------
%%% @doc The daily reconciliation (spec §11.2): once a day at
%%% `recon_hour_utc' (default 03), unless one already ran that day.
%%% Checked every minute; the run itself is al_recon:run/1.
%%% @end
%%%-------------------------------------------------------------------
-module(al_recon_scheduler).
-behaviour(gen_server).

-export([start_link/0, due/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    erlang:send_after(60000, self(), tick),
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    _ = (catch maybe_run()),
    erlang:send_after(60000, self(), tick),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

maybe_run() ->
    case due(calendar:universal_time()) of
        false -> ok;
        true ->
            {ok, [{Ran}]} = al_db:query("SELECT count(*) FROM reconciliations WHERE created_at >= date_trunc('day', now() AT TIME ZONE 'UTC') "
                                        "AT TIME ZONE 'UTC'", []),
            case Ran of
                0 -> #{ok := Ok} = al_recon:run(<<"system:daily">>),
                     ?LOG_NOTICE("daily reconciliation: ~p", [Ok]);
                _ -> ok
            end
    end.

%% From the configured hour (UTC) on, for the rest of that day.
due({_, {H, _, _}}) -> H >= application:get_env(al, recon_hour_utc, 3).
