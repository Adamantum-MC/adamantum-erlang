-module(wg_phase3_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_phase3_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
         {"Biome registry IDs match registry_loader order (all 66 entries)", fun test_biome_registry_alignment/0},
         {"7D R-tree matches brute-force search and warm-start cache", fun test_rtree_exactness_and_cache/0},
         {"Multi-chunk Overworld biome diversity and quart round-trip", fun test_overworld_biomes_and_quarts/0},
         {"Aquifer inputs enabled/disabled, sea-level water, deep lava, no sky water", fun test_aquifer_inputs_and_solver/0},
         {"Aquifer river/ocean columns fill water cleanly up to sea_level - 1", fun test_aquifer_river_and_ocean_water_level/0},
         {"Ore veins enabled/disabled, copper & iron vein blocks and Y bounds", fun test_ore_veins_synthetic_and_overworld/0},
         {"Heightmaps pack/unpack, all 5 types with leaves/water/stone, packet encoding", fun test_heightmaps_and_packet/0}
     ]}.

setup() ->
    clear_state(),
    ok.

cleanup(_State) ->
    clear_state(),
    ok.

clear_state() ->
    try persistent_term:erase({wg_config, settings}) catch _:_ -> ok end,
    try persistent_term:erase({wg_blocks, table}) catch _:_ -> ok end,
    try persistent_term:erase({wg_biome_source, table}) catch _:_ -> ok end,
    ok.

%%====================================================================
%% Biome Registry & R-Tree Tests
%%====================================================================

test_biome_registry_alignment() ->
    ok = wg_biome_source:init(),
    ExpectedNames = registry_loader:get_registry_entry_names("minecraft:worldgen/biome"),
    ?assertEqual(66, length(ExpectedNames)),
    ?assertEqual(66, wg_biome_source:biome_count()),
    lists:foreach(
        fun({Idx, NameStr}) ->
            NameBin = list_to_binary(NameStr),
            ?assertEqual(Idx, wg_biome_source:biome_id(NameBin)),
            ?assertEqual(NameBin, wg_biome_source:biome_name(Idx))
        end,
        lists:zip(lists:seq(0, length(ExpectedNames) - 1), ExpectedNames)
    ),
    {ok, OverworldTagBin} = file:read_file("registry/tags/worldgen/biome/is_overworld.json"),
    #{<<"values">> := OverworldNames} = json:decode(OverworldTagBin),
    ?assertEqual(55, length(OverworldNames)),
    LeafBiomeIds = maps:from_list([
        {element(15, Leaf), true} || Leaf <- wg_biome_source:overworld_leaves()
    ]),
    lists:foreach(
        fun(BiomeName) ->
            Id = wg_biome_source:biome_id(BiomeName),
            ?assert(maps:is_key(Id, LeafBiomeIds))
        end,
        OverworldNames
    ),
    ?assertEqual(
        wg_biome_source:biome_id(<<"minecraft:deep_dark">>),
        wg_biome_source:sample_biome_id(0.0, 0.0, 0.0, -0.8, 1.1, 0.0, overworld)
    ),
    ?assertEqual(
        wg_biome_source:biome_id(<<"minecraft:lush_caves">>),
        wg_biome_source:sample_biome_id(0.0, 0.85, 0.0, 0.0, 0.5, 0.0, overworld)
    ).

