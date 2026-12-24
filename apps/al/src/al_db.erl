%%%-------------------------------------------------------------------
%%% @doc Postgres access: a poolboy pool of epgsql connections.
%%% `query/2' returns {ok, Rows} | {ok, Count} | {error, Reason}.
%%% `tx/1' runs Fun(Q) in one transaction, Q being query/2 on that
%%% connection; the transaction rolls back if Fun throws or returns
%%% {rollback, Result} (then Result is returned).
%%% @end
%%%-------------------------------------------------------------------
-module(al_db).

-export([child_spec/0, query/2, tx/1]).

-define(POOL, al_db_pool).

child_spec() ->
    Args = application:get_env(al, db, []),
    poolboy:child_spec(?POOL, [{name, {local, ?POOL}}, {worker_module, al_db_worker},
                               {size, proplists:get_value(pool_size, Args, 5)},
                               {max_overflow, proplists:get_value(pool_overflow, Args, 2)}], Args).

query(Sql, Params) ->
    poolboy:transaction(?POOL, fun(W) -> run(al_db_worker:conn(W), Sql, Params) end, 5000).

tx(Fun) ->
    poolboy:transaction(?POOL, fun(W) ->
        C = al_db_worker:conn(W),
        {ok, _, _} = epgsql:squery(C, "BEGIN"),
        try Fun(fun(Sql, Params) -> run(C, Sql, Params) end) of
            {rollback, R} -> _ = epgsql:squery(C, "ROLLBACK"), R;
            R -> {ok, _, _} = epgsql:squery(C, "COMMIT"), R
        catch Class:Reason:St ->
            _ = epgsql:squery(C, "ROLLBACK"),
            erlang:raise(Class, Reason, St)
        end
    end, 10000).

run(C, Sql, Params) ->
    case epgsql:equery(C, Sql, Params) of
        {ok, _Count, _Cols, Rows} -> {ok, Rows};
        {ok, _Cols, Rows} -> {ok, Rows};
        {ok, Count} -> {ok, Count};
        {error, Reason} -> {error, Reason}
    end.
