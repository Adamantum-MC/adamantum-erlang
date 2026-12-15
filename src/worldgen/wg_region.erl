-module(wg_region).
-moduledoc """
Fast mutable region view over a single `#proto_chunk{}` (1x1) or a 3x3
neighborhood of `#proto_chunk{}` records.

Sections are decoded lazily into `{uniform, BlockId}` or `{tuple, Tuple4096}`
on read and upgraded to `{array, Array4096}` only when modified, then collapsed
back into `#proto_chunk.sections` on `to_proto_chunk/1` or `to_proto_chunks/1`.
""".

-export_type([region/0]).

-export([
    from_proto_chunk/1,
    from_proto_chunks/2,
    center_coords/1,
    min_y/1,
    max_y/1,
    in_bounds/4,
    get_block/4,
    set_block/5,
    get_biome/4,
    get_height/4,
    to_proto_chunk/1,
    to_proto_chunks/1
]).

-type sec_data() ::
    {uniform, non_neg_integer()}
    | {tuple, tuple()}
    | {array, array:array(non_neg_integer())}.

-record #chunk_buf{
    proto :: #worldgen_records:proto_chunk{},
    sections :: #{integer() => sec_data()},
    biomes :: #{integer() => non_neg_integer() | tuple()},
    wg_heightmaps = #{} :: #{atom() => [integer()]},
    dirty = false :: boolean()
}.

-record #wg_region{
    center :: {integer(), integer()},
    min_y :: integer(),
    max_y :: integer(),
    min_sec :: integer(),
    max_sec :: integer(),
    air_id :: non_neg_integer(),
    chunks :: #{{integer(), integer()} => #chunk_buf{}}
}.

-type region() :: #wg_region{}.

%%====================================================================
%% Public API
%%====================================================================

