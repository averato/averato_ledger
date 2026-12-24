%%%-------------------------------------------------------------------
%%% @doc A person opens its own company from the Messenger (P-10, owner 20 Dec 2026). The company is a participant of
%%% its own, with an account on FirmAuth signed at first by the person's own wallet (1 of 1, so the person signs for
%%% it from its phone), and the person as its owner (al_members). The owner may then add members and require 2 of 3
%%% signers (al_recovery:set_signers). The company's number (EIK) is the person's statement until a platform admin
%%% verifies it (KYB; the legal rules for it are still open): every view says whether it is verified.
%%% @end
%%%-------------------------------------------------------------------
-module(al_company).
-export([open/3, view/1, verify/2, set_address/3]).

-define(MAX_PER_PERSON, 5).

open(#{participant_id := Me, type := <<"person">>, eth_address := Eth}, B, Caller) when Eth =/= null ->
    Name = text(maps:get(<<"name">>, B, null), 200),
    Eik = case maps:get(<<"eik">>, B, null) of null -> null; E -> eik(E) end,
    Addr = case maps:get(<<"address">>, B, null) of A when is_binary(A), byte_size(A) =< 400 -> A; _ -> null end,
    {ok, [{Owned}]} = al_db:query("SELECT count(*) FROM companies WHERE opened_by = $1::text::uuid", [Me]),
    case {Name, Eik} of
        {null, _} -> {error, 400, <<"bad_name">>, <<"name: the company's legal name, 1 to 200 characters">>};
        {_, bad} -> {error, 400, <<"bad_eik">>, <<"eik: the company's number (BULSTAT/EIK), 9 or 13 digits">>};
        _ when Owned >= ?MAX_PER_PERSON -> {error, 409, <<"too_many_companies">>, <<"at most 5 companies opened by one person">>};
        _ ->
            case Eik =/= null andalso al_db:query("SELECT 1 FROM companies WHERE eik = $1", [Eik]) of
                {ok, [_]} -> {error, 409, <<"eik_taken">>, <<"a company with this number is already registered">>};
                _ ->
                    Merchant = al_util:uuid(),
                    case al_participant:create(#{<<"type">> => <<"company">>, <<"display_name">> => Name, <<"eth_address">> => Eth,
                                                 <<"merchant_id">> => Merchant,
                                                 <<"external_id">> => <<"company:", (case Eik of null -> al_util:uuid(); _ -> Eik end)/binary>>}, Caller) of
                        {ok, 201, #{participant_id := Co} = P} ->
                            {ok, 1} = al_db:query("INSERT INTO companies (participant_id, eik, opened_by, address) VALUES ($1::text::uuid, $2, $3::text::uuid, $4)", [Co, Eik, Me, Addr]),
                            {ok, 201, _} = al_members:add(P, #{<<"person_id">> => Me, <<"role">> => <<"owner">>}, Caller),
                            {ok, 201, (view(Co))#{note => <<"The company signs with your wallet for now; add members and require 2 of 3 signers in its settings.">>}};
                        Err -> Err
                    end
            end
    end;
open(#{type := <<"person">>}, _, _) -> {error, 400, <<"no_wallet">>, <<"open your own AVER account first">>};
open(_, _, _) -> {error, 403, <<"not_a_person">>, <<"a person opens a company from its own session">>}.

view(Co) ->
    {ok, P} = al_participant:find(Co),
    {Eik, Verified, Addr} = case al_db:query("SELECT eik, verified, address FROM companies WHERE participant_id = $1::text::uuid", [Co]) of
                                {ok, [{E, V, A}]} -> {E, V, A};
                                _ -> {null, null, null}            % opened by the platform, not by a person
                            end,
    #{participant_id => Co, name => al_participant:name_of(P), account => maps:get(account, P), eik => Eik, verified => Verified, address => Addr}.

%% The company's registered address (its owner, or a platform admin).
set_address(Co, Addr, Caller) when is_binary(Addr), byte_size(Addr) > 0, byte_size(Addr) =< 400 ->
    case al_db:query("UPDATE companies SET address = $2 WHERE participant_id = $1::text::uuid", [Co, Addr]) of
        {ok, 1} -> al_db:tx(fun(Q) -> al_audit:log(Q, Caller, <<"company.address">>, Co, null, #{address => Addr}) end), {ok, 200, view(Co)};
        _ -> {error, 404, <<"no_company">>, <<"no such company">>}
    end;
set_address(_, _, _) -> {error, 400, <<"bad_address">>, <<"address: 1 to 400 characters">>}.

%% A platform admin has checked the company's registration (KYB).
verify(Co, Caller) ->
    case al_db:query("UPDATE companies SET verified = true, verified_by = $2, verified_at = now() WHERE participant_id = $1::text::uuid", [Co, Caller]) of
        {ok, 1} -> al_db:tx(fun(Q) -> al_audit:log(Q, Caller, <<"company.verified">>, Co, null, #{}) end), {ok, 200, view(Co)};
        _ -> {error, 404, <<"no_company">>, <<"no company opened by a person with this id">>}
    end.

eik(E) when is_binary(E) ->
    D = << <<C>> || <<C>> <= E, C >= $0, C =< $9 >>,
    case byte_size(D) =:= byte_size(E) andalso (byte_size(D) =:= 9 orelse byte_size(D) =:= 13) of true -> D; false -> bad end;
eik(_) -> bad.

text(B, Max) when is_binary(B) -> case string:trim(B) of <<>> -> null; T -> case string:length(T) =< Max of true -> T; false -> null end end;
text(_, _) -> null.
