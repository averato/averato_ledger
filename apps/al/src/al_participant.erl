%%%-------------------------------------------------------------------
%%% @doc Participants and their accounts on Averato Chain (spec §6).
%%%   * company, person: a wallet-controlled account bound to their own
%%%     Ethereum address; their AVER moves only with that wallet (R7);
%%%   * agent, machine: a gateway-held key, linked to the company (owner)
%%%     whose limits stop it; nothing moves until the owner sets limits;
%%%   * service, pool: a gateway-held key (pools create nothing, §7);
%%%   * investor: holds only AVERi (§7b); a gateway-held key never allowed
%%%     to hold AVER, so no wallet is needed.
%%% Creating a participant creates and registers its account on the chain.
%%% The same (caller, external_id) gives back the same participant.
%%% @end
%%%-------------------------------------------------------------------
-module(al_participant).

-export([create/2, create_own_agent/3, find/1, by_account/1, to_map/1, merchant_ids/1, set_name/3, name_of/1]).

-define(COLS, "participant_id::text, type, external_id, merchant_id::text, owner_id::text, account, auth_contract, "
              "eth_address, energy_role, meter_key, capacity_w, licence_ref, producer_id::text, state, created_at, display_name").

%% Companies, persons and investors are shown by their full name (D25:
%% transparency in Averato City); the name stays in this database, never on
%% the chain (R5).
create(B, Caller) ->
    Type = maps:get(<<"type">>, B, null),
    Ext = maps:get(<<"external_id">>, B, null),
    Named = lists:member(Type, [<<"company">>, <<"person">>, <<"investor">>]),
    case {existing(Caller, Ext), Named andalso name(B) =:= null} of
        {{ok, P}, _} -> {ok, 200, P};
        {none, true} -> {error, 400, <<"name_required">>, <<"display_name: the company's legal name or the person's full name">>};
        {none, false} -> create(Type, B, Ext, Caller)
    end.

name(B) ->
    case maps:get(<<"display_name">>, B, null) of
        N when is_binary(N) -> case string:trim(N) of <<>> -> null; T when byte_size(T) =< 200 -> T; _ -> null end;
        _ -> null
    end.

