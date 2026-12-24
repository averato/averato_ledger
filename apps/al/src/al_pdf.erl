%%%-------------------------------------------------------------------
%%% @doc A small PDF writer for the Ledger's documents (statements): A4 pages of text and rules in one embedded font,
%%% DejaVu Sans (priv/fonts, Bitstream Vera licence), so names in Cyrillic and Latin print alike. The whole font is
%%% embedded (Type0 / CIDFontType2, Identity-H; glyph ids from its own cmap), with a ToUnicode map so the text can be
%%% searched and copied.
%%%
%%% A page is a list of items:
%%%   {text, X, Y, Size, Text}              Text: UTF-8; X, Y in points from the bottom left
%%%   {text, X, Y, Size, Text, Gray}        Gray: 0 (black) to 1 (white)
%%%   {rule, X1, Y1, X2, Y2, Width}
%%% @end
%%%-------------------------------------------------------------------
-module(al_pdf).
-export([render/1, width/2, fit/3, page_size/0]).

page_size() -> {595, 842}.                                     % A4

%% The width in points of a text at a size.
width(Text, Size) ->
    #{upem := U} = F = font(),
    lists:sum([adv(F, gid(F, C)) || C <- chars(Text)]) * Size / U.

%% The text cut to fit a width, with "…" if cut.
fit(Text, Size, Max) ->
    case width(Text, Size) =< Max of
        true -> Text;
        false -> cut(chars(Text), Size, Max - width(<<"…"/utf8>>, Size), [])
    end.

cut([C | Cs], Size, Max, Acc) ->
    Next = [C | Acc],
    case width(unicode:characters_to_binary(lists:reverse(Next)), Size) > Max of
        true -> <<(unicode:characters_to_binary(lists:reverse(Acc)))/binary, "…"/utf8>>;
        false -> cut(Cs, Size, Max, Next)
    end;
cut([], _, _, Acc) -> unicode:characters_to_binary(lists:reverse(Acc)).

%% The document's bytes.
render(Pages) ->
    F = font(),
    Used = lists:usort([{gid(F, C), C} || P <- Pages, I <- P, T <- [text_of(I)], T =/= none, C <- chars(T)]),
    {W, H} = page_size(),
    NP = length(Pages),
    %% objects: 1 catalog, 2 pages, 3 font, 4 descendant, 5 descriptor, 6 font file, 7 ToUnicode, then per page 2
    PageIds = [8 + 2 * (I - 1) || I <- lists:seq(1, NP)],
    Objs = [
        {1, <<"<< /Type /Catalog /Pages 2 0 R >>">>},
        {2, iolist_to_binary(["<< /Type /Pages /Count ", integer_to_list(NP), " /Kids [",
                              lists:join(" ", [[integer_to_list(Id), " 0 R"] || Id <- PageIds]), "] >>"])},
        {3, <<"<< /Type /Font /Subtype /Type0 /BaseFont /DejaVuSans /Encoding /Identity-H /DescendantFonts [4 0 R] /ToUnicode 7 0 R >>">>},
        {4, iolist_to_binary(["<< /Type /Font /Subtype /CIDFontType2 /BaseFont /DejaVuSans ",
                              "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> ",
                              "/FontDescriptor 5 0 R /CIDToGIDMap /Identity /DW 600 /W [", widths(F, Used), "] >>"])},
        {5, descriptor(F)},
        {6, stream(<<"/Length1 ", (integer_to_binary(byte_size(maps:get(file, F))))/binary>>, maps:get(file, F))},
        {7, stream(<<>>, to_unicode(Used))}
    ] ++ lists:append([[{Id, iolist_to_binary(["<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ", integer_to_list(W), " ", integer_to_list(H),
                                              "] /Resources << /Font << /F1 3 0 R >> >> /Contents ", integer_to_list(Id + 1), " 0 R >>"])},
                        {Id + 1, stream(<<>>, content(F, P))}] || {Id, P} <- lists:zip(PageIds, Pages)]),
    assemble(Objs).

text_of({text, _, _, _, T}) -> T;
text_of({text, _, _, _, T, _}) -> T;
text_of(_) -> none.

content(F, Items) ->
    iolist_to_binary([item(F, I) || I <- Items]).

item(F, {text, X, Y, S, T}) -> item(F, {text, X, Y, S, T, 0});
item(F, {text, X, Y, S, T, G}) ->
    ["BT ", n(G), " g /F1 ", n(S), " Tf ", n(X), " ", n(Y), " Td <",
     [io_lib:format("~4.16.0B", [gid(F, C)]) || C <- chars(T)], "> Tj ET\n"];
item(_, {rule, X1, Y1, X2, Y2, Wd}) ->
    ["0.6 G ", n(Wd), " w ", n(X1), " ", n(Y1), " m ", n(X2), " ", n(Y2), " l S\n"].

stream(Dict, Data) ->
    Z = zlib:compress(Data),
    <<"<< /Filter /FlateDecode /Length ", (integer_to_binary(byte_size(Z)))/binary, " ", Dict/binary, " >>\nstream\n", Z/binary, "\nendstream">>.

assemble(Objs) ->
    Head = <<"%PDF-1.4\n%", 16#e2, 16#e3, 16#cf, 16#d3, "\n">>,
    {Body, Offsets, _} = lists:foldl(fun({Id, O}, {Acc, Offs, Pos}) ->
        Bin = <<(integer_to_binary(Id))/binary, " 0 obj\n", O/binary, "\nendobj\n">>,
        {[Acc, Bin], [{Id, Pos} | Offs], Pos + byte_size(Bin)}
    end, {[], [], byte_size(Head)}, Objs),
    Size = length(Objs) + 1,
    XrefAt = byte_size(Head) + iolist_size(Body),
    Xref = ["xref\n0 ", integer_to_list(Size), "\n0000000000 65535 f \n",
            [io_lib:format("~10..0B 00000 n \n", [proplists:get_value(I, Offsets)]) || I <- lists:seq(1, Size - 1)]],
    iolist_to_binary([Head, Body, Xref, "trailer\n<< /Size ", integer_to_list(Size), " /Root 1 0 R >>\nstartxref\n",
                      integer_to_list(XrefAt), "\n%%EOF\n"]).

