%%%-------------------------------------------------------------------
%%% @doc Poolboy worker holding one epgsql connection.
%%%
%%% Traps exits so a dropped backend connection takes down only this worker;
%%% poolboy replaces it and in-flight callers see an error rather than the
%%% pool degrading silently.
%%% @end
%%%-------------------------------------------------------------------
-module(al_db_worker).

-behaviour(gen_server).
-behaviour(poolboy_worker).

-export([start_link/1, conn/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {conn :: epgsql:connection()}).

-spec start_link(proplists:proplist()) -> {ok, pid()} | {error, term()}.
start_link(Args) ->
    gen_server:start_link(?MODULE, Args, []).

-spec conn(pid()) -> epgsql:connection().
conn(Worker) ->
    gen_server:call(Worker, conn, 5000).

init(Args) ->
    process_flag(trap_exit, true),
    Params = #{
        host     => proplists:get_value(host, Args, "localhost"),
        port     => proplists:get_value(port, Args, 5432),
        username => proplists:get_value(username, Args, "averato"),
        password => proplists:get_value(password, Args, ""),
        database => proplists:get_value(database, Args, "averato_avatar_dev"),
        timeout  => proplists:get_value(connect_timeout, Args, 5000)
    },
    case epgsql:connect(Params) of
        {ok, Conn} ->
            {ok, #state{conn = Conn}};
        {error, Reason} ->
            {stop, {db_connect_failed, Reason}}
    end.

handle_call(conn, _From, #state{conn = Conn} = State) ->
    {reply, Conn, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% epgsql links its connection process; if it dies, so does this worker.
handle_info({'EXIT', Conn, Reason}, #state{conn = Conn} = State) ->
    {stop, {db_connection_lost, Reason}, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{conn = Conn}) ->
    catch epgsql:close(Conn),
    ok.