create(T, B, Ext, Caller) when T =:= <<"company">>; T =:= <<"person">> ->
    case maps:get(<<"eth_address">>, B, null) of
        Eth when is_binary(Eth) ->
            %% a person on PersonAuth, a company on FirmAuth (20 Dec 2026; never CompanyAuth again)
            Auth = case T of <<"person">> -> person; _ -> firm end,
            case al_gateway:post("/v1/accounts", #{kind => company, eth => Eth, auth => Auth}) of
                {ok, #{<<"account">> := A, <<"auth_contract">> := Ct}} ->
                    insert(#{type => T, ext => Ext, merchant => maps:get(<<"merchant_id">>, B, null), owner => null,
                             account => A, auth => Ct, eth => Eth, name => name(B)}, Caller);
                Err -> Err
            end;
        _ -> {error, 400, <<"eth_address_required">>, <<"a company or person signs with its own Ethereum wallet">>}
    end;
create(T, B, Ext, Caller) when T =:= <<"agent">>; T =:= <<"machine">>; T =:= <<"service">>; T =:= <<"pool">> ->
    Owner = case maps:get(<<"owner_id">>, B, null) of
        null -> {ok, null};
        O -> case find(O) of
                 {ok, #{type := OT} = OP} when OT =:= <<"company">>; OT =:= <<"person">> -> {ok, OP};
                 _ -> {error, 400, <<"bad_owner">>, <<"the owner must be a company or person participant">>}
             end
    end,
    case Owner of
        {error, _, _, _} = E -> E;
        {ok, OwnerP} when (T =:= <<"agent">> orelse T =:= <<"machine">>) andalso OwnerP =:= null ->
            {error, 400, <<"owner_required">>, <<"an agent or machine belongs to a company, which sets its limits">>};
        {ok, OwnerP} ->
            case al_gateway:post("/v1/accounts", #{kind => service}) of
                {ok, #{<<"account">> := A}} ->
                    Linked = case OwnerP of
                        null -> ok;
                        #{account := OA} -> al_gateway:post("/v1/accounts/" ++ binary_to_list(A) ++ "/link", #{owner => OA})
                    end,
                    case Linked of
                        {error, _, _, _} = E -> E;
                        _ -> [al_agents:register(A, OA, false) || T =:= <<"agent">>, #{account := OA} <- [OwnerP]],
                             insert(#{type => T, ext => Ext, account => A, auth => null, eth => null, name => name(B),
                                      merchant => case OwnerP of null -> maps:get(<<"merchant_id">>, B, null);
                                                                 #{merchant_id := M} -> M end,
                                      owner => case OwnerP of null -> null; #{participant_id := Id} -> Id end}, Caller)
                    end;
                Err -> Err
            end
    end;
create(<<"investor">>, B, Ext, Caller) ->
    case al_gateway:post("/v1/accounts", #{kind => investor}) of
        {ok, #{<<"account">> := A}} ->
            insert(#{type => <<"investor">>, ext => Ext, merchant => maps:get(<<"merchant_id">>, B, null), owner => null,
                     account => A, auth => null, eth => null, name => name(B)}, Caller);
        Err -> Err
    end;
create(_, _, _, _) ->
    {error, 400, <<"bad_type">>, <<"type is company, person, agent, machine, service, pool or investor">>}.

%% An agent of a person, whose key the agent holds (protocol 2.3 §9.3): its account
%% must have signed Text (the gateway checks it, funds the gas, allows it on the token);
%% linked to the owner, whose limits stop it (0 until the owner sets them).
create_own_agent(#{participant_id := OwnerId, account := OA, merchant_id := M}, #{account := A, text := Text, signature := Sig, name := Name}, Caller) ->
    case al_gateway:post("/v1/accounts", #{kind => own, account => A, text => Text, signature => Sig}) of
        {ok, #{<<"account">> := A}} ->
            case al_gateway:post("/v1/accounts/" ++ binary_to_list(A) ++ "/link", #{owner => OA}) of
                {error, _, _, _} = E -> E;
                _ ->
                    al_agents:register(A, OA, true),
                    case insert(#{type => <<"agent">>, ext => null, account => A, auth => null, eth => null, name => Name, merchant => M, owner => OwnerId}, Caller) of
                        {ok, 201, #{participant_id := Id}} = Ok ->
                            {ok, 1} = al_db:query("UPDATE participants SET own_key = true WHERE participant_id = $1::text::uuid", [Id]),
                            Ok;
                        Other -> Other
                    end
            end;
        {ok, _} -> {error, 502, <<"gateway">>, <<"unexpected account">>};
        Err -> Err
    end.

insert(#{type := T, ext := Ext, merchant := M, owner := O, account := A, auth := Ct, eth := Eth, name := Name}, Caller) ->
    Id = al_util:uuid(),
    al_db:tx(fun(Q) ->
        {ok, 1} = Q("INSERT INTO participants (participant_id, type, external_id, merchant_id, owner_id, account, auth_contract, "
                    "eth_address, created_by, display_name) VALUES ($1::text::uuid, $2, $3, $4::text::uuid, $5::text::uuid, $6, $7, $8, $9, $10)",
                    [Id, T, Ext, M, O, A, Ct, Eth, Caller, Name]),
        {ok, P} = get_q(Q, Id),
        _ = al_outbox:emit(Q, <<"ledger.account.created">>, <<"participant:", Id/binary>>, [M], null,
                           #{participant_id => Id, type => T, account => A}),
        ok = al_audit:log(Q, Caller, <<"participant.create">>, Id, null, #{type => T, account => A}),
        {ok, 201, P}
    end).

existing(_, null) -> none;
existing(Caller, Ext) ->
    case al_db:query("SELECT participant_id::text FROM participants WHERE created_by = $1 AND external_id = $2", [Caller, Ext]) of
        {ok, [{Id}]} -> find(Id);
        {ok, []} -> none
    end.

find(Id) -> get_q(fun al_db:query/2, Id).

get_q(Q, Id) ->
    case catch Q("SELECT " ?COLS " FROM participants WHERE participant_id = $1::text::uuid", [Id]) of
        {ok, [Row]} -> {ok, to_map(Row)};
        _ -> none
    end.

by_account(A) ->
    case al_db:query("SELECT " ?COLS " FROM participants WHERE account = $1", [A]) of
        {ok, [Row]} -> {ok, to_map(Row)};
        {ok, []} -> none
    end.

to_map({Id, T, Ext, M, O, A, Ct, Eth, Role, Meter, Cap, Lic, Prod, St, At, Name}) ->
    #{participant_id => Id, type => T, external_id => Ext, display_name => Name, merchant_id => M, owner_id => O, account => A,
      auth_contract => Ct, eth_address => Eth, energy_role => Role, meter_key => Meter, capacity_w => Cap,
      licence_ref => Lic, producer_id => Prod, state => St, created_at => al_util:ts(At)}.

%% A corrected name (e.g. after a change of the company's legal name), audited.
set_name(Id, B, Caller) ->
    case {find(Id), name(B)} of
        {none, _} -> {error, 404, <<"participant_not_found">>, <<"no such participant">>};
        {_, null} -> {error, 400, <<"name_required">>, <<"display_name: the company's legal name or the person's full name">>};
        {{ok, #{display_name := Old}}, New} ->
            al_db:tx(fun(Q) ->
                {ok, 1} = Q("UPDATE participants SET display_name = $2 WHERE participant_id = $1::text::uuid", [Id, New]),
                ok = al_audit:log(Q, Caller, <<"participant.name">>, Id, #{display_name => Old}, #{display_name => New}),
                ok
            end),
            {ok, P} = find(Id),
            {ok, 200, P}
    end.

%% How a participant is shown to others: its full name; an agent or machine
%% by its owner's name.
name_of(#{display_name := N}) when N =/= null -> N;
name_of(#{owner_id := O, type := T}) when O =/= null ->
    case find(O) of
        {ok, Owner} -> <<(name_of(Owner))/binary, " (", T/binary, ")">>;
        none -> T
    end;
name_of(#{external_id := E}) when E =/= null -> E;
name_of(#{type := T}) -> T.

%% The companies that may see events about these accounts.
merchant_ids(Accounts) ->
    {ok, Rows} = al_db:query("SELECT DISTINCT merchant_id::text FROM participants WHERE account = ANY($1) AND merchant_id IS NOT NULL",
                             [Accounts]),
    [M || {M} <- Rows].
