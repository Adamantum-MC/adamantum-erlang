-module(chunk_palette_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

%% -------------------------------------------------------------------
%% Block BPE progression & data preservation
%% -------------------------------------------------------------------

block_single_valued_noop_test() ->
    Air = chunk:all_air(),
    Air2 = chunk:set_block_at_index(3, 4, 5, 0, Air),
    ?assertEqual(Air, Air2),
    ?assertEqual(0, (Air2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(single_valued, (Air2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),

    Stone = chunk:all_stone(),
    Stone2 = chunk:set_block_at_index(7, 8, 9, 1, Stone),
    ?assertEqual(Stone, Stone2),
    ?assertEqual(0, (Stone2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(single_valued, (Stone2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type).

block_bpe_progression_from_air_test() ->
    %% Start with 1 unique block (0 = air) -> single_valued BPE 0
    S0 = chunk:all_air(),
    ?assertEqual(0, (S0#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(single_valued, (S0#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),

    %% Add 2nd unique block (ID 1) -> indirect BPE 4
    S2 = set_unique_blocks(S0, 1, 1),
    ?assertEqual(indirect, (S2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(4, (S2#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% Up to 16 unique blocks (IDs 0..15) -> indirect BPE 4
    S16 = set_unique_blocks(S2, 2, 15),
    ?assertEqual(indirect, (S16#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(4, (S16#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 17th unique block (ID 16) -> indirect BPE 5
    S17 = set_unique_blocks(S16, 16, 16),
    ?assertEqual(indirect, (S17#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(5, (S17#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 32 unique blocks (IDs 0..31) -> indirect BPE 5
    S32 = set_unique_blocks(S17, 17, 31),
    ?assertEqual(5, (S32#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 33rd unique block -> indirect BPE 6
    S33 = set_unique_blocks(S32, 32, 32),
    ?assertEqual(6, (S33#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 64 unique blocks -> indirect BPE 6
    S64 = set_unique_blocks(S33, 33, 63),
    ?assertEqual(6, (S64#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 65th unique block -> indirect BPE 7
    S65 = set_unique_blocks(S64, 64, 64),
    ?assertEqual(7, (S65#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 128 unique blocks -> indirect BPE 7
    S128 = set_unique_blocks(S65, 65, 127),
    ?assertEqual(7, (S128#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 129th unique block -> indirect BPE 8
    S129 = set_unique_blocks(S128, 128, 128),
    ?assertEqual(8, (S129#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 256 unique blocks (IDs 0..255) -> indirect BPE 8
    S256 = set_unique_blocks(S129, 129, 255),
    ?assertEqual(indirect, (S256#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(8, (S256#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% 257th unique block (ID 256) -> direct BPE 15
    S257 = set_unique_blocks(S256, 256, 256),
    ?assertEqual(direct, (S257#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(15, (S257#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),

    %% Verify all 256 written positions plus unmodified default positions (0)
    lists:foreach(
        fun(N) ->
            {X, Y, Z} = index_to_block_coords(N),
            ?assertEqual(N, chunk:get_block_at_index(S257, X, Y, Z))
        end,
        lists:seq(1, 256)
    ),
    ?assertEqual(0, chunk:get_block_at_index(S257, 0, 0, 0)),
    ?assertEqual(0, chunk:get_block_at_index(S257, 15, 15, 15)),

    %% Subsequent writes in direct mode (including max state ID 32365)
    S258 = chunk:set_block_at_index(15, 15, 15, 32365, S257),
    ?assertEqual(direct, (S258#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(15, (S258#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(32365, chunk:get_block_at_index(S258, 15, 15, 15)),
    ?assertEqual(256, chunk:get_block_at_index(S258, 0, 1, 0)).

block_indirect_to_direct_from_all_stone_test() ->
    %% Default ID is 1 (stone) instead of 0 (air): verifies array:map remaps unset defaults to 1
    S0 = chunk:all_stone(),
    %% Write 256 new unique block IDs (1001..1256) at indices 1..256 -> total 257 unique IDs -> direct BPE 15
    SFinal = lists:foldl(
        fun(N, Sec) ->
            {X, Y, Z} = index_to_block_coords(N),
            chunk:set_block_at_index(X, Y, Z, 1000 + N, Sec)
        end,
        S0,
        lists:seq(1, 256)
    ),
    ?assertEqual(direct, (SFinal#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(15, (SFinal#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    lists:foreach(
        fun(N) ->
            {X, Y, Z} = index_to_block_coords(N),
            ?assertEqual(1000 + N, chunk:get_block_at_index(SFinal, X, Y, Z))
        end,
        lists:seq(1, 256)
    ),
    %% Unmodified entries must still read as 1 (stone), not 0!
    ?assertEqual(1, chunk:get_block_at_index(SFinal, 0, 0, 0)),
    ?assertEqual(1, chunk:get_block_at_index(SFinal, 15, 15, 15)),
    ?assertEqual(1, chunk:get_block_at_index(SFinal, 5, 5, 5)).

block_overwrite_existing_indirect_no_bpe_bump_test() ->
    S0 = chunk:all_air(),
    %% 16 unique blocks (0 and 1..15) -> BPE 4
    S16 = set_unique_blocks(S0, 1, 15),
    ?assertEqual(4, (S16#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(15, (S16#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.top_index),

    %% Overwrite another coordinate with already-present ID 7
    S16b = chunk:set_block_at_index(10, 10, 10, 7, S16),
    ?assertEqual(4, (S16b#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(15, (S16b#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.top_index),
    ?assertEqual(7, chunk:get_block_at_index(S16b, 10, 10, 10)),
    ?assertEqual(16, S16b#chunk_records:chunk_section.non_air_blocks).

%% -------------------------------------------------------------------
%% non_air_blocks and fluid_count tracking
%% -------------------------------------------------------------------

non_air_and_fluid_counts_test() ->
    Air = 0,
    Stone = 1,
    Water = 86,
    FlowingWater = 90,
    Lava = 102,
    CaveAir = 15293,
    VoidAir = 15292,
    WaterloggedStairs = 3907,
    DryStairs = 3908,
    Kelp = 15062,
    KelpPlant = 15088,
    Seagrass = 2254,
    TallSeagrass = 2255,
    BubbleColumn = 15294,

    S0 = chunk:all_air(),
    ?assertEqual(0, S0#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S0#chunk_records:chunk_section.fluid_count),

    %% Air -> Stone
    S1 = chunk:set_block_at_index(0, 0, 0, Stone, S0),
    ?assertEqual(1, S1#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S1#chunk_records:chunk_section.fluid_count),

    %% Stone -> Stone (no-op)
    S2 = chunk:set_block_at_index(0, 0, 0, Stone, S1),
    ?assertEqual(1, S2#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S2#chunk_records:chunk_section.fluid_count),

    %% Air -> cave_air and Air -> void_air (non_air stays 1, fluid stays 0)
    S3 = chunk:set_block_at_index(1, 0, 0, CaveAir, S2),
    S4 = chunk:set_block_at_index(2, 0, 0, VoidAir, S3),
    ?assertEqual(1, S4#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S4#chunk_records:chunk_section.fluid_count),

    %% Stone -> cave_air (non_air drops to 0)
    S5 = chunk:set_block_at_index(0, 0, 0, CaveAir, S4),
    ?assertEqual(0, S5#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S5#chunk_records:chunk_section.fluid_count),

    %% Air -> Water & FlowingWater & Lava
    S6 = chunk:set_block_at_index(3, 0, 0, Water, S5),
    ?assertEqual(1, S6#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(1, S6#chunk_records:chunk_section.fluid_count),
    S7 = chunk:set_block_at_index(4, 0, 0, FlowingWater, S6),
    S8 = chunk:set_block_at_index(5, 0, 0, Lava, S7),
    ?assertEqual(3, S8#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(3, S8#chunk_records:chunk_section.fluid_count),

    %% Water -> Lava (net 0 for both)
    S9 = chunk:set_block_at_index(3, 0, 0, Lava, S8),
    ?assertEqual(3, S9#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(3, S9#chunk_records:chunk_section.fluid_count),

    %% Lava -> Stone (non_air stays 3, fluid drops to 2)
    S10 = chunk:set_block_at_index(3, 0, 0, Stone, S9),
    ?assertEqual(3, S10#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(2, S10#chunk_records:chunk_section.fluid_count),

    %% FlowingWater -> Air (both drop by 1)
    S11 = chunk:set_block_at_index(4, 0, 0, Air, S10),
    ?assertEqual(2, S11#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(1, S11#chunk_records:chunk_section.fluid_count),

    %% Waterlogged stairs vs Dry stairs
    S12 = chunk:set_block_at_index(6, 0, 0, WaterloggedStairs, S11),
    ?assertEqual(3, S12#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(2, S12#chunk_records:chunk_section.fluid_count),
    S13 = chunk:set_block_at_index(6, 0, 0, DryStairs, S12),
    ?assertEqual(3, S13#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(1, S13#chunk_records:chunk_section.fluid_count),

    %% Always-waterlogged plants & bubble column
    S14 = lists:foldl(
        fun({X, Id}, Sec) -> chunk:set_block_at_index(X, 1, 0, Id, Sec) end,
        S13,
        [{0, Kelp}, {1, KelpPlant}, {2, Seagrass}, {3, TallSeagrass}, {4, BubbleColumn}]
    ),
    ?assertEqual(8, S14#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(6, S14#chunk_records:chunk_section.fluid_count).

non_air_and_fluid_across_direct_and_back_test() ->
    %% Start all_stone (4096 non_air, 0 fluid), transition to direct mode with waters and airs
    S0 = chunk:all_stone(),
    ?assertEqual(4096, S0#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S0#chunk_records:chunk_section.fluid_count),

    %% Put 256 non-fluid non-air blocks (IDs 1001..1256) at indices 1..256 -> direct BPE 15
    S1 = lists:foldl(
        fun(N, Sec) ->
            {X, Y, Z} = index_to_block_coords(N),
            chunk:set_block_at_index(X, Y, Z, 1000 + N, Sec)
        end,
        S0,
        lists:seq(1, 256)
    ),
    ?assertEqual(direct, (S1#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(4096, S1#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, S1#chunk_records:chunk_section.fluid_count),

    %% Replace 3 positions with water (86) and 2 positions with air (0)
    S2 = chunk:set_block_at_index(0, 0, 0, 86, S1),
    S3 = chunk:set_block_at_index(1, 0, 0, 86, S2),
    S4 = chunk:set_block_at_index(2, 0, 0, 86, S3),
    S5 = chunk:set_block_at_index(3, 0, 0, 0, S4),
    S6 = chunk:set_block_at_index(4, 0, 0, 0, S5),
    ?assertEqual(4094, S6#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(3, S6#chunk_records:chunk_section.fluid_count),

    %% Clear one water back to air
    S7 = chunk:set_block_at_index(0, 0, 0, 0, S6),
    ?assertEqual(4093, S7#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(2, S7#chunk_records:chunk_section.fluid_count).

%% -------------------------------------------------------------------
%% Biome quart getter/setter
%% -------------------------------------------------------------------

biome_all_64_coords_distinct_test() ->
    S0 = chunk:all_air(),
    Coords = [{QX, QY, QZ} || QY <- lists:seq(0, 3), QZ <- lists:seq(0, 3), QX <- lists:seq(0, 3)],
    ?assertEqual(64, length(Coords)),

    %% Assign unique biome IDs (0..63, plus 65 at index 0) so every quart has a distinct ID
    S1 = lists:foldl(
        fun({Idx, {QX, QY, QZ}}, Sec) ->
            BiomeId = if Idx =:= 0 -> 65; true -> Idx end,
            chunk:set_biome_at_quart(QX, QY, QZ, BiomeId, Sec)
        end,
        S0,
        lists:zip(lists:seq(0, 63), Coords)
    ),
    ?assertEqual(direct, (S1#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(7, (S1#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    lists:foreach(
        fun({Idx, {QX, QY, QZ}}) ->
            Expected = if Idx =:= 0 -> 65; true -> Idx end,
            ?assertEqual(Expected, chunk:get_biome_at_quart(S1, QX, QY, QZ))
        end,
        lists:zip(lists:seq(0, 63), Coords)
    ).

biome_bpe_progression_test() ->
    S0 = chunk:all_air(),
    %% No-op setting same biome (0) keeps single_valued BPE 0
    S0b = chunk:set_biome_at_quart(1, 2, 3, 0, S0),
    ?assertEqual(S0, S0b),
    ?assertEqual(single_valued, (S0b#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(0, (S0b#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 2 unique biomes (0, 10) -> indirect BPE 1
    S2 = chunk:set_biome_at_quart(0, 0, 0, 10, S0),
    ?assertEqual(indirect, (S2#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(1, (S2#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 3 unique biomes -> indirect BPE 2
    S3 = chunk:set_biome_at_quart(1, 0, 0, 11, S2),
    ?assertEqual(2, (S3#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 4 unique biomes -> indirect BPE 2
    S4 = chunk:set_biome_at_quart(2, 0, 0, 12, S3),
    ?assertEqual(2, (S4#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 5 unique biomes -> indirect BPE 3
    S5 = chunk:set_biome_at_quart(3, 0, 0, 13, S4),
    ?assertEqual(3, (S5#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 8 unique biomes -> indirect BPE 3
    S8 = lists:foldl(
        fun({QX, Id}, Sec) -> chunk:set_biome_at_quart(QX, 1, 0, Id, Sec) end,
        S5,
        [{0, 14}, {1, 15}, {2, 16}]
    ),
    ?assertEqual(indirect, (S8#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(3, (S8#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),

    %% 9th unique biome -> direct BPE 7
    S9 = chunk:set_biome_at_quart(3, 1, 0, 17, S8),
    ?assertEqual(direct, (S9#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(7, (S9#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(17, chunk:get_biome_at_quart(S9, 3, 1, 0)),
    ?assertEqual(0, chunk:get_biome_at_quart(S9, 3, 3, 3)).

biome_indirect_to_direct_nonzero_default_test() ->
    %% Start with single_valued biome 5
    S0 = chunk:all_air(),
    SingleBiome5 = #chunk_records:paletted_container{
        bits_per_entry = 0,
        type = single_valued,
        palette_index_to_id = 5,
        palette_id_to_index = 5,
        top_index = 0,
        data = array:new(64, [{default, 0}])
    },
    S1 = S0#chunk_records:chunk_section{biomes = SingleBiome5},
    ?assertEqual(5, chunk:get_biome_at_quart(S1, 2, 2, 2)),

    %% Add 8 distinct new biomes (20..27) -> 9 total -> direct BPE 7
    S2 = lists:foldl(
        fun(N, Sec) ->
            chunk:set_biome_at_quart(N rem 4, N div 4, 0, 20 + N, Sec)
        end,
        S1,
        lists:seq(0, 7)
    ),
    ?assertEqual(direct, (S2#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(7, (S2#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),
    lists:foreach(
        fun(N) ->
            ?assertEqual(20 + N, chunk:get_biome_at_quart(S2, N rem 4, N div 4, 0))
        end,
        lists:seq(0, 7)
    ),
    %% Unmodified quarts must retain biome 5
    ?assertEqual(5, chunk:get_biome_at_quart(S2, 3, 3, 3)),
    ?assertEqual(5, chunk:get_biome_at_quart(S2, 0, 0, 1)).

coordinate_bounds_guards_test() ->
    S = chunk:all_air(),
    ?assertError(function_clause, chunk:get_block_at_index(S, -1, 0, 0)),
    ?assertError(function_clause, chunk:get_block_at_index(S, 16, 0, 0)),
    ?assertError(function_clause, chunk:get_block_at_index(S, 0, -1, 0)),
    ?assertError(function_clause, chunk:get_block_at_index(S, 0, 16, 0)),
    ?assertError(function_clause, chunk:get_block_at_index(S, 0, 0, -1)),
    ?assertError(function_clause, chunk:get_block_at_index(S, 0, 0, 16)),

    ?assertError(function_clause, chunk:set_block_at_index(-1, 0, 0, 1, S)),
    ?assertError(function_clause, chunk:set_block_at_index(16, 0, 0, 1, S)),
    ?assertError(function_clause, chunk:set_block_at_index(0, -1, 0, 1, S)),
    ?assertError(function_clause, chunk:set_block_at_index(0, 16, 0, 1, S)),
    ?assertError(function_clause, chunk:set_block_at_index(0, 0, -1, 1, S)),
    ?assertError(function_clause, chunk:set_block_at_index(0, 0, 16, 1, S)),

    ?assertError(function_clause, chunk:get_biome_at_quart(S, -1, 0, 0)),
    ?assertError(function_clause, chunk:get_biome_at_quart(S, 4, 0, 0)),
    ?assertError(function_clause, chunk:get_biome_at_quart(S, 0, -1, 0)),
    ?assertError(function_clause, chunk:get_biome_at_quart(S, 0, 4, 0)),
    ?assertError(function_clause, chunk:get_biome_at_quart(S, 0, 0, -1)),
    ?assertError(function_clause, chunk:get_biome_at_quart(S, 0, 0, 4)),

    ?assertError(function_clause, chunk:set_biome_at_quart(-1, 0, 0, 1, S)),
    ?assertError(function_clause, chunk:set_biome_at_quart(4, 0, 0, 1, S)),
    ?assertError(function_clause, chunk:set_biome_at_quart(0, -1, 0, 1, S)),
    ?assertError(function_clause, chunk:set_biome_at_quart(0, 4, 0, 1, S)),
    ?assertError(function_clause, chunk:set_biome_at_quart(0, 0, -1, 1, S)),
    ?assertError(function_clause, chunk:set_biome_at_quart(0, 0, 4, 1, S)).

%% -------------------------------------------------------------------
%% Protocol 776 binary wire round-trip verification
%% -------------------------------------------------------------------

wire_round_trip_all_block_bpes_test() ->
    %% {UniqueNewBlocks, ExpectedBpe, ExpectedLongCount}
    Cases = [
        {0,   0,  0},
        {15,  4,  256},
        {16,  5,  342},
        {32,  6,  410},
        {64,  7,  456},
        {128, 8,  512},
        {256, 15, 1024}
    ],
    lists:foreach(
        fun({NumUnique, ExpectedBpe, ExpectedLongs}) ->
            S0 = chunk:all_air(),
            S1 = set_unique_blocks(S0, 1, NumUnique),
            %% For direct mode, also write max block state ID 32365 at (15, 15, 15)
            S2 = case ExpectedBpe of
                15 -> chunk:set_block_at_index(15, 15, 15, 32365, S1);
                _ -> S1
            end,
            Bin = chunk:chunk_section_to_binary(S2),
            Decoded = decode_chunk_section(Bin),
            ?assertEqual(S2#chunk_records:chunk_section.non_air_blocks, maps:get(non_air_blocks, Decoded)),
            ?assertEqual(S2#chunk_records:chunk_section.fluid_count, maps:get(fluid_count, Decoded)),
            ?assertEqual(ExpectedBpe, maps:get(block_bpe, Decoded)),
            ?assertEqual(ExpectedLongs, maps:get(block_longs, Decoded)),
            DecodedBlocks = maps:get(blocks, Decoded),
            ?assertEqual(4096, length(DecodedBlocks)),
            ExpectedBlocks = [
                begin
                    {X, Y, Z} = index_to_block_coords(I),
                    chunk:get_block_at_index(S2, X, Y, Z)
                end
                || I <- lists:seq(0, 4095)
            ],
            ?assertEqual(ExpectedBlocks, DecodedBlocks)
        end,
        Cases
    ).

wire_round_trip_all_biome_bpes_test() ->
    %% {BiomeWrites, ExpectedBpe, ExpectedLongCount}
    %% Note: placing biome 10 at quart (3,3,3) sets index 63 -> bit 63 of the 64-bit long in BPE 1!
    Cases = [
        {[], 0, 0},
        {[{{3, 3, 3}, 10}], 1, 1},
        {[{{0, 0, 0}, 10}, {{1, 0, 0}, 11}, {{3, 3, 3}, 12}], 2, 2},
        {[{{QX, 0, 0}, 10 + QX} || QX <- lists:seq(0, 3)] ++
         [{{QX, 1, 0}, 14 + QX} || QX <- lists:seq(0, 2)], 3, 4},
        {[{{QX, QY, 0}, 10 + QX + QY * 4} || QY <- [0, 1], QX <- lists:seq(0, 3)] ++
         [{{3, 3, 3}, 65}], 7, 8}
    ],
    lists:foreach(
        fun({Writes, ExpectedBpe, ExpectedLongs}) ->
            S0 = chunk:all_air(),
            S1 = lists:foldl(
                fun({{QX, QY, QZ}, BiomeId}, Sec) ->
                    chunk:set_biome_at_quart(QX, QY, QZ, BiomeId, Sec)
                end,
                S0,
                Writes
            ),
            Bin = chunk:chunk_section_to_binary(S1),
            Decoded = decode_chunk_section(Bin),
            ?assertEqual(ExpectedBpe, maps:get(biome_bpe, Decoded)),
            ?assertEqual(ExpectedLongs, maps:get(biome_longs, Decoded)),
            DecodedBiomes = maps:get(biomes, Decoded),
            ?assertEqual(64, length(DecodedBiomes)),
            ExpectedBiomes = [
                begin
                    {QX, QY, QZ} = index_to_biome_coords(I),
                    chunk:get_biome_at_quart(S1, QX, QY, QZ)
                end
                || I <- lists:seq(0, 63)
            ],
            ?assertEqual(ExpectedBiomes, DecodedBiomes)
        end,
        Cases
    ).

wire_round_trip_mixed_section_test() ->
    S0 = chunk:all_air(),
    %% Mix solid blocks, cave_air, water, waterlogged stairs, and biomes
    S1 = chunk:set_block_at_index(0, 0, 0, 1, S0),
    S2 = chunk:set_block_at_index(1, 0, 0, 86, S1),
    S3 = chunk:set_block_at_index(2, 0, 0, 3907, S2),
    S4 = chunk:set_block_at_index(3, 0, 0, 15293, S3),
    S5 = chunk:set_block_at_index(15, 15, 15, 102, S4),
    S6 = chunk:set_biome_at_quart(0, 0, 0, 1, S5),
    S7 = chunk:set_biome_at_quart(2, 1, 3, 42, S6),

    Bin = chunk:chunk_section_to_binary(S7),
    Decoded = decode_chunk_section(Bin),
    ?assertEqual(4, maps:get(non_air_blocks, Decoded)),
    ?assertEqual(3, maps:get(fluid_count, Decoded)),
    ?assertEqual(4, maps:get(block_bpe, Decoded)),
    ?assertEqual(2, maps:get(biome_bpe, Decoded)),

    ExpectedBlocks = [
        begin
            {X, Y, Z} = index_to_block_coords(I),
            chunk:get_block_at_index(S7, X, Y, Z)
        end
        || I <- lists:seq(0, 4095)
    ],
    ExpectedBiomes = [
        begin
            {QX, QY, QZ} = index_to_biome_coords(I),
            chunk:get_biome_at_quart(S7, QX, QY, QZ)
        end
        || I <- lists:seq(0, 63)
    ],
    ?assertEqual(ExpectedBlocks, maps:get(blocks, Decoded)),
    ?assertEqual(ExpectedBiomes, maps:get(biomes, Decoded)).

%% -------------------------------------------------------------------
%% Helpers
%% -------------------------------------------------------------------

set_unique_blocks(Section, FromId, ToId) when FromId > ToId ->
    Section;
set_unique_blocks(Section, FromId, ToId) ->
    lists:foldl(
        fun(Id, Sec) ->
            {X, Y, Z} = index_to_block_coords(Id),
            chunk:set_block_at_index(X, Y, Z, Id, Sec)
        end,
        Section,
        lists:seq(FromId, ToId)
    ).

index_to_block_coords(Idx) ->
    X = Idx band 15,
    Z = (Idx bsr 4) band 15,
    Y = (Idx bsr 8) band 15,
    {X, Y, Z}.

index_to_biome_coords(Idx) ->
    QX = Idx band 3,
    QZ = (Idx bsr 2) band 3,
    QY = (Idx bsr 4) band 3,
    {QX, QY, QZ}.

decode_chunk_section(<<NonAir:16/big-signed-integer, Fluid:16/big-signed-integer, Rest0/binary>>) ->
    {BlockBpe, BlockLongCount, Blocks, Rest1} = decode_paletted_container(blocks, 4096, Rest0),
    {BiomeBpe, BiomeLongCount, Biomes, Rest2} = decode_paletted_container(biomes, 64, Rest1),
    ?assertEqual(<<>>, Rest2),
    #{
        non_air_blocks => NonAir,
        fluid_count => Fluid,
        block_bpe => BlockBpe,
        block_longs => BlockLongCount,
        blocks => Blocks,
        biome_bpe => BiomeBpe,
        biome_longs => BiomeLongCount,
        biomes => Biomes
    }.

decode_paletted_container(_Kind, EntryCount, <<0:8, Rest0/binary>>) ->
    {Val, Rest1} = decode_varint(Rest0),
    {0, 0, lists:duplicate(EntryCount, Val), Rest1};
decode_paletted_container(blocks, EntryCount, <<Bpe:8, Rest0/binary>>) when Bpe >= 4, Bpe =< 8 ->
    decode_indirect(Bpe, EntryCount, Rest0);
decode_paletted_container(biomes, EntryCount, <<Bpe:8, Rest0/binary>>) when Bpe >= 1, Bpe =< 3 ->
    decode_indirect(Bpe, EntryCount, Rest0);
decode_paletted_container(blocks, EntryCount, <<15:8, Rest0/binary>>) ->
    decode_direct(15, EntryCount, Rest0);
decode_paletted_container(biomes, EntryCount, <<7:8, Rest0/binary>>) ->
    decode_direct(7, EntryCount, Rest0).

decode_indirect(Bpe, EntryCount, Bin) ->
    {PaletteLen, Rest0} = decode_varint(Bin),
    {Palette, Rest1} = decode_varints(PaletteLen, Rest0, []),
    {Indices, LongCount, Rest2} = unpack_longs(Bpe, EntryCount, Rest1),
    Values = [lists:nth(Idx + 1, Palette) || Idx <- Indices],
    {Bpe, LongCount, Values, Rest2}.

decode_direct(Bpe, EntryCount, Bin) ->
    {Values, LongCount, Rest} = unpack_longs(Bpe, EntryCount, Bin),
    {Bpe, LongCount, Values, Rest}.

unpack_longs(Bpe, EntryCount, Bin) ->
    EntriesPerLong = 64 div Bpe,
    LongCount = (EntryCount + EntriesPerLong - 1) div EntriesPerLong,
    {Longs, Rest} = read_longs(LongCount, Bin, []),
    Mask = (1 bsl Bpe) - 1,
    AllEntries = lists:flatmap(
        fun(Long) ->
            [(Long bsr (I * Bpe)) band Mask || I <- lists:seq(0, EntriesPerLong - 1)]
        end,
        Longs
    ),
    {lists:sublist(AllEntries, EntryCount), LongCount, Rest}.

read_longs(0, Rest, Acc) ->
    {lists:reverse(Acc), Rest};
read_longs(N, <<L:64/big-unsigned-integer, Rest/binary>>, Acc) ->
    read_longs(N - 1, Rest, [L | Acc]).

decode_varints(0, Rest, Acc) ->
    {lists:reverse(Acc), Rest};
decode_varints(N, Bin, Acc) ->
    {V, Rest} = decode_varint(Bin),
    decode_varints(N - 1, Rest, [V | Acc]).

decode_varint(Bin) ->
    decode_varint(Bin, 0, 0).

decode_varint(<<1:1, Val:7, Rest/binary>>, Shift, Acc) ->
    decode_varint(Rest, Shift + 7, Acc bor (Val bsl Shift));
decode_varint(<<0:1, Val:7, Rest/binary>>, Shift, Acc) ->
    {Acc bor (Val bsl Shift), Rest}.