test_rtree_exactness_and_cache() ->
    ok = wg_biome_source:init(),
    Rng0 = wg_random:from_seed(202604),
    {Points, _RngFinal} = lists:mapfoldl(
        fun(_I, R0) ->
            {T, R1} = rand_range(-1.2, 1.2, R0),
            {H, R2} = rand_range(-1.2, 1.2, R1),
            {C, R3} = rand_range(-1.3, 1.2, R2),
            {E, R4} = rand_range(-1.2, 1.2, R3),
            {D, R5} = rand_range(-0.1, 1.3, R4),
            {W, R6} = rand_range(-1.2, 1.2, R5),
            {{T, H, C, E, D, W}, R6}
        end,
        Rng0,
        lists:seq(1, 250)
    ),
    {_Leaf, _} = lists:foldl(
        fun({T, H, C, E, D, W}, {LastLeaf, _Count}) ->
            Expected = wg_biome_source:bruteforce_biome_id(T, H, C, E, D, W, overworld),
            Actual = wg_biome_source:sample_biome_id(T, H, C, E, D, W, overworld),
            {CachedId, NextLeaf} = wg_biome_source:sample_biome_id_cached(T, H, C, E, D, W, overworld, LastLeaf),
            ExpectedDist = wg_biome_source:min_distance_sq_for_biome(T, H, C, E, D, W, Expected),
            ActualDist = wg_biome_source:min_distance_sq_for_biome(T, H, C, E, D, W, Actual),
            CachedDist = wg_biome_source:min_distance_sq_for_biome(T, H, C, E, D, W, CachedId),
            ?assertEqual(ExpectedDist, ActualDist),
            ?assertEqual(ExpectedDist, CachedDist),
            {NextLeaf, 0}
        end,
        {undefined, 0},
        Points
    ).

