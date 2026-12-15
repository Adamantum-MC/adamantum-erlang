-module(wg_heightmaps).
-moduledoc """
Minecraft 26.2 chunk heightmap computation and 9-bit packed long encoding.

Computes `WORLD_SURFACE_WG`, `OCEAN_FLOOR_WG`, `WORLD_SURFACE`,
`MOTION_BLOCKING`, and `MOTION_BLOCKING_NO_LEAVES` in a single top-down
column pass over `#proto_chunk.sections`, packs each 256-entry grid into
64-bit longs matching Minecraft's `SimpleBitStorage`, and converts to the
Protocol 776 `level_chunk_with_light` heightmap array format.
""".

-export_type([heightmap_type/0]).

-export([
    compute_all/1,
    compute_world_surface_wg_heights/1,
    pack_heights/2,
    unpack_heights/3,
    get_height/5,
    bits_for_height/1,
    heightmap_type_id/1,
    to_network_heightmaps/1
]).

-type heightmap_type() ::
    world_surface_wg
    | ocean_floor_wg
    | world_surface
    | motion_blocking
    | motion_blocking_no_leaves.

-define(MASK64, 16#FFFFFFFFFFFFFFFF).

%%====================================================================
%% Public API
%%====================================================================

-doc "Compute all 5 packed heightmaps (`#{heightmap_type() => [integer()]}`) for a `#proto_chunk{}`.".
-spec compute_all(#worldgen_records:proto_chunk{}) -> #{heightmap_type() => [integer()]}.
compute_all(#worldgen_records:proto_chunk{
    min_y = MinY,
    max_y = MaxY,
    sections = RawSections
}) ->
    wg_blocks:ensure_initialized(),
    Air = wg_blocks:air(),
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    Height = MaxY - MinY,
    {TopActiveSec, SecTuples} = prepare_sections_top_down(MaxSec, MinSec, RawSections, Air),
    {WSListRev, OFListRev, MBListRev, MBNLListRev} = scan_all_columns(
        0, TopActiveSec, MinSec, MinY, SecTuples, [], [], [], []
    ),
    WSList = lists:reverse(WSListRev),
    OFList = lists:reverse(OFListRev),
    MBList = lists:reverse(MBListRev),
    MBNLList = lists:reverse(MBNLListRev),
    WSPacked = pack_heights(WSList, Height),
    OFPacked = pack_heights(OFList, Height),
    MBPacked = pack_heights(MBList, Height),
    MBNLPacked = pack_heights(MBNLList, Height),
    #{
        world_surface_wg => WSPacked,
        world_surface => WSPacked,
        ocean_floor_wg => OFPacked,
        motion_blocking => MBPacked,
        motion_blocking_no_leaves => MBNLPacked
    }.

-doc """
Compute a 256-tuple of raw `WORLD_SURFACE_WG` `WorldY` integers (highest
non-air block `WorldY`, or `MinY - 1` if empty), indexed by
`LocalX + LocalZ * 16 + 1`.
""".
-spec compute_world_surface_wg_heights(#worldgen_records:proto_chunk{}) -> tuple().
compute_world_surface_wg_heights(#worldgen_records:proto_chunk{
    min_y = MinY,
    max_y = MaxY,
    sections = RawSections
}) ->
    wg_blocks:ensure_initialized(),
    Air = wg_blocks:air(),
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    {TopActiveSec, SecTuples} = prepare_sections_top_down(MaxSec, MinSec, RawSections, Air),
    EmptyY = MinY - 1,
    HeightsRev = scan_ws_columns(0, TopActiveSec, MinSec, EmptyY, SecTuples, []),
    list_to_tuple(lists:reverse(HeightsRev)).

-doc "Compute `bits_per_entry` needed to represent `0..Height` (9 for `Height = 384`).".
-spec bits_for_height(pos_integer()) -> pos_integer().
bits_for_height(Height) when is_integer(Height), Height > 0 ->
    bits_needed(Height + 1, 1, 2).

bits_needed(Limit, Bits, Cap) when Cap >= Limit ->
    Bits;
bits_needed(Limit, Bits, Cap) ->
    bits_needed(Limit, Bits + 1, Cap bsl 1).

