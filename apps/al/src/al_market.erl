%%%-------------------------------------------------------------------
%%% @doc The marketplace's escrow (MarketEscrow, no admin; docs/MARKET_FORMATS_v0.1.md
%%% §5): each step is an operation on the chain, signed by the party's own wallet,
%%% as transfers are. The Ledger only prepares it and records it; the chain holds the
%%% deal, the approvals and the payouts, and anyone can read them (deal/1).
%%%   open     the buyer: ref, seller_account, relay_account (or null), price, fee, lock_ms
%%%   pay      the buyer (the price) or the seller (the relay's fee as a bond): ref, amount
%%%   approve  a party: ref, outcome (release | refund)
%%%   dispute  the buyer, before the time lock
%%%   settle   anyone, once time has decided
%%%   cancel   the buyer or the seller, before the deal is held
%%% A deal is in one ring (market formats v0.4): open takes `ring' (AVER, the default, or AVERa, the Agent Ring's
%%% escrow and token); every later step goes to the escrow that holds the deal on chain. A `ring' sent with a later
%%% step is only checked against it (409 RING_NOT_THE_DEALS).
%%% @end
%%%-------------------------------------------------------------------
-module(al_market).
-export([act/3, deal/1]).

act(Action, B, Caller) ->
    Ref = maps:get(<<"ref">>, B, null),
    Pid = maps:get(<<"participant_id">>, B, null),
    Ring = maps:get(<<"ring">>, B, null),
    case {valid_ref(Ref), al_participant:find(Pid)} of
        _ when not (Ring =:= null orelse Ring =:= <<"AVER">> orelse Ring =:= <<"AVERa">>) ->
            {error, 400, <<"bad_ring">>, <<"ring: AVER or AVERa">>};
        {false, _} -> {error, 400, <<"bad_ref">>, <<"ref: 32 lowercase hex characters (the purchase's deal_ref)">>};
        {_, none} -> {error, 404, <<"participant_not_found">>, <<>>};
        {true, {ok, P}} ->
            %% An offer naming an account that has moved (off CompanyAuth): its AVER would go to the old, retired address.
            case [X || Action =:= <<"open">>, X <- [maps:get(<<"seller_account">>, B, null), maps:get(<<"relay_account">>, B, null)],
                       al_recovery:moved(X) =/= false] of
                [Old | _] -> {error, 409, <<"ACCOUNT_MOVED">>, <<"the offer names ", Old/binary, ", an account that has moved; ask for a new offer">>};
                [] -> step(Action, B, Ref, P, Caller)
            end
    end.

step(<<"open">>, B, Ref, P, Caller) ->
    case {account(maps:get(<<"seller_account">>, B, null)), relay(maps:get(<<"relay_account">>, B, null)),
          amount(maps:get(<<"price">>, B, null), 1), amount(maps:get(<<"fee">>, B, <<"0">>), 0), amount(maps:get(<<"lock_ms">>, B, null), 1)} of
        {_, _, _, {ok, Fee}, _} when Fee > 0 ->
            %% Payment Rings OD-5 (12 Dec 2026): a relay is compensated in kind, with introductions, never in money
            {error, 400, <<"relay_paid_in_money">>, <<"a relay is paid in introductions, not in money: fee must be 0 (OD-5)">>};
        {{ok, S}, {ok, R}, {ok, Price}, {ok, Fee}, {ok, Lock}} ->
            al_operation:start(market_open, P, undefined, Price, Ref, Caller,
                fun(_) -> ring(B, #{action => market_open, from => acct(P), ref => Ref, seller => S, relay => R,
                            price => integer_to_binary(Price), fee => integer_to_binary(Fee), lock_ms => integer_to_binary(Lock)}) end,
                fun(_, _) -> ok end);
        _ -> {error, 400, <<"bad_terms">>, <<"seller_account (ak_), relay_account (ak_ or null), price and fee in µAVER, lock_ms">>}
    end;
step(<<"pay">>, B, Ref, P, Caller) ->
    case amount(maps:get(<<"amount">>, B, null), 1) of
        {ok, Amt} -> al_operation:start(market_pay, P, undefined, Amt, Ref, Caller,
                         fun(_) -> ring(B, #{action => market_pay, from => acct(P), ref => Ref, amount => integer_to_binary(Amt)}) end, fun(_, _) -> ok end);
        error -> {error, 400, <<"bad_amount">>, <<"amount in µAVER">>}
    end;
step(<<"approve">>, B, Ref, P, Caller) ->
    case maps:get(<<"outcome">>, B, null) of
        O when O =:= <<"release">>; O =:= <<"refund">> ->
            al_operation:start(market_approve, P, undefined, null, Ref, Caller,
                fun(_) -> ring(B, #{action => market_approve, from => acct(P), ref => Ref, outcome => O}) end, fun(_, _) -> ok end);
        _ -> {error, 400, <<"bad_outcome">>, <<"outcome: release or refund">>}
    end;
step(A, B, Ref, P, Caller) when A =:= <<"dispute">>; A =:= <<"settle">>; A =:= <<"cancel">> ->
    Kind = binary_to_atom(<<"market_", A/binary>>),
    al_operation:start(Kind, P, undefined, null, Ref, Caller, fun(_) -> ring(B, #{action => Kind, from => acct(P), ref => Ref}) end, fun(_, _) -> ok end);
step(_, _, _, _, _) -> {error, 404, <<"not_found">>, <<"no such marketplace step">>}.

%% A deal, read from the chain: for any signed-in caller (the chain itself is readable by anyone).
deal(Ref) ->
    case valid_ref(Ref) andalso al_gateway:get("/v1/market/deals/" ++ binary_to_list(Ref)) of
        false -> {error, 400, <<"bad_ref">>, <<>>};
        {ok, D} -> {ok, 200, D};
        {error, S, C, D} -> {error, S, C, D}
    end.

valid_ref(R) -> is_binary(R) andalso byte_size(R) =:= 32 andalso re:run(R, "^[0-9a-f]{32}$") =/= nomatch.
account(<<"ak_", _/binary>> = A) when byte_size(A) < 80 -> {ok, A};
account(_) -> error.
relay(null) -> {ok, null};
relay(A) -> account(A).
amount(V, Min) when is_binary(V) -> case catch binary_to_integer(V) of N when is_integer(N), N >= Min -> {ok, N}; _ -> error end;
amount(V, Min) when is_integer(V), V >= Min -> {ok, V};
amount(_, _) -> error.
acct(#{account := A}) -> A.
%% the ring named by the caller, if any (open: the deal's ring; later steps: checked against the chain's)
ring(B, Op) -> case maps:get(<<"ring">>, B, null) of null -> Op; R -> Op#{ring => R} end.