-doc "Create a 1x1 `region()` wrapping a single `#proto_chunk{}`.".
-spec from_proto_chunk(#worldgen_records:proto_chunk{}) -> region().
from_proto_chunk(#worldgen_records:proto_chunk{x = CX, z = CZ} = Proto) ->
    from_proto_chunks({CX, CZ}, #{{CX, CZ} => Proto}).

-doc "Create a `region()` centered at `CenterCoords` from a map of `#proto_chunk{}`s.".
-spec from_proto_chunks({integer(), integer()}, #{{integer(), integer()} => #worldgen_records:proto_chunk{}}) ->
    region().
from_proto_chunks({_CenterX, _CenterZ} = Center, ProtoMap) when is_map(ProtoMap) ->
    wg_blocks:ensure_initialized(),
    Air = wg_blocks:air(),
    #worldgen_records:proto_chunk{min_y = MinY, max_y = MaxY} = maps:get(Center, ProtoMap),
    Chunks = maps:map(
        fun(_Coords, #worldgen_records:proto_chunk{sections = RawSecs, biomes = RawBiomes, heightmaps = HMs} = Proto) ->
            SecMap = maps:map(
                fun
                    (_SecIdx, {uniform, Id}) -> {uniform, Id};
                    (_SecIdx, List) when is_list(List) -> {tuple, list_to_tuple(List)}
                end,
                RawSecs
            ),
            BiomeLookup = wg_biome_source:build_section_biome_lookup(RawBiomes),
            WgHMs = maps:with([world_surface_wg, ocean_floor_wg], HMs),
            #chunk_buf{
                proto = Proto,
                sections = SecMap,
                biomes = BiomeLookup,
                wg_heightmaps = WgHMs,
                dirty = false
            }
        end,
        ProtoMap
    ),
    #wg_region{
        center = Center,
        min_y = MinY,
        max_y = MaxY,
        min_sec = MinY bsr 4,
        max_sec = (MaxY - 1) bsr 4,
        air_id = Air,
        chunks = Chunks
    }.

-doc "Return the `{ChunkX, ChunkZ}` center coordinates of `Region`.".
-spec center_coords(region()) -> {integer(), integer()}.
center_coords(#wg_region{center = Center}) ->
    Center.

-doc "Return the minimum world Y of `Region`.".
-spec min_y(region()) -> integer().
min_y(#wg_region{min_y = MinY}) ->
    MinY.

-doc "Return the exclusive maximum world Y of `Region`.".
-spec max_y(region()) -> integer().
max_y(#wg_region{max_y = MaxY}) ->
    MaxY.

-doc "Return `true` when world block coordinates `{WX, WY, WZ}` fall inside `Region`.".
-spec in_bounds(region(), integer(), integer(), integer()) -> boolean().
in_bounds(#wg_region{min_y = MinY, max_y = MaxY, chunks = Chunks}, WX, WY, WZ) ->
    WY >= MinY andalso WY < MaxY andalso maps:is_key({WX bsr 4, WZ bsr 4}, Chunks).

-doc "Read block state ID at `{WX, WY, WZ}`, returning air when out of bounds.".
-spec get_block(region(), integer(), integer(), integer()) -> non_neg_integer().
get_block(#wg_region{min_y = MinY, max_y = MaxY, air_id = Air}, _WX, WY, _WZ)
  when WY < MinY; WY >= MaxY ->
    Air;
get_block(#wg_region{air_id = Air, chunks = Chunks}, WX, WY, WZ) ->
    Key = {WX bsr 4, WZ bsr 4},
    case maps:find(Key, Chunks) of
        error ->
            Air;
        {ok, #chunk_buf{sections = Secs}} ->
            SecIdx = WY bsr 4,
            case maps:find(SecIdx, Secs) of
                error ->
                    Air;
                {ok, {uniform, Id}} ->
                    Id;
                {ok, {tuple, Tuple}} ->
                    Idx = (WX band 15) + ((WZ band 15) bsl 4) + ((WY band 15) bsl 8) + 1,
                    element(Idx, Tuple);
                {ok, {array, Arr}} ->
                    Idx = (WX band 15) + ((WZ band 15) bsl 4) + ((WY band 15) bsl 8),
                    array:get(Idx, Arr)
            end
    end.

-doc "Write `BlockId` at `{WX, WY, WZ}`; ignores out-of-bounds or no-op writes.".
-spec set_block(region(), integer(), integer(), integer(), non_neg_integer()) -> region().
set_block(#wg_region{min_y = MinY, max_y = MaxY} = Reg, _WX, WY, _WZ, _BlockId)
  when WY < MinY; WY >= MaxY ->
    Reg;
set_block(#wg_region{air_id = Air, chunks = Chunks} = Reg, WX, WY, WZ, BlockId) ->
    Key = {WX bsr 4, WZ bsr 4},
    case maps:find(Key, Chunks) of
        error ->
            Reg;
        {ok, #chunk_buf{sections = Secs} = Buf} ->
            SecIdx = WY bsr 4,
            Idx0 = (WX band 15) + ((WZ band 15) bsl 4) + ((WY band 15) bsl 8),
            SecVal = maps:get(SecIdx, Secs, {uniform, Air}),
            case SecVal of
                {uniform, BlockId} ->
                    Reg;
                {uniform, OldId} ->
                    Arr0 = array:new(4096, [{default, OldId}]),
                    Arr1 = array:set(Idx0, BlockId, Arr0),
                    Buf1 = Buf#chunk_buf{
                        sections = Secs#{SecIdx => {array, Arr1}},
                        dirty = true
                    },
                    Reg#wg_region{chunks = Chunks#{Key => Buf1}};
                {tuple, Tuple} ->
                    case element(Idx0 + 1, Tuple) of
                        BlockId ->
                            Reg;
                        _ ->
                            Arr0 = array:from_list(tuple_to_list(Tuple)),
                            Arr1 = array:set(Idx0, BlockId, Arr0),
                            Buf1 = Buf#chunk_buf{
                                sections = Secs#{SecIdx => {array, Arr1}},
                                dirty = true
                            },
                            Reg#wg_region{chunks = Chunks#{Key => Buf1}}
                    end;
                {array, Arr} ->
                    case array:get(Idx0, Arr) of
                        BlockId ->
                            Reg;
                        _ ->
                            Arr1 = array:set(Idx0, BlockId, Arr),
                            Buf1 = Buf#chunk_buf{
                                sections = Secs#{SecIdx => {array, Arr1}},
                                dirty = true
                            },
                            Reg#wg_region{chunks = Chunks#{Key => Buf1}}
                    end
            end
    end.

-doc "Look up biome ID at `{WX, WY, WZ}`, returning 0 if the chunk is outside `Region`.".
-spec get_biome(region(), integer(), integer(), integer()) -> non_neg_integer().
get_biome(#wg_region{min_y = MinY, max_y = MaxY, chunks = Chunks}, WX, WY, WZ) ->
    ClampedY = max(MinY, min(MaxY - 1, WY)),
    Key = {WX bsr 4, WZ bsr 4},
    case maps:find(Key, Chunks) of
        error ->
            0;
        {ok, #chunk_buf{biomes = BiomeLookup}} ->
            wg_biome_source:get_biome_at_block(BiomeLookup, WX band 15, ClampedY, WZ band 15)
    end.

-doc """
Compute vanilla heightmap Y (first open block *above* the matching block,
matching Minecraft `ChunkAccess.getHeight(HeightmapType, X, Z)`) at `{WX, WZ}`.
Returns `MinY` when the column has no matching block.
""".
-spec get_height(region(), atom(), integer(), integer()) -> integer().
get_height(#wg_region{min_y = MinY, max_y = MaxY, min_sec = MinSec, max_sec = MaxSec, air_id = Air, chunks = Chunks}, Type, WX, WZ) ->
    Key = {WX bsr 4, WZ bsr 4},
    case maps:find(Key, Chunks) of
        error ->
            MinY;
        {ok, #chunk_buf{sections = Secs, wg_heightmaps = WgHMs}} ->
            case maps:find(Type, WgHMs) of
                {ok, Longs} when is_list(Longs), Longs =/= [] ->
                    wg_heightmaps:get_height(Longs, WX band 15, WZ band 15, MinY, MaxY - MinY);
                _ ->
                    XZ = (WX band 15) + ((WZ band 15) bsl 4),
                    scan_height_sections(MaxSec, MinSec, MinY, XZ, Type, Secs, Air)
            end
    end.

-doc "Flush the center chunk back into a `#proto_chunk{}`.".
-spec to_proto_chunk(region()) -> #worldgen_records:proto_chunk{}.
to_proto_chunk(#wg_region{center = Center, chunks = Chunks}) ->
    Buf = maps:get(Center, Chunks),
    flush_chunk_buf(Buf).

-doc "Flush all chunks in `Region` back into `#{{CX, CZ} => #proto_chunk{}}`.".
-spec to_proto_chunks(region()) -> #{{integer(), integer()} => #worldgen_records:proto_chunk{}}.
to_proto_chunks(#wg_region{chunks = Chunks}) ->
    maps:map(fun(_Key, Buf) -> flush_chunk_buf(Buf) end, Chunks).

%%====================================================================
%% Internal Helpers
%%====================================================================

flush_chunk_buf(#chunk_buf{dirty = false, proto = Proto}) ->
    Proto;
flush_chunk_buf(#chunk_buf{proto = Proto, sections = Secs}) ->
    RawSections = maps:map(
        fun
            (_SecIdx, {uniform, Id}) ->
                {uniform, Id};
            (_SecIdx, {tuple, Tuple}) ->
                tuple_to_list(Tuple);
            (_SecIdx, {array, Arr}) ->
                List = array:to_list(Arr),
                collapse_list(List)
        end,
        Secs
    ),
    Proto#worldgen_records:proto_chunk{sections = RawSections}.

collapse_list([First | Rest] = List) ->
    case all_equal(Rest, First) of
        true -> {uniform, First};
        false -> List
    end.

all_equal([], _V) -> true;
all_equal([V | Rest], V) -> all_equal(Rest, V);
all_equal(_, _) -> false.

scan_height_sections(SecIdx, MinSec, MinY, _XZ, _Type, _Secs, _Air) when SecIdx < MinSec ->
    MinY;
scan_height_sections(SecIdx, MinSec, MinY, XZ, Type, Secs, Air) ->
    SecMinY = SecIdx bsl 4,
    case maps:get(SecIdx, Secs, {uniform, Air}) of
        {uniform, BlockId} ->
            case matches_heightmap(Type, BlockId) of
                true -> SecMinY + 16;
                false -> scan_height_sections(SecIdx - 1, MinSec, MinY, XZ, Type, Secs, Air)
            end;
        {tuple, Tuple} ->
            case scan_height_tuple(15, SecMinY, XZ, Type, Tuple) of
                none -> scan_height_sections(SecIdx - 1, MinSec, MinY, XZ, Type, Secs, Air);
                Y -> Y
            end;
        {array, Arr} ->
            case scan_height_array(15, SecMinY, XZ, Type, Arr) of
                none -> scan_height_sections(SecIdx - 1, MinSec, MinY, XZ, Type, Secs, Air);
                Y -> Y
            end
    end.

scan_height_tuple(-1, _SecMinY, _XZ, _Type, _Tuple) ->
    none;
scan_height_tuple(LocalY, SecMinY, XZ, Type, Tuple) ->
    BlockId = element(XZ + (LocalY bsl 8) + 1, Tuple),
    case matches_heightmap(Type, BlockId) of
        true -> SecMinY + LocalY + 1;
        false -> scan_height_tuple(LocalY - 1, SecMinY, XZ, Type, Tuple)
    end.

scan_height_array(-1, _SecMinY, _XZ, _Type, _Arr) ->
    none;
scan_height_array(LocalY, SecMinY, XZ, Type, Arr) ->
    BlockId = array:get(XZ + (LocalY bsl 8), Arr),
    case matches_heightmap(Type, BlockId) of
        true -> SecMinY + LocalY + 1;
        false -> scan_height_array(LocalY - 1, SecMinY, XZ, Type, Arr)
    end.

-compile({inline, [matches_heightmap/2]}).

matches_heightmap(world_surface_wg, BlockId) ->
    not wg_blocks:is_air(BlockId);
matches_heightmap(world_surface, BlockId) ->
    not wg_blocks:is_air(BlockId);
matches_heightmap(ocean_floor_wg, BlockId) ->
    wg_blocks:is_solid(BlockId);
matches_heightmap(ocean_floor, BlockId) ->
    wg_blocks:is_solid(BlockId);
matches_heightmap(motion_blocking, BlockId) ->
    Flags = wg_blocks:flags(BlockId),
    (Flags band (16#10 bor 16#08)) =/= 0;
matches_heightmap(motion_blocking_no_leaves, BlockId) ->
    Flags = wg_blocks:flags(BlockId),
    ((Flags band (16#10 bor 16#08)) =/= 0) andalso (not wg_blocks:is_leaves(BlockId));
matches_heightmap(_, BlockId) ->
    not wg_blocks:is_air(BlockId).