-doc "Pack 256 height values (`0..Height`) LSB-first into signed 64-bit integers.".
-spec pack_heights([non_neg_integer()], pos_integer()) -> [integer()].
pack_heights(Heights, Height) when length(Heights) =:= 256, is_integer(Height), Height > 0 ->
    Bpe = bits_for_height(Height),
    EntriesPerLong = 64 div Bpe,
    Mask = (1 bsl Bpe) - 1,
    pack_longs(Heights, Bpe, EntriesPerLong, Mask, []).

-doc "Unpack 256 height values from packed 64-bit integers.".
-spec unpack_heights([integer()], pos_integer(), non_neg_integer()) -> [non_neg_integer()].
unpack_heights(Longs, Height, Count) when is_list(Longs), is_integer(Height), Height > 0, is_integer(Count) ->
    Bpe = bits_for_height(Height),
    EntriesPerLong = 64 div Bpe,
    Mask = (1 bsl Bpe) - 1,
    unpack_longs(Longs, Bpe, EntriesPerLong, Mask, Count, []).

-doc "Read a single `(LocalX, LocalZ)` height (`WorldY = MinY + StoredHeight`) from packed longs.".
-spec get_height([integer()], 0..15, 0..15, integer(), pos_integer()) -> integer().
get_height(Longs, LocalX, LocalZ, MinY, Height)
  when LocalX >= 0, LocalX =< 15, LocalZ >= 0, LocalZ =< 15 ->
    Bpe = bits_for_height(Height),
    EntriesPerLong = 64 div Bpe,
    Mask = (1 bsl Bpe) - 1,
    Index = LocalX + (LocalZ bsl 4),
    LongIdx = Index div EntriesPerLong,
    BitOff = (Index rem EntriesPerLong) * Bpe,
    LongVal = lists:nth(LongIdx + 1, Longs),
    Val = ((LongVal band ?MASK64) bsr BitOff) band Mask,
    MinY + Val.

-doc "Protocol 776 numeric heightmap type ID.".
-spec heightmap_type_id(heightmap_type()) -> 0..5.
heightmap_type_id(world_surface_wg) -> 0;
heightmap_type_id(world_surface) -> 1;
heightmap_type_id(ocean_floor_wg) -> 2;
heightmap_type_id(motion_blocking) -> 4;
heightmap_type_id(motion_blocking_no_leaves) -> 5.

