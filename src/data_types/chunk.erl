-module(chunk).
-export([
    all_stone/0,
    all_air/0,
    get_block_at_index/4,
    set_block_at_index/5,
    get_biome_at_quart/4,
    set_biome_at_quart/5,
    build_section_from_blocks/2,
    is_air/1,
    is_fluid/1,
    chunk_section_to_binary/1,
    paletted_container_to_binary/1,
    pack_data/2,
    air_chunk_column/0,
    get_chunk_from_chunk_column/2,
    insert_chunk_into_chunk_column/3,
    normal_chunk_column/2,
    encode_chunk_column_data/1,
    default_light_data/0,
    default_heightmaps_nbt/0,
    chunk_column_to_level_chunk_record/1,
    chunk_column_to_level_chunk_tuple/1
]).



%% Types


get_chunk_from_chunk_column(ChunkColumn, Y) ->
    Index = Y bsr 4,
    maps:get(Index, ChunkColumn#chunk_records:chunk_column.chunk_sections).

insert_chunk_into_chunk_column(ChunkColumn, Y, ChunkSection) ->
    Index = Y bsr 4,
    NewSections = maps:put(Index, ChunkSection, ChunkColumn#chunk_records:chunk_column.chunk_sections),
    ChunkColumn#chunk_records:chunk_column{chunk_sections = NewSections}.    


get_block_at_index(Section, X, Y, Z) when X >= 0, X =< 15, Y >= 0, Y =< 15, Z >= 0, Z =< 15 ->
    Index = X + (Z bsl 4) + (Y bsl 8),
    get_from_container(Section#chunk_records:chunk_section.block_states, Index).


set_block_at_index(X, Y, Z, BlockId, #chunk_records:chunk_section{non_air_blocks = NonAir, fluid_count = Fluid, block_states = BlockStates} = Section)
  when X >= 0, X =< 15, Y >= 0, Y =< 15, Z >= 0, Z =< 15 ->
    Index = X + (Z bsl 4) + (Y bsl 8),
    OldBlockId = get_from_container(BlockStates, Index),
    if
        OldBlockId =:= BlockId ->
            Section;
        true ->
            NewBlockStates = set_in_container(blocks, Index, BlockId, BlockStates),
            NonAirDelta = non_air_delta(OldBlockId, BlockId),
            FluidDelta = fluid_delta(OldBlockId, BlockId),
            Section#chunk_records:chunk_section{
                non_air_blocks = NonAir + NonAirDelta,
                fluid_count = Fluid + FluidDelta,
                block_states = NewBlockStates
            }
    end.


get_biome_at_quart(Section, QX, QY, QZ) when QX >= 0, QX =< 3, QY >= 0, QY =< 3, QZ >= 0, QZ =< 3 ->
    Index = QX + (QZ bsl 2) + (QY bsl 4),
    get_from_container(Section#chunk_records:chunk_section.biomes, Index).


set_biome_at_quart(QX, QY, QZ, BiomeId, #chunk_records:chunk_section{biomes = Biomes} = Section)
  when QX >= 0, QX =< 3, QY >= 0, QY =< 3, QZ >= 0, QZ =< 3 ->
    Index = QX + (QZ bsl 2) + (QY bsl 4),
    OldBiomeId = get_from_container(Biomes, Index),
    if
        OldBiomeId =:= BiomeId ->
            Section;
        true ->
            NewBiomes = set_in_container(biomes, Index, BiomeId, Biomes),
            Section#chunk_records:chunk_section{biomes = NewBiomes}
    end.


is_air(0) ->
    true;
is_air(BlockId) ->
    try block_type_registry:id_to_name(BlockId) of
        'minecraft:air' -> true;
        'minecraft:cave_air' -> true;
        'minecraft:void_air' -> true;
        _ -> false
    catch
        error:unknown_id -> false
    end.


is_fluid(0) ->
    false;
is_fluid(BlockId) ->
    try block_type_registry:id_to_name(BlockId) of
        'minecraft:water' -> true;
        'minecraft:lava' -> true;
        'minecraft:bubble_column' -> true;
        'minecraft:kelp' -> true;
        'minecraft:kelp_plant' -> true;
        'minecraft:seagrass' -> true;
        'minecraft:tall_seagrass' -> true;
        _ ->
            case block_properties_registry:id_to_properties(BlockId) of
                #{<<"waterlogged">> := <<"true">>} -> true;
                _ -> false
            end
    catch
        error:unknown_id -> false
    end.


non_air_delta(OldBlockId, NewBlockId) ->
    case {is_air(OldBlockId), is_air(NewBlockId)} of
        {true, false} -> 1;
        {false, true} -> -1;
        _ -> 0
    end.


fluid_delta(OldBlockId, NewBlockId) ->
    case {is_fluid(OldBlockId), is_fluid(NewBlockId)} of
        {false, true} -> 1;
        {true, false} -> -1;
        _ -> 0
    end.


single_valued_id(Map) when is_map(Map) ->
    maps:get(0, Map, 0);
single_valued_id(Id) ->
    Id.


container_size(blocks) -> 4096;
container_size(biomes) -> 64.


bpe_for_count(blocks, Count) when Count =< 1 -> {single_valued, 0};
bpe_for_count(blocks, Count) when Count =< 16 -> {indirect, 4};
bpe_for_count(blocks, Count) when Count =< 32 -> {indirect, 5};
bpe_for_count(blocks, Count) when Count =< 64 -> {indirect, 6};
bpe_for_count(blocks, Count) when Count =< 128 -> {indirect, 7};
bpe_for_count(blocks, Count) when Count =< 256 -> {indirect, 8};
bpe_for_count(blocks, _Count) -> {direct, 15};
bpe_for_count(biomes, Count) when Count =< 1 -> {single_valued, 0};
bpe_for_count(biomes, Count) when Count =< 2 -> {indirect, 1};
bpe_for_count(biomes, Count) when Count =< 4 -> {indirect, 2};
bpe_for_count(biomes, Count) when Count =< 8 -> {indirect, 3};
bpe_for_count(biomes, _Count) -> {direct, 7}.


get_from_container(#chunk_records:paletted_container{type = single_valued, palette_index_to_id = Id}, _Index) ->
    single_valued_id(Id);
get_from_container(#chunk_records:paletted_container{type = indirect, palette_index_to_id = IdxToId, data = Data}, Index) when is_map(IdxToId) ->
    maps:get(array:get(Index, Data), IdxToId);
get_from_container(#chunk_records:paletted_container{type = direct, data = Data}, Index) ->
    array:get(Index, Data).


set_in_container(Kind, Index, Value, #chunk_records:paletted_container{type = single_valued, palette_index_to_id = Id} = Palette) ->
    OldId = single_valued_id(Id),
    if
        Value =:= OldId ->
            Palette;
        true ->
            {indirect, InitBpe} = bpe_for_count(Kind, 2),
            Data0 = array:new(container_size(Kind), [{default, 0}]),
            Data1 = array:set(Index, 1, Data0),
            #chunk_records:paletted_container{
                bits_per_entry = InitBpe,
                type = indirect,
                palette_index_to_id = #{0 => OldId, 1 => Value},
                palette_id_to_index = #{OldId => 0, Value => 1},
                top_index = 1,
                data = Data1
            }
    end;
set_in_container(Kind, Index, Value, #chunk_records:paletted_container{type = indirect, palette_index_to_id = IdxToId, palette_id_to_index = IdToIdx, top_index = TopIndex, data = Data} = Palette) when is_map(IdxToId), is_map(IdToIdx) ->
    case maps:find(Value, IdToIdx) of
        {ok, LocalIdx} ->
            Palette#chunk_records:paletted_container{data = array:set(Index, LocalIdx, Data)};
        error ->
            NewLocalIdx = TopIndex + 1,
            NewCount = NewLocalIdx + 1,
            case bpe_for_count(Kind, NewCount) of
                {indirect, NewBpe} ->
                    Palette#chunk_records:paletted_container{
                        bits_per_entry = NewBpe,
                        palette_index_to_id = maps:put(NewLocalIdx, Value, IdxToId),
                        palette_id_to_index = maps:put(Value, NewLocalIdx, IdToIdx),
                        top_index = NewLocalIdx,
                        data = array:set(Index, NewLocalIdx, Data)
                    };
                {direct, DirectBpe} ->
                    RemappedData = array:map(fun(_I, PaletteIdx) -> maps:get(PaletteIdx, IdxToId) end, Data),
                    DirectData = array:set(Index, Value, RemappedData),
                    #chunk_records:paletted_container{
                        bits_per_entry = DirectBpe,
                        type = direct,
                        palette_index_to_id = #{},
                        palette_id_to_index = #{},
                        top_index = 0,
                        data = DirectData
                    }
            end
    end;
set_in_container(_Kind, Index, Value, #chunk_records:paletted_container{type = direct, data = Data} = Palette) ->
    Palette#chunk_records:paletted_container{data = array:set(Index, Value, Data)}.

-doc """
Build a `#chunk_section{}` in a single pass from either `{uniform, BlockId}`
or a 4,096-entry block state ID list (indexed `X + (Z bsl 4) + (Y bsl 8)`),
paired with either a single biome ID or a 64-entry biome ID list.
""".
build_section_from_blocks(Blocks, Biomes) ->
    UseWgBlocks = wg_blocks:is_initialized(),
    {NonAirBlocks, FluidCount, BlockContainer} = build_block_container(Blocks, UseWgBlocks),
    BiomeContainer = build_biome_container(Biomes),
    #chunk_records:chunk_section{
        non_air_blocks = NonAirBlocks,
        fluid_count = FluidCount,
        block_states = BlockContainer,
        biomes = BiomeContainer
    }.

build_block_container({uniform, BlockId}, UseWgBlocks) when is_integer(BlockId) ->
    NonAir = case fast_is_air(UseWgBlocks, BlockId) of
        true -> 0;
        false -> 4096
    end,
    Fluid = case fast_is_fluid(UseWgBlocks, BlockId) of
        true -> 4096;
        false -> 0
    end,
    {NonAir, Fluid, single_valued_container(4096, BlockId)};
build_block_container(Blocks, UseWgBlocks) when is_list(Blocks) ->
    {Len, NonAir, Fluid, NextIdx, IdxToId, IdToIdx, LocalRev, PredCache} =
        scan_blocks(Blocks, UseWgBlocks, 0, 0, 0, 0, #{}, #{}, [], #{}),
    _ = PredCache,
    case Len of
        4096 -> ok;
        _ -> error({invalid_section_block_count, Len})
    end,
    Container = case NextIdx of
        1 ->
            OnlyId = maps:get(0, IdxToId),
            single_valued_container(4096, OnlyId);
        _ when NextIdx =< 256 ->
            {indirect, Bpe} = bpe_for_count(blocks, NextIdx),
            #chunk_records:paletted_container{
                bits_per_entry = Bpe,
                type = indirect,
                palette_index_to_id = IdxToId,
                palette_id_to_index = IdToIdx,
                top_index = NextIdx - 1,
                data = array:from_list(lists:reverse(LocalRev))
            };
        _ ->
            {direct, DirectBpe} = bpe_for_count(blocks, NextIdx),
            #chunk_records:paletted_container{
                bits_per_entry = DirectBpe,
                type = direct,
                palette_index_to_id = #{},
                palette_id_to_index = #{},
                top_index = 0,
                data = array:from_list(Blocks)
            }
    end,
    {NonAir, Fluid, Container}.

scan_blocks([], _UseWg, Len, NonAir, Fluid, NextIdx, IdxToId, IdToIdx, LocalRev, PredCache) ->
    {Len, NonAir, Fluid, NextIdx, IdxToId, IdToIdx, LocalRev, PredCache};
scan_blocks([BlockId | Rest], UseWg, Len, NonAir, Fluid, NextIdx, IdxToId, IdToIdx, LocalRev, PredCache) ->
    {{NonAirInc, FluidInc}, PredCache1} = case maps:find(BlockId, PredCache) of
        {ok, Cached} ->
            {Cached, PredCache};
        error ->
            NA = case fast_is_air(UseWg, BlockId) of true -> 0; false -> 1 end,
            FL = case fast_is_fluid(UseWg, BlockId) of true -> 1; false -> 0 end,
            Pair = {NA, FL},
            {Pair, PredCache#{BlockId => Pair}}
    end,
    {NextIdx1, IdxToId1, IdToIdx1, LocalRev1} = case NextIdx > 256 of
        true ->
            {NextIdx, IdxToId, IdToIdx, []};
        false ->
            case maps:find(BlockId, IdToIdx) of
                {ok, LocalIdx} ->
                    {NextIdx, IdxToId, IdToIdx, [LocalIdx | LocalRev]};
                error when NextIdx =:= 256 ->
                    {257, #{}, #{}, []};
                error ->
                    {NextIdx + 1,
                     IdxToId#{NextIdx => BlockId},
                     IdToIdx#{BlockId => NextIdx},
                     [NextIdx | LocalRev]}
            end
    end,
    scan_blocks(Rest, UseWg, Len + 1, NonAir + NonAirInc, Fluid + FluidInc,
                NextIdx1, IdxToId1, IdToIdx1, LocalRev1, PredCache1).

build_biome_container(BiomeId) when is_integer(BiomeId) ->
    single_valued_container(64, BiomeId);
build_biome_container(Biomes) when is_list(Biomes) ->
    {Len, NextIdx, IdxToId, IdToIdx, LocalRev} =
        scan_biomes(Biomes, 0, 0, #{}, #{}, []),
    case Len of
        64 -> ok;
        _ -> error({invalid_section_biome_count, Len})
    end,
    case NextIdx of
        1 ->
            OnlyId = maps:get(0, IdxToId),
            single_valued_container(64, OnlyId);
        _ when NextIdx =< 8 ->
            {indirect, Bpe} = bpe_for_count(biomes, NextIdx),
            #chunk_records:paletted_container{
                bits_per_entry = Bpe,
                type = indirect,
                palette_index_to_id = IdxToId,
                palette_id_to_index = IdToIdx,
                top_index = NextIdx - 1,
                data = array:from_list(lists:reverse(LocalRev))
            };
        _ ->
            {direct, DirectBpe} = bpe_for_count(biomes, NextIdx),
            #chunk_records:paletted_container{
                bits_per_entry = DirectBpe,
                type = direct,
                palette_index_to_id = #{},
                palette_id_to_index = #{},
                top_index = 0,
                data = array:from_list(Biomes)
            }
    end.

scan_biomes([], Len, NextIdx, IdxToId, IdToIdx, LocalRev) ->
    {Len, NextIdx, IdxToId, IdToIdx, LocalRev};
scan_biomes([BiomeId | Rest], Len, NextIdx, IdxToId, IdToIdx, LocalRev) ->
    {NextIdx1, IdxToId1, IdToIdx1, LocalRev1} = case NextIdx > 8 of
        true ->
            {NextIdx, IdxToId, IdToIdx, []};
        false ->
            case maps:find(BiomeId, IdToIdx) of
                {ok, LocalIdx} ->
                    {NextIdx, IdxToId, IdToIdx, [LocalIdx | LocalRev]};
                error when NextIdx =:= 8 ->
                    {9, #{}, #{}, []};
                error ->
                    {NextIdx + 1,
                     IdxToId#{NextIdx => BiomeId},
                     IdToIdx#{BiomeId => NextIdx},
                     [NextIdx | LocalRev]}
            end
    end,
    scan_biomes(Rest, Len + 1, NextIdx1, IdxToId1, IdToIdx1, LocalRev1).

single_valued_container(Size, Id) ->
    #chunk_records:paletted_container{
        bits_per_entry = 0,
        type = single_valued,
        palette_index_to_id = Id,
        palette_id_to_index = Id,
        top_index = 0,
        data = array:new(Size, [{default, 0}])
    }.

fast_is_air(true, BlockId) -> wg_blocks:is_air(BlockId);
fast_is_air(false, BlockId) -> is_air(BlockId).

fast_is_fluid(true, BlockId) -> wg_blocks:is_fluid(BlockId);
fast_is_fluid(false, BlockId) -> is_fluid(BlockId).

chunk_section_to_binary(#chunk_records:chunk_section{non_air_blocks = NonAirBlocks, fluid_count = FluidCount, block_states = BlockStates, biomes = Biomes}) ->
    NonAirBlocksEncoded = encode:encode_type(NonAirBlocks, short),
    FluidCountEncoded = encode:encode_type(FluidCount, short),
    BlockStatesEncoded = paletted_container_to_binary(BlockStates),
    BiomesEncoded = paletted_container_to_binary(Biomes),

    <<NonAirBlocksEncoded/binary, FluidCountEncoded/binary, BlockStatesEncoded/binary, BiomesEncoded/binary>>.
    
paletted_container_to_binary(#chunk_records:paletted_container{bits_per_entry = BitsPerEntry, type = Type, palette_index_to_id = PaletteIndexToId, palette_id_to_index = _PaletteIdToIdx, top_index = TopIndex, data = Data}) ->
    BitsPerEntryEncoded = encode:encode_type(BitsPerEntry, ubyte),
    case Type of
        single_valued ->
            Val = single_valued_id(PaletteIndexToId),
            PaletteValEncoded = encode:encode_type(Val, varint),
            <<BitsPerEntryEncoded/binary, PaletteValEncoded/binary>>;
        indirect when is_map(PaletteIndexToId) ->
            BlockIdsInOrder = [maps:get(I, PaletteIndexToId) || I <- lists:seq(0, TopIndex)],
            BlockIdsEncoded = encode:encode_type(BlockIdsInOrder, {prefixed_array, varint}),
            PackedLongs = pack_data(Data, BitsPerEntry),
            DataEncoded = list_to_binary([<<L:64/big-signed-integer>> || L <- PackedLongs]),
            <<BitsPerEntryEncoded/binary, BlockIdsEncoded/binary, DataEncoded/binary>>;
        direct ->
            PackedLongs = pack_data(Data, BitsPerEntry),
            DataEncoded = list_to_binary([<<L:64/big-signed-integer>> || L <- PackedLongs]),
            <<BitsPerEntryEncoded/binary, DataEncoded/binary>>
    end.

pack_data(Data, BitsPerEntry) when is_list(Data) ->
    EntriesPerLong = 64 div BitsPerEntry,
    pack_data_loop(Data, BitsPerEntry, EntriesPerLong, []);
pack_data(DataArray, BitsPerEntry) ->
    pack_data(array:to_list(DataArray), BitsPerEntry).

pack_data_loop([], _BitsPerEntry, _EntriesPerLong, Acc) ->
    lists:reverse(Acc);
pack_data_loop(RemainingData, BitsPerEntry, EntriesPerLong, Acc) ->
    {Chunk, Rest} = split_at(EntriesPerLong, RemainingData, []),
    Long = pack_long(Chunk, BitsPerEntry, 0, 0),
    pack_data_loop(Rest, BitsPerEntry, EntriesPerLong, [Long | Acc]).

split_at(0, List, Acc) ->
    {lists:reverse(Acc), List};
split_at(_N, [], Acc) ->
    {lists:reverse(Acc), []};
split_at(N, [H | T], Acc) ->
    split_at(N - 1, T, [H | Acc]).

pack_long([], _BitsPerEntry, _Shift, AccLong) ->
    AccLong;
pack_long([Val | Rest], BitsPerEntry, Shift, AccLong) ->
    MaskedVal = Val band ((1 bsl BitsPerEntry) - 1),
    NewLong = AccLong bor (MaskedVal bsl Shift),
    pack_long(Rest, BitsPerEntry, Shift + BitsPerEntry, NewLong).

encode_chunk_column_data(#chunk_records:chunk_column{chunk_sections = Sections}) ->
    %% Iterate in order from section -4 to 19
    SectionsBinary = list_to_binary([
        chunk_section_to_binary(maps:get(Idx, Sections)) 
        || Idx <- lists:seq(-4, 19)
    ]),
    DataLenEncoded = encode:encode_type(byte_size(SectionsBinary), varint),
    <<DataLenEncoded/binary, SectionsBinary/binary>>.



default_light_data() ->
    FullSkyLightArray = <<128, 16, (binary:copy(<<16#FF>>, 2048))/binary>>,
    #packet_records:light_data{
        sky_light_mask = 16#3FFFFFF,  %% 26 bits set for 26 sections (-5 to 20)
        block_light_mask = 0,
        empty_sky_light_mask = 0,
        empty_block_light_mask = 16#3FFFFFF,  %% 26 bits set
        sky_light_arrays = lists:duplicate(26, FullSkyLightArray),
        block_light_arrays = []
    }.

default_heightmaps_nbt() ->
    #packet_records:nbt{nbt = [{tag_compound, "", []}]}.

chunk_column_to_level_chunk_record({ok, ChunkColumn}) ->
    chunk_column_to_level_chunk_record(ChunkColumn);
chunk_column_to_level_chunk_record(#chunk_records:chunk_column{
    x = X,
    z = Z,
    heightmaps = Heightmaps,
    block_entities = BlockEntities,
    light = MaybeLight
} = ChunkColumn) ->
    DataBinary = encode_chunk_column_data(ChunkColumn),
    LightData = case MaybeLight of
        undefined -> default_light_data();
        #packet_records:light_data{} = LD -> LD
    end,
    #chunk_records:'minecraft:level_chunk_with_light'{
        chunk_x = X,
        chunk_z = Z,
        heightmaps = wg_heightmaps:to_network_heightmaps(Heightmaps),
        data = DataBinary,
        block_entities = BlockEntities,
        light = LightData
    }.

chunk_column_to_level_chunk_tuple({ok, ChunkColumn}) ->
    chunk_column_to_level_chunk_tuple(ChunkColumn);
chunk_column_to_level_chunk_tuple(#chunk_records:chunk_column{
    x = X,
    z = Z,
    heightmaps = Heightmaps,
    block_entities = BlockEntities,
    light = MaybeLight
} = ChunkColumn) ->
    DataBinary = encode_chunk_column_data(ChunkColumn),
    LightData = case MaybeLight of
        undefined -> default_light_data();
        #packet_records:light_data{} = LD -> LD
    end,
    {'minecraft:level_chunk_with_light', [
        X,
        Z,
        wg_heightmaps:to_network_heightmaps(Heightmaps),
        DataBinary,
        BlockEntities,
        LightData
    ]}.



%% initial setup

all_stone() ->
    Blocks = array:new(4096, [{default, 0}]),
    Biomes = array:new(64, [{default, 0}]),
    #chunk_records:chunk_section{
        non_air_blocks = 4096,
        fluid_count = 0,
        block_states = #chunk_records:paletted_container{
            bits_per_entry = 0,
            type = single_valued,
            palette_index_to_id = 1,
            palette_id_to_index = 1,
            top_index = 0,
            data = Blocks
        },
        biomes = #chunk_records:paletted_container{
            bits_per_entry = 0,
            type = single_valued,
            palette_index_to_id = 0,
            palette_id_to_index = 0,
            top_index = 0,
            data = Biomes
        }
    }.
all_air() ->
    Blocks = array:new(4096, [{default, 0}]),
    Biomes = array:new(64, [{default, 0}]),
    #chunk_records:chunk_section{
        non_air_blocks = 0,
        fluid_count = 0,
        block_states = #chunk_records:paletted_container{
            bits_per_entry = 0,
            type = single_valued,
            palette_index_to_id = 0,
            palette_id_to_index = 0,
            top_index = 0,
            data = Blocks
        },
        biomes = #chunk_records:paletted_container{
            bits_per_entry = 0,
            type = single_valued,
            palette_index_to_id = 0,
            palette_id_to_index = 0,
            top_index = 0,
            data = Biomes
        }
    }.

air_chunk_column() ->
    #chunk_records:chunk_column{
        x = 0,
        z = 0,
        min_y = -64,
        max_y = 320,
        chunk_sections = maps:from_list([{I, all_air()} || I <- lists:seq(-4, 19)])
    }.

normal_chunk_column(X, Z) ->
    #chunk_records:chunk_column{
        x = X,
        z = Z,
        min_y = -64,
        max_y = 320,
        chunk_sections = maps:from_list([{I, all_stone()} || I <- lists:seq(-4, 3)] ++ [{I, all_air()} || I <- lists:seq(4, 19)])
    }.