test_overworld_biomes_and_quarts() ->
    ok = wg_config:init(#{seed => 424242}),
    SeedCfg = wg_config:seed_config(),
    Coords = [{0, 0}, {32, 0}, {0, 32}, {-40, 25}, {64, -64}, {-80, -80}, {120, 40}, {160, -120}],
    {SurfaceBiomes, CaveBiomes} = lists:foldl(
        fun({CX, CZ}, {SurfAcc, CaveAcc}) ->
            P0 = wg_pipeline:new_proto_chunk(SeedCfg, CX, CZ),
            P1 = wg_pipeline:run_biomes_stage(P0, SeedCfg),
            ?assertEqual(biomes, P1#worldgen_records:proto_chunk.status),
            ?assertEqual(24, map_size(P1#worldgen_records:proto_chunk.biomes)),
            Col = wg_pipeline:finalize_chunk(P1),
            %% Check surface quart at Y=64 (Sec 4, QY=0) and deep underground quart at Y=-48 (Sec -3, QY=0)
            SecSurf = chunk:get_chunk_from_chunk_column(Col, 64),
            SecCave = chunk:get_chunk_from_chunk_column(Col, -48),
            BSurf = chunk:get_biome_at_quart(SecSurf, 2, 0, 2),
            BCave = chunk:get_biome_at_quart(SecCave, 2, 0, 2),
            {[BSurf | SurfAcc], [BCave | CaveAcc]}
        end,
        {[], []},
        Coords
    ),
    ?assert(length(lists:usort(SurfaceBiomes)) > 1),
    ?assert(length(lists:usort(CaveBiomes)) >= 1),

    %% Verify ProtoChunk quart layout matches chunk:get_biome_at_quart/4
    P0 = wg_pipeline:new_proto_chunk(SeedCfg, 10, -10),
    P1 = wg_pipeline:run_biomes_stage(P0, SeedCfg),
    Col = wg_pipeline:finalize_chunk(P1),
    Lookup = wg_biome_source:build_section_biome_lookup(P1#worldgen_records:proto_chunk.biomes),
    Sec4 = chunk:get_chunk_from_chunk_column(Col, 64),
    lists:foreach(
        fun({QX, QY, QZ}) ->
            Expected = chunk:get_biome_at_quart(Sec4, QX, QY, QZ),
            Actual = wg_biome_source:get_biome_at_block(Lookup, QX * 4, 64 + QY * 4, QZ * 4),
            ?assertEqual(Expected, Actual)
        end,
        [{0, 0, 0}, {3, 1, 2}, {1, 3, 3}, {2, 2, 1}]
    ).

%%====================================================================
%% Aquifer Tests
%%====================================================================

test_aquifer_inputs_and_solver() ->
    ok = wg_config:init(#{seed => 777}),
    SeedCfg = wg_config:seed_config(),
    {Grid1, Aq1} = wg_noise_chunk:evaluate_chunk(SeedCfg, 2, -3),
    {_Grid2, Aq2} = wg_noise_chunk:evaluate_chunk(SeedCfg, 2, -3),
    ?assertEqual(Aq1, Aq2),
    ?assertEqual(ok, wg_noise_backend:validate_output(SeedCfg, 2, -3, {Grid1, Aq1})),
    ExpectedBytes = 5 * 5 * 49 * 8,
    ?assertEqual(ExpectedBytes, byte_size(Aq1#worldgen_records:wg_aquifer_inputs.barrier)),
    ?assertEqual(ExpectedBytes, byte_size(Aq1#worldgen_records:wg_aquifer_inputs.fluid_level_floodedness)),
    ?assertEqual(ExpectedBytes, byte_size(Aq1#worldgen_records:wg_aquifer_inputs.fluid_level_spread)),
    ?assertEqual(ExpectedBytes, byte_size(Aq1#worldgen_records:wg_aquifer_inputs.lava)),

    %% Respects aquifers_enabled = false
    NoAqCfg = SeedCfg#worldgen_records:wg_seed_config{aquifers_enabled = false},
    {_GridNoAq, AqDisabled} = wg_noise_chunk:evaluate_chunk(NoAqCfg, 2, -3),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.barrier),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.fluid_level_floodedness),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.fluid_level_spread),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.lava),

    %% Test aquifer solver directly on an empty underground grid:
    %%   - Open sky (Y=220) returns air
    %%   - Below sea level near surface (Y=58, prelim=55) returns water
    %%   - Deep cave cell below Y=-54 returns lava
    AqState = wg_aquifer:new(SeedCfg, Grid1, Aq1),
    Air = wg_blocks:air(),
    Water = wg_blocks:water(),
    Lava = wg_blocks:lava(),
    Stone = wg_blocks:stone(),
    ?assertEqual(Air, wg_aquifer:compute_fluid(AqState, 4, 220, 4, -1.0, Stone)),

    %% Synthetic uniform prelim = 55.0 grid with high floodedness below Y=63 and deep lava at Y=-58
    SynCfg = SeedCfg#worldgen_records:wg_seed_config{noise_router = undefined, sea_level = 63},
    SynGrid = Grid1#worldgen_records:wg_density_grid{
        preliminary_surface_level = binary:copy(<<55.0:64/big-float>>, 25)
    },
    SynAqInputs = #worldgen_records:wg_aquifer_inputs{
        chunk_x = 2,
        chunk_z = -3,
        barrier = binary:copy(<<(-1.0):64/big-float>>, 5 * 5 * 49),
        fluid_level_floodedness = binary:copy(<<1.0:64/big-float>>, 5 * 5 * 49),
        fluid_level_spread = binary:copy(<<0.0:64/big-float>>, 5 * 5 * 49),
        lava = binary:copy(<<1.0:64/big-float>>, 5 * 5 * 49)
    },
    SynAqState = wg_aquifer:new(SynCfg, SynGrid, SynAqInputs),
    ?assertEqual(Water, wg_aquifer:compute_fluid(SynAqState, 8, 58, 8, -0.5, Stone)),
    ?assertEqual(Air, wg_aquifer:compute_fluid(SynAqState, 8, 200, 8, -0.5, Stone)),

    %% Deep underground (prelim = 100.0, floodedness = 0.0, spread = 0.0, lava = 0.8) at Y = -58:
    %% With noise_router = undefined, eval_channel_or_default uses -1.0 for out-of-chunk;
    %% inside chunk (cell center in 32..47, -48..-33), it samples SynAqInputs.
    DeepGrid = Grid1#worldgen_records:wg_density_grid{
        preliminary_surface_level = binary:copy(<<120.0:64/big-float>>, 25)
    },
    DeepAqInputs = #worldgen_records:wg_aquifer_inputs{
        chunk_x = 2,
        chunk_z = -3,
        barrier = binary:copy(<<(-1.0):64/big-float>>, 5 * 5 * 49),
        fluid_level_floodedness = binary:copy(<<0.0:64/big-float>>, 5 * 5 * 49),
        fluid_level_spread = binary:copy(<<0.25:64/big-float>>, 5 * 5 * 49),
        lava = binary:copy(<<1.0:64/big-float>>, 5 * 5 * 49)
    },
    DeepAqState = wg_aquifer:new(SynCfg, DeepGrid, DeepAqInputs),
    ?assertEqual(Lava, wg_aquifer:compute_fluid(DeepAqState, 8, -60, 8, -0.5, Stone)).

test_aquifer_river_and_ocean_water_level() ->
    ok = wg_config:init(#{seed => 0}),
    SeedCfg = wg_config:seed_config(),
    {Grid1, _Aq1} = wg_noise_chunk:evaluate_chunk(SeedCfg, 0, 0),
    RiverGrid = Grid1#worldgen_records:wg_density_grid{
        preliminary_surface_level = binary:copy(<<40.0:64/big-float>>, 25)
    },
    SynCfg = SeedCfg#worldgen_records:wg_seed_config{noise_router = undefined, sea_level = 63},
    DryAqInputs = #worldgen_records:wg_aquifer_inputs{
        chunk_x = 0,
        chunk_z = 0,
        barrier = binary:copy(<<0.0:64/big-float>>, 5 * 5 * 49),
        fluid_level_floodedness = binary:copy(<<(-1.0):64/big-float>>, 5 * 5 * 49),
        fluid_level_spread = binary:copy(<<0.0:64/big-float>>, 5 * 5 * 49),
        lava = binary:copy(<<0.0:64/big-float>>, 5 * 5 * 49)
    },
    AqState = wg_aquifer:new(SynCfg, RiverGrid, DryAqInputs),
    Air = wg_blocks:air(),
    Water = wg_blocks:water(),
    Stone = wg_blocks:stone(),
    lists:foreach(
        fun(Y) ->
            ?assertEqual(Water, wg_aquifer:compute_fluid(AqState, 8, Y, 8, -0.5, Stone))
        end,
        [55, 59, 60, 61, 62]
    ),
    lists:foreach(
        fun(Y) ->
            ?assertEqual(Air, wg_aquifer:compute_fluid(AqState, 8, Y, 8, -0.5, Stone))
        end,
        [63, 64, 70]
    ).

%%====================================================================
%% Ore Vein Tests
%%====================================================================

test_ore_veins_synthetic_and_overworld() ->
    ok = wg_config:init(#{seed => 888}),
    SeedCfg = wg_config:seed_config(),
    {Grid, Aq} = wg_noise_chunk:evaluate_chunk(SeedCfg, 0, 0),
    ExpectedBytes = 5 * 5 * 49 * 8,
    ?assertEqual(ExpectedBytes, byte_size(Aq#worldgen_records:wg_aquifer_inputs.vein_toggle)),
    ?assertEqual(ExpectedBytes, byte_size(Aq#worldgen_records:wg_aquifer_inputs.vein_ridged)),
    ?assertEqual(ExpectedBytes, byte_size(Aq#worldgen_records:wg_aquifer_inputs.vein_gap)),

    %% Respects ore_veins_enabled = false
    NoVeinCfg = SeedCfg#worldgen_records:wg_seed_config{ore_veins_enabled = false},
    {_G2, AqDisabled} = wg_noise_chunk:evaluate_chunk(NoVeinCfg, 0, 0),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.vein_toggle),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.vein_ridged),
    ?assertEqual(<<>>, AqDisabled#worldgen_records:wg_aquifer_inputs.vein_gap),

    %% Synthetic copper & iron vein grid (noise_router = undefined so ridged/gap read directly from buffers)
    Stone = wg_blocks:stone(),
    CopperOre = wg_blocks:copper_ore(),
    RawCopper = wg_blocks:raw_copper_block(),
    Granite = wg_blocks:granite(),
    IronOre = wg_blocks:deepslate_iron_ore(),
    RawIron = wg_blocks:raw_iron_block(),
    Tuff = wg_blocks:tuff(),

    SynCfg = SeedCfg#worldgen_records:wg_seed_config{noise_router = undefined},
    %% Positive toggle (+0.8) => copper vein in Y 0..50
    CopperAq = #worldgen_records:wg_aquifer_inputs{
        chunk_x = 0, chunk_z = 0,
        vein_toggle = binary:copy(<<0.8:64/big-float>>, 5 * 5 * 49),
        vein_ridged = binary:copy(<<(-0.05):64/big-float>>, 5 * 5 * 49),
        vein_gap = binary:copy(<<0.5:64/big-float>>, 5 * 5 * 49)
    },
    CopperState = wg_ore_vein:new(SynCfg, Grid, CopperAq),
    ?assertNot(wg_ore_vein:section_has_veins(CopperState, 4)),  %% Y 64..79 out of range
    ?assertNot(wg_ore_vein:section_has_veins(CopperState, -5)), %% Y -80..-65 out of range
    ?assert(wg_ore_vein:section_has_veins(CopperState, 1)),     %% Y 16..31 in range
    CopperSamples = [
        wg_ore_vein:sample_block(CopperState, X, 25, Z, Stone)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    ?assert(lists:any(fun(B) -> B =:= Granite end, CopperSamples)),
    ?assert(lists:any(fun(B) -> B =:= CopperOre orelse B =:= RawCopper end, CopperSamples)),
    %% Outside Y 0..50 never places copper vein blocks
    ?assertEqual(Stone, wg_ore_vein:sample_block(CopperState, 5, 51, 5, Stone)),
    ?assertEqual(Stone, wg_ore_vein:sample_block(CopperState, 5, -1, 5, Stone)),

    %% Negative toggle (-0.8) => iron vein in Y -60..-8
    IronAq = CopperAq#worldgen_records:wg_aquifer_inputs{
        vein_toggle = binary:copy(<<(-0.8):64/big-float>>, 5 * 5 * 49)
    },
    IronState = wg_ore_vein:new(SynCfg, Grid, IronAq),
    IronSamples = [
        wg_ore_vein:sample_block(IronState, X, -30, Z, Stone)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    ?assert(lists:any(fun(B) -> B =:= Tuff end, IronSamples)),
    ?assert(lists:any(fun(B) -> B =:= IronOre orelse B =:= RawIron end, IronSamples)),
    ?assertEqual(Stone, wg_ore_vein:sample_block(IronState, 5, -7, 5, Stone)),
    ?assertEqual(Stone, wg_ore_vein:sample_block(IronState, 5, -61, 5, Stone)).

%%====================================================================
%% Heightmaps & Packet Encoding Tests
%%====================================================================

test_heightmaps_and_packet() ->
    ok = wg_blocks:init(),
    ?assertEqual(9, wg_heightmaps:bits_for_height(384)),

    %% Pack & unpack round-trip (256 entries, 9 bits -> 37 longs)
    Heights = [(I * 3) rem 385 || I <- lists:seq(0, 255)],
    Packed = wg_heightmaps:pack_heights(Heights, 384),
    ?assertEqual(37, length(Packed)),
    Unpacked = wg_heightmaps:unpack_heights(Packed, 384, 256),
    ?assertEqual(Heights, Unpacked),
    ?assertEqual(-64 + lists:nth(1 + 5 + (7 bsl 4), Heights), wg_heightmaps:get_height(Packed, 5, 7, -64, 384)),

    %% Build synthetic ProtoChunk to verify all 5 heightmap predicates:
    %%   Column (0, 0): stone at Y=10 -> all heightmaps = 11 - (-64) = 75
    %%   Column (1, 0): water at Y=20 over stone at Y=10 ->
    %%       world_surface / motion_blocking = 21 - (-64) = 85
    %%       ocean_floor_wg = 11 - (-64) = 75
    %%   Column (2, 0): oak_leaves at Y=30 over stone at Y=10 ->
    %%       world_surface / ocean_floor_wg / motion_blocking = 31 - (-64) = 95
    %%       motion_blocking_no_leaves = 11 - (-64) = 75
    %%   Column (3, 0): all air -> 0
    Air = wg_blocks:air(),
    Stone = wg_blocks:stone(),
    Water = wg_blocks:water(),
    OakLeaves = wg_blocks:state_id(<<"minecraft:oak_leaves">>, #{}),
    Sec0Base = chunk:build_section_from_blocks({uniform, Air}, 0),
    Sec0a = chunk:set_block_at_index(0, 10, 0, Stone, Sec0Base),
    Sec0b = chunk:set_block_at_index(1, 10, 0, Stone, Sec0a),
    Sec0c = chunk:set_block_at_index(2, 10, 0, Stone, Sec0b),
    Sec1Base = chunk:build_section_from_blocks({uniform, Air}, 0),
    Sec1a = chunk:set_block_at_index(1, 4, 0, Water, Sec1Base),       %% Y = 16 + 4 = 20
    Sec1b = chunk:set_block_at_index(2, 14, 0, OakLeaves, Sec1a),    %% Y = 16 + 14 = 30
    RawSec0 = section_to_block_list(Sec0c),
    RawSec1 = section_to_block_list(Sec1b),
    Proto = #worldgen_records:proto_chunk{
        x = 0,
        z = 0,
        min_y = -64,
        max_y = 320,
        sections = #{0 => RawSec0, 1 => RawSec1}
    },
    HM = wg_heightmaps:compute_all(Proto),
    ?assertEqual(5, map_size(HM)),
    WS = maps:get(world_surface, HM),
    OF = maps:get(ocean_floor_wg, HM),
    MB = maps:get(motion_blocking, HM),
    MBNL = maps:get(motion_blocking_no_leaves, HM),

    ?assertEqual(11, wg_heightmaps:get_height(WS, 0, 0, -64, 384)),
    ?assertEqual(21, wg_heightmaps:get_height(WS, 1, 0, -64, 384)),
    ?assertEqual(11, wg_heightmaps:get_height(OF, 1, 0, -64, 384)),
    ?assertEqual(21, wg_heightmaps:get_height(MB, 1, 0, -64, 384)),
    ?assertEqual(31, wg_heightmaps:get_height(MB, 2, 0, -64, 384)),
    ?assertEqual(11, wg_heightmaps:get_height(MBNL, 2, 0, -64, 384)),
    ?assertEqual(-64, wg_heightmaps:get_height(WS, 3, 0, -64, 384)),

    Col = wg_pipeline:finalize_chunk(Proto#worldgen_records:proto_chunk{heightmaps = HM}),
    Packet = chunk:chunk_column_to_level_chunk_record(Col),
    ?assertEqual(3, length(Packet#chunk_records:'minecraft:level_chunk_with_light'.heightmaps)),
    WireBin = encode:encode_message(
        chunk:chunk_column_to_level_chunk_tuple(Col),
        'minecraft:level_chunk_with_light',
        5
    ),
    ?assert(is_binary(WireBin) andalso byte_size(WireBin) > 0).

section_to_block_list(Section) ->
    [
        chunk:get_block_at_index(Section, X, Y, Z)
        || Y <- lists:seq(0, 15),
           Z <- lists:seq(0, 15),
           X <- lists:seq(0, 15)
    ].

rand_range(Min, Max, Rng0) ->
    {F, Rng1} = wg_random:next_double(Rng0),
    {Min + F * (Max - Min), Rng1}.