-doc "Convert heightmap map into Protocol 776 `level_chunk_with_light` `heightmaps` array entries.".
-spec to_network_heightmaps(#{atom() => [integer()]}) -> [{non_neg_integer(), [integer()]}].
to_network_heightmaps(HeightmapsMap) when is_map(HeightmapsMap), map_size(HeightmapsMap) =:= 0 ->
    [];
to_network_heightmaps(HeightmapsMap) when is_map(HeightmapsMap) ->
    Keys = [
        {world_surface, 1},
        {motion_blocking, 4},
        {motion_blocking_no_leaves, 5}
    ],
    lists:filtermap(
        fun({Key, TypeId}) ->
            case maps:find(Key, HeightmapsMap) of
                {ok, Longs} when is_list(Longs) -> {true, {TypeId, Longs}};
                _ -> false
            end
        end,
        Keys
    ).

%%====================================================================
%% Internal Helpers
%%====================================================================

prepare_sections_top_down(MaxSec, MinSec, RawSections, Air) ->
    TopActiveSec = find_top_non_air_sec(MaxSec, MinSec, RawSections),
    SecMap = build_sec_tuples(TopActiveSec, MinSec, RawSections, Air, #{}),
    {TopActiveSec, SecMap}.

find_top_non_air_sec(SecIdx, MinSec, _RawSections) when SecIdx < MinSec ->
    MinSec - 1;
find_top_non_air_sec(SecIdx, MinSec, RawSections) ->
    case maps:find(SecIdx, RawSections) of
        error ->
            find_top_non_air_sec(SecIdx - 1, MinSec, RawSections);
        {ok, {uniform, Id}} ->
            case wg_blocks:is_air(Id) of
                true -> find_top_non_air_sec(SecIdx - 1, MinSec, RawSections);
                false -> SecIdx
            end;
        {ok, List} when is_list(List) ->
            SecIdx
    end.

build_sec_tuples(SecIdx, MinSec, _RawSections, _Air, Acc) when SecIdx < MinSec ->
    Acc;
build_sec_tuples(SecIdx, MinSec, RawSections, Air, Acc) ->
    Entry = case maps:find(SecIdx, RawSections) of
        error ->
            {uniform, Air};
        {ok, {uniform, Id}} ->
            {uniform, Id};
        {ok, List} when is_list(List) ->
            list_to_tuple(List)
    end,
    build_sec_tuples(SecIdx - 1, MinSec, RawSections, Air, Acc#{SecIdx => Entry}).

scan_all_columns(256, _TopSec, _MinSec, _MinY, _SecTuples, WSAcc, OFAcc, MBAcc, MBNLAcc) ->
    {WSAcc, OFAcc, MBAcc, MBNLAcc};
scan_all_columns(ColIdx, TopSec, MinSec, MinY, SecTuples, WSAcc, OFAcc, MBAcc, MBNLAcc) ->
    XZ = ColIdx,
    {WS, OF, MB, MBNL} = scan_col_sections(
        TopSec, MinSec, XZ, MinY, SecTuples,
        undefined, undefined, undefined, undefined
    ),
    scan_all_columns(
        ColIdx + 1, TopSec, MinSec, MinY, SecTuples,
        [WS | WSAcc], [OF | OFAcc], [MB | MBAcc], [MBNL | MBNLAcc]
    ).

scan_col_sections(_SecIdx, _MinSec, _XZ, MinY, _SecTuples, WS, OF, MB, MBNL)
  when WS =/= undefined, OF =/= undefined, MB =/= undefined, MBNL =/= undefined ->
    {WS - MinY, OF - MinY, MB - MinY, MBNL - MinY};
scan_col_sections(SecIdx, MinSec, _XZ, MinY, _SecTuples, WS, OF, MB, MBNL)
  when SecIdx < MinSec ->
    {
        or_zero(WS, MinY),
        or_zero(OF, MinY),
        or_zero(MB, MinY),
        or_zero(MBNL, MinY)
    };
scan_col_sections(SecIdx, MinSec, XZ, MinY, SecTuples, WS, OF, MB, MBNL) ->
    SecMinY = SecIdx bsl 4,
    case maps:get(SecIdx, SecTuples) of
        {uniform, BlockId} ->
            TopY = SecMinY + 16,
            {WS1, OF1, MB1, MBNL1} = update_from_block(BlockId, TopY, WS, OF, MB, MBNL),
            scan_col_sections(SecIdx - 1, MinSec, XZ, MinY, SecTuples, WS1, OF1, MB1, MBNL1);
        Tuple ->
            {WS1, OF1, MB1, MBNL1} = scan_col_in_sec(
                15, SecMinY, XZ, Tuple, WS, OF, MB, MBNL
            ),
            scan_col_sections(SecIdx - 1, MinSec, XZ, MinY, SecTuples, WS1, OF1, MB1, MBNL1)
    end.

scan_col_in_sec(-1, _SecMinY, _XZ, _Tuple, WS, OF, MB, MBNL) ->
    {WS, OF, MB, MBNL};
scan_col_in_sec(_LocalY, _SecMinY, _XZ, _Tuple, WS, OF, MB, MBNL)
  when WS =/= undefined, OF =/= undefined, MB =/= undefined, MBNL =/= undefined ->
    {WS, OF, MB, MBNL};
scan_col_in_sec(LocalY, SecMinY, XZ, Tuple, WS, OF, MB, MBNL) ->
    BlockId = element(XZ + (LocalY bsl 8) + 1, Tuple),
    TopY = SecMinY + LocalY + 1,
    {WS1, OF1, MB1, MBNL1} = update_from_block(BlockId, TopY, WS, OF, MB, MBNL),
    scan_col_in_sec(LocalY - 1, SecMinY, XZ, Tuple, WS1, OF1, MB1, MBNL1).

-compile({inline, [update_from_block/6, or_zero/2]}).

update_from_block(BlockId, TopY, WS, OF, MB, MBNL) ->
    Flags = wg_blocks:flags(BlockId),
    IsAir = (Flags band 16#01) =/= 0,
    case IsAir of
        true ->
            {WS, OF, MB, MBNL};
        false ->
            WS1 = case WS of undefined -> TopY; _ -> WS end,
            IsSolid = (Flags band 16#10) =/= 0,
            IsFluid = (Flags band 16#08) =/= 0,
            OF1 = case OF of
                undefined when IsSolid -> TopY;
                _ -> OF
            end,
            IsMotion = IsSolid orelse IsFluid,
            MB1 = case MB of
                undefined when IsMotion -> TopY;
                _ -> MB
            end,
            MBNL1 = case MBNL of
                undefined when IsMotion ->
                    case wg_blocks:is_leaves(BlockId) of
                        true -> MBNL;
                        false -> TopY
                    end;
                _ ->
                    MBNL
            end,
            {WS1, OF1, MB1, MBNL1}
    end.

or_zero(undefined, _MinY) -> 0;
or_zero(TopY, MinY) -> TopY - MinY.

scan_ws_columns(256, _TopSec, _MinSec, _EmptyY, _SecTuples, Acc) ->
    Acc;
scan_ws_columns(ColIdx, TopSec, MinSec, EmptyY, SecTuples, Acc) ->
    Y = scan_ws_col(TopSec, MinSec, ColIdx, EmptyY, SecTuples),
    scan_ws_columns(ColIdx + 1, TopSec, MinSec, EmptyY, SecTuples, [Y | Acc]).

scan_ws_col(SecIdx, MinSec, _XZ, EmptyY, _SecTuples) when SecIdx < MinSec ->
    EmptyY;
scan_ws_col(SecIdx, MinSec, XZ, EmptyY, SecTuples) ->
    SecMinY = SecIdx bsl 4,
    case maps:get(SecIdx, SecTuples) of
        {uniform, BlockId} ->
            case wg_blocks:is_air(BlockId) of
                true -> scan_ws_col(SecIdx - 1, MinSec, XZ, EmptyY, SecTuples);
                false -> SecMinY + 15
            end;
        Tuple ->
            case scan_ws_in_sec(15, SecMinY, XZ, Tuple) of
                none -> scan_ws_col(SecIdx - 1, MinSec, XZ, EmptyY, SecTuples);
                WorldY -> WorldY
            end
    end.

scan_ws_in_sec(-1, _SecMinY, _XZ, _Tuple) ->
    none;
scan_ws_in_sec(LocalY, SecMinY, XZ, Tuple) ->
    BlockId = element(XZ + (LocalY bsl 8) + 1, Tuple),
    case wg_blocks:is_air(BlockId) of
        true -> scan_ws_in_sec(LocalY - 1, SecMinY, XZ, Tuple);
        false -> SecMinY + LocalY
    end.

pack_longs([], _Bpe, _EntriesPerLong, _Mask, Acc) ->
    lists:reverse(Acc);
pack_longs(List, Bpe, EntriesPerLong, Mask, Acc) ->
    {Chunk, Rest} = split_n(EntriesPerLong, List, []),
    Unsigned = pack_one_long(Chunk, Bpe, Mask, 0, 0),
    Signed = to_signed64(Unsigned),
    pack_longs(Rest, Bpe, EntriesPerLong, Mask, [Signed | Acc]).

pack_one_long([], _Bpe, _Mask, _Shift, Acc) ->
    Acc;
pack_one_long([Val | Rest], Bpe, Mask, Shift, Acc) ->
    pack_one_long(Rest, Bpe, Mask, Shift + Bpe, Acc bor ((Val band Mask) bsl Shift)).

unpack_longs([], _Bpe, _EntriesPerLong, _Mask, _Rem, Acc) ->
    lists:reverse(Acc);
unpack_longs(_Longs, _Bpe, _EntriesPerLong, _Mask, 0, Acc) ->
    lists:reverse(Acc);
unpack_longs([Long | Rest], Bpe, EntriesPerLong, Mask, Rem, Acc) ->
    Take = min(Rem, EntriesPerLong),
    Unsigned = Long band ?MASK64,
    Acc1 = unpack_one_long(Unsigned, Take, Bpe, Mask, Acc),
    unpack_longs(Rest, Bpe, EntriesPerLong, Mask, Rem - Take, Acc1).

unpack_one_long(_Unsigned, 0, _Bpe, _Mask, Acc) ->
    Acc;
unpack_one_long(Unsigned, N, Bpe, Mask, Acc) ->
    Val = Unsigned band Mask,
    unpack_one_long(Unsigned bsr Bpe, N - 1, Bpe, Mask, [Val | Acc]).

split_n(0, List, Acc) ->
    {lists:reverse(Acc), List};
split_n(_N, [], Acc) ->
    {lists:reverse(Acc), []};
split_n(N, [H | T], Acc) ->
    split_n(N - 1, T, [H | Acc]).

to_signed64(U) ->
    V = U band ?MASK64,
    if
        V >= 16#8000000000000000 -> V - 16#10000000000000000;
        true -> V
    end.