widths(#{upem := U} = F, Used) ->
    lists:join(" ", [[integer_to_list(G), " [", integer_to_list(round(adv(F, G) * 1000 / U)), "]"] || G <- lists:usort([G || {G, _} <- Used])]).

descriptor(#{upem := U, bbox := {X0, Y0, X1, Y1}, ascent := A, descent := D}) ->
    S = fun(V) -> integer_to_list(round(V * 1000 / U)) end,
    iolist_to_binary(["<< /Type /FontDescriptor /FontName /DejaVuSans /Flags 32 /FontBBox [", S(X0), " ", S(Y0), " ", S(X1), " ", S(Y1),
                      "] /ItalicAngle 0 /Ascent ", S(A), " /Descent ", S(D), " /CapHeight ", S(A), " /StemV 80 /FontFile2 6 0 R >>"]).

to_unicode(Used) ->
    Pairs = [{G, C} || {G, C} <- lists:ukeysort(1, Used), C =< 16#FFFF],
    Chunks = chunks(Pairs, 100),
    iolist_to_binary([
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n",
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n",
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n",
        [[integer_to_list(length(Ch)), " beginbfchar\n", [io_lib:format("<~4.16.0B> <~4.16.0B>~n", [G, C]) || {G, C} <- Ch], "endbfchar\n"] || Ch <- Chunks],
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"]).

chunks([], _) -> [];
chunks(L, N) when length(L) =< N -> [L];
chunks(L, N) -> {A, B} = lists:split(N, L), [A | chunks(B, N)].

n(V) when is_integer(V) -> integer_to_list(V);
n(V) -> float_to_list(float(V), [{decimals, 2}, compact]).

chars(T) when is_binary(T) ->
    case unicode:characters_to_list(T) of L when is_list(L) -> [C || C <- L, C >= 32]; _ -> "?" end.

%% -- the font --------------------------------------------------------------------------------------------------------

font() ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> F = load(), persistent_term:put(?MODULE, F), F;
        F -> F
    end.

load() ->
    {ok, Bin} = file:read_file(filename:join([code:priv_dir(al), "fonts", "DejaVuSans.ttf"])),
    <<_:4/binary, N:16, _:6/binary, Dir/binary>> = Bin,
    Tables = maps:from_list([{Tag, {Off, Len}} || <<Tag:4/binary, _:32, Off:32, Len:32>> <= binary:part(Dir, 0, 16 * N)]),
    T = fun(Tag) -> {Off, Len} = maps:get(Tag, Tables), binary:part(Bin, Off, Len) end,
    <<_:18/binary, Upem:16, _:16/binary, X0:16/signed, Y0:16/signed, X1:16/signed, Y1:16/signed, _/binary>> = T(<<"head">>),
    <<_:4/binary, Asc:16/signed, Desc:16/signed, _:26/binary, NumH:16, _/binary>> = T(<<"hhea">>),
    Hmtx = T(<<"hmtx">>),
    #{file => Bin, upem => Upem, bbox => {X0, Y0, X1, Y1}, ascent => Asc, descent => Desc,
      advances => list_to_tuple([A || <<A:16, _:16>> <= binary:part(Hmtx, 0, 4 * NumH)]),
      cmap => cmap4(T(<<"cmap">>))}.

%% The Windows Unicode BMP subtable (3, 1), format 4.
cmap4(<<_:16, N:16, Rest/binary>> = Cmap) ->
    [Off] = [O || <<3:16, 1:16, O:32>> <= binary:part(Rest, 0, 8 * N)],
    <<4:16, _Len:16, _Lang:16, SegX2:16, _:6/binary, Arrays/binary>> = binary:part(Cmap, Off, byte_size(Cmap) - Off),
    <<Ends:SegX2/binary, _Pad:16, Starts:SegX2/binary, Deltas:SegX2/binary, _/binary>> = Arrays,
    RangeAt = 16 + 3 * SegX2,                                  % the idRangeOffset array's place in the subtable
    Sub = binary:part(Cmap, Off, byte_size(Cmap) - Off),
    Segs = lists:zip3([E || <<E:16>> <= Ends], [S || <<S:16>> <= Starts], [D || <<D:16>> <= Deltas]),
    {list_to_tuple(Segs), Sub, RangeAt}.

gid(#{cmap := {Segs, Sub, RangeAt}}, C) when C =< 16#FFFF -> seg(Segs, Sub, RangeAt, C, 1);
gid(_, _) -> 0.

seg(Segs, _, _, _, I) when I > tuple_size(Segs) -> 0;
seg(Segs, Sub, RangeAt, C, I) ->
    case element(I, Segs) of
        {E, _, _} when E < C -> seg(Segs, Sub, RangeAt, C, I + 1);
        {_, S, _} when S > C -> 0;
        {_, S, D} ->
            RoPos = RangeAt + 2 * (I - 1),
            <<Ro:16>> = binary:part(Sub, RoPos, 2),
            case Ro of
                0 -> (C + D) band 16#FFFF;
                _ -> <<G:16>> = binary:part(Sub, RoPos + Ro + 2 * (C - S), 2),
                     case G of 0 -> 0; _ -> (G + D) band 16#FFFF end
            end
    end.

adv(#{advances := A}, G) -> element(min(G + 1, tuple_size(A)), A).
