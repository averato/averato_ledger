%%%-------------------------------------------------------------------
%%% @doc Follows open operations to finality (spec §4.4, §11.3): every
%%% `follow_ms' it asks the gateway about each submitted or included
%%% transaction, and hands the outcome to al_operation (final -> journal +
%%% event). It also keeps the open operations from waiting for ever:
%%%   * an operation still waiting for a wallet's signature after
%%%     `sign_expiry_s' (the gateway forgets it after 15 minutes) expires;
%%%   * a submitted transaction the chain does not know after `lost_after_s'
%%%     (dropped, e.g. on an abandoned fork) fails, and is announced. Nothing
%%%     is reversed: the journal is written only at finality. A transaction
%%%     in a block is never failed for being slow -- after a halt it can
%%%     still become final;
%%%   * the chain not advancing for `halt_after_s' raises ledger.chain.halted,
%%%     and ledger.chain.resumed when it moves again.
%%% @end
%%%-------------------------------------------------------------------
-module(al_follower).
-behaviour(gen_server).

-export([start_link/0, run_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

run_now() -> gen_server:call(?MODULE, run, 60000).

init([]) ->
    erlang:send_after(application:get_env(al, follow_ms, 2000), self(), tick),
    {ok, #{height => undefined, since => now_s(), halted => false}}.

handle_call(run, _, S) ->
    case catch run(S) of
        #{} = S1 -> {reply, ok, S1};
        Err -> {reply, Err, S}
    end;
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(tick, S) ->
    S1 = case catch run(S) of
        #{} = New -> New;
        _ -> S
    end,
    erlang:send_after(application:get_env(al, follow_ms, 2000), self(), tick),
    {noreply, S1};
handle_info(_, S) -> {noreply, S}.

run(S) ->
    Lost = application:get_env(al, lost_after_s, 900),
    [case al_gateway:get("/v1/tx/" ++ binary_to_list(H)) of
         {ok, #{<<"status">> := <<"unknown">>}} when Age >= Lost -> al_operation:lost(Op);
         {ok, #{<<"status">> := St} = O} when St =/= <<"unknown">> -> al_operation:outcome(Op, O);
         _ -> ok
     end || {Op, H, Age} <- al_operation:open()],
    _ = al_operation:expire_unsigned(application:get_env(al, sign_expiry_s, 960)),
    %% The chain's height, every `halt_check_ms' (not every tick).
    Now = erlang:monotonic_time(millisecond),
    case Now - maps:get(checked, S, Now - 10000000) >= application:get_env(al, halt_check_ms, 10000) of
        true -> _ = (catch al_exchange:expire()), (chain_progress(S))#{checked => Now};
        false -> S
    end.

%% A height that does not move for `halt_after_s' is a halt (e.g. two of
%% the three clock nodes down, spec §4.1); announced once, and the resume.
chain_progress(#{height := Last, since := Since, halted := Halted} = S) ->
    case al_gateway:get("/v1/height") of
        {ok, #{<<"height">> := H}} when H =/= Last -> resumed(Halted, H), S#{height := H, since := now_s(), halted := false};
        {ok, _} ->
            case not Halted andalso now_s() - Since >= application:get_env(al, halt_after_s, 120) of
                true -> halted(Last, now_s() - Since), S#{halted := true};
                false -> S
            end;
        _ -> S
    end.

halted(H, For) ->
    ?LOG_WARNING("Averato Chain halted at height ~p for ~p s", [H, For]),
    event(<<"ledger.chain.halted">>, #{height => H, seconds => For}).

resumed(true, H) ->
    ?LOG_NOTICE("Averato Chain resumed at height ~p", [H]),
    event(<<"ledger.chain.resumed">>, #{height => H});
resumed(false, _) -> ok.

event(Type, Data) ->
    %% Health events go to the monitoring feed (`service.monitoring', TechUpgrade).
    al_db:tx(fun(Q) -> _ = al_outbox:emit(Q, Type, <<"chain:aver">>, [], <<"monitoring">>, Data), ok end).

now_s() -> erlang:system_time(second).
