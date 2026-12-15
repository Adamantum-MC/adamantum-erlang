-module(wg_boundary_tests).
-behaviour(wg_noise_backend).
-include_lib("eunit/include/eunit.hrl").

%% Custom backend callback used to test NIF-swappable backend boundary
-export([evaluate_chunk/3]).

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

%%====================================================================
%% Test suites
%%====================================================================

wg_boundary_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
      {"wg_config loads noise params, wg_blocks, and seed_config", fun test_wg_config_seed_and_noise/0},
      {"wg_noise_chunk grid layout and trilinear interpolation", fun test_noise_chunk_grid_and_interpolation/0},
      {"wg_noise_chunk real Overworld router evaluation", fun test_noise_chunk_real_overworld/0},
      {"wg_noise_backend swap and malformed output rejection", fun test_noise_backend_swap_and_validation/0},
      {"chunk:build_section_from_blocks handles single_valued, indirect, and direct", fun test_bulk_section_builder/0},
      {"wg_pipeline end-to-end proto_chunk to chunk_column and packet encoding", fun test_pipeline_end_to_end/0},
      {"wg_pipeline end-to-end real Overworld chunk generation and packet encoding", fun test_pipeline_real_overworld_end_to_end/0}
     ]}.

wg_pipeline_integration_test_() ->
    {foreach,
     fun integ_setup/0,
     fun integ_cleanup/1,
     [
      {"wg_pipeline:generate_chunk/2 integrates with chunk_manager and wg_scheduler (baseline)", fun test_chunk_manager_pipeline_integration/0},
      {"wg_pipeline:generate_chunk/2 integrates with chunk_manager and wg_scheduler (real Overworld)", fun test_chunk_manager_real_overworld_integration/0}
     ]}.

%%====================================================================
%% Custom test noise backend (simulates flat stone at Y < 80)
%%====================================================================

evaluate_chunk(
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH
    } = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    {CellXZ, CellY, CornerXZ, CornerY} = wg_noise_backend:grid_dimensions(SeedConfig),
    SurfaceFloat = 80.0,
    ColBytes = list_to_binary([
        <<(SurfaceFloat - float(MinY + CY * CellH)):64/big-float>>
        || CY <- lists:seq(0, CornerY - 1)
    ]),
    Grid = #worldgen_records:wg_density_grid{
        chunk_x = ChunkX,
        chunk_z = ChunkZ,
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        cell_count_xz = CellXZ,
        cell_count_y = CellY,
        corner_count_xz = CornerXZ,
        corner_count_y = CornerY,
        final_density = binary:copy(ColBytes, CornerXZ * CornerXZ),
        preliminary_surface_level = binary:copy(<<SurfaceFloat:64/big-float>>, CornerXZ * CornerXZ)
    },
    {Grid, #worldgen_records:wg_aquifer_inputs{chunk_x = ChunkX, chunk_z = ChunkZ}}.

%%====================================================================
%% Setup & Cleanup
%%====================================================================

setup() ->
    clear_state(),
    ok.

cleanup(_State) ->
    clear_state(),
    ok.

integ_setup() ->
    clear_state(),
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    ok.

integ_cleanup(_State) ->
    try world_manager:stop() catch _:_ -> ok end,
    try gen_server:stop(chunk_sup) catch _:_ -> ok end,
    try wg_scheduler:stop() catch _:_ -> ok end,
    application:stop(mnesia),
    clear_state(),
    ok.

clear_state() ->
    try persistent_term:erase({wg_config, settings}) catch _:_ -> ok end,
    try persistent_term:erase({wg_blocks, table}) catch _:_ -> ok end,
    application:unset_env(adamantum, world_seed),
    application:unset_env(adamantum, wg_max_workers),
    application:unset_env(adamantum, wg_overworld_settings_path),
    application:unset_env(adamantum, wg_noise_dir),
    application:unset_env(adamantum, wg_density_function_dir),
    application:unset_env(adamantum, wg_noise_backend),
    application:unset_env(adamantum, chunk_generator).

%%====================================================================
%% Tests
%%====================================================================

test_wg_config_seed_and_noise() ->
    ok = wg_config:init(#{seed => 4242}),
    ?assert(wg_blocks:is_initialized()),
    ?assertEqual(wg_noise_chunk, wg_config:noise_backend()),

    %% All 63 noise parameter files loaded (including nested nether/)
    NoiseParams = wg_config:noise_params(),
    ?assertEqual(63, map_size(NoiseParams)),
    TempParams = wg_config:noise_params(<<"minecraft:temperature">>),
    ?assertEqual(-10, TempParams#worldgen_records:wg_noise_params.first_octave),
    ?assertEqual([1.5, 0.0, 1.0, 0.0, 0.0, 0.0], TempParams#worldgen_records:wg_noise_params.amplitudes),
    NetherTemp = wg_config:noise_params(<<"minecraft:nether/temperature">>),
    ?assertEqual(<<"minecraft:nether/temperature">>, NetherTemp#worldgen_records:wg_noise_params.name),
    ?assertError({unknown_noise_params, <<"minecraft:nonexistent">>},
                 wg_config:noise_params(<<"minecraft:nonexistent">>)),

    SeedCfg = wg_config:seed_config(),
    ?assertEqual(overworld, SeedCfg#worldgen_records:wg_seed_config.dimension),
    ?assertEqual(4242, SeedCfg#worldgen_records:wg_seed_config.seed),
    ?assertEqual(-64, SeedCfg#worldgen_records:wg_seed_config.min_y),
    ?assertEqual(384, SeedCfg#worldgen_records:wg_seed_config.height),
    ?assertEqual(4, SeedCfg#worldgen_records:wg_seed_config.cell_width),
    ?assertEqual(8, SeedCfg#worldgen_records:wg_seed_config.cell_height),
    ?assertEqual(63, SeedCfg#worldgen_records:wg_seed_config.sea_level),
    ?assertEqual(wg_blocks:stone(), SeedCfg#worldgen_records:wg_seed_config.default_block),
    ?assertEqual(wg_blocks:water(), SeedCfg#worldgen_records:wg_seed_config.default_fluid),
    ?assertEqual(63, map_size(SeedCfg#worldgen_records:wg_seed_config.noise_params)),
    ?assertMatch(#worldgen_records:wg_noise_router{seed = 4242}, SeedCfg#worldgen_records:wg_seed_config.noise_router),
    ?assertError({unknown_dimension, mars}, wg_config:seed_config(mars)),

    %% Invalid noise_backend, noise_dir, or density_function_dir rejected cleanly
    ?assertMatch({error, {invalid_noise_backend, lists}},
                 wg_config:init(#{noise_backend => lists})),
    ?assertMatch({error, {read_noise_dir_failed, "missing_noise_dir", enoent}},
                 wg_config:init(#{noise_dir => "missing_noise_dir"})),
    ?assertMatch({error, {read_density_dir_failed, "missing_density_dir", enoent}},
                 wg_config:init(#{density_function_dir => "missing_density_dir"})).

test_noise_chunk_grid_and_interpolation() ->
    ok = wg_config:init(#{seed => 77}),
    SeedCfg = (wg_config:seed_config())#worldgen_records:wg_seed_config{noise_router = undefined},
    {Grid1, Aq1} = wg_noise_chunk:evaluate_chunk(SeedCfg, 3, -5),
    {Grid2, Aq2} = wg_noise_chunk:evaluate_chunk(SeedCfg, 3, -5),
    ?assertEqual(Grid1, Grid2),
    ?assertEqual(Aq1, Aq2),

    ?assertEqual(4, Grid1#worldgen_records:wg_density_grid.cell_count_xz),
    ?assertEqual(48, Grid1#worldgen_records:wg_density_grid.cell_count_y),
    ?assertEqual(5, Grid1#worldgen_records:wg_density_grid.corner_count_xz),
    ?assertEqual(49, Grid1#worldgen_records:wg_density_grid.corner_count_y),
    ?assertEqual(5 * 5 * 49 * 8, byte_size(Grid1#worldgen_records:wg_density_grid.final_density)),
    ?assertEqual(5 * 5 * 8, byte_size(Grid1#worldgen_records:wg_density_grid.preliminary_surface_level)),

    %% Corner lookups & baseline sampling
    ?assertEqual(63.0, wg_noise_chunk:get_preliminary_surface(Grid1, 2, 3)),
    ?assertEqual(127.0, wg_noise_chunk:get_corner_density(Grid1, 0, 0, 0)),
    ?assertEqual(63.0 - 62.0, wg_noise_chunk:sample_block_density(Grid1, 2, 62, 3)),
    ?assertEqual(63.0 - 63.0, wg_noise_chunk:sample_block_density(Grid1, 2, 63, 3)),
    ?assertEqual(63.0 - 64.0, wg_noise_chunk:sample_block_density(Grid1, 2, 64, 3)),

    %% Exact trilinear interpolation on a synthetic non-linear 2x2x2 cell
    %% Cell 0 covers X in 0..3, Y in 0..7, Z in 0..3.
    %% Put distinct values at the 8 corners of cell (0,0,0) in a 2x2x2 corner grid.
    %% Order: ((CX * 2 + CZ) * 2 + CY)
    Corners = [
        1.0,  %% (0,0,0)
        2.0,  %% (0,1,0)
        3.0,  %% (0,0,1)
        5.0,  %% (0,1,1)
        7.0,  %% (1,0,0)
        11.0, %% (1,1,0)
        13.0, %% (1,0,1)
        17.0  %% (1,1,1)
    ],
    SynBin = list_to_binary([<<F:64/big-float>> || F <- Corners]),
    SynGrid = #worldgen_records:wg_density_grid{
        chunk_x = 0,
        chunk_z = 0,
        min_y = 0,
        height = 8,
        cell_width = 4,
        cell_height = 8,
        cell_count_xz = 1,
        cell_count_y = 1,
        corner_count_xz = 2,
        corner_count_y = 2,
        final_density = SynBin,
        preliminary_surface_level = binary:copy(<<0.0:64/big-float>>, 4)
    },
    %% At LocalX=0, WorldY=0, LocalZ=0 -> exact D000 = 1.0
    ?assertEqual(1.0, wg_noise_chunk:sample_block_density(SynGrid, 0, 0, 0)),
    %% At LocalX=2 (fx=0.5), WorldY=4 (fy=0.5), LocalZ=2 (fz=0.5) -> mean of 8 corners = 59/8 = 7.375
    ?assertEqual(7.375, wg_noise_chunk:sample_block_density(SynGrid, 2, 4, 2)),
    %% At LocalX=1 (fx=0.25), WorldY=2 (fy=0.25), LocalZ=3 (fz=0.75):
    %% X00 = 1 + 0.25*6 = 2.5, X10 = 2 + 0.25*9 = 4.25
    %% X01 = 3 + 0.25*10 = 5.5, X11 = 5 + 0.25*12 = 8.0
    %% Y0 = 2.5 + 0.25*1.75 = 2.9375, Y1 = 5.5 + 0.25*2.5 = 6.125
    %% Out = 2.9375 + 0.75*(6.125 - 2.9375) = 5.328125
    ?assertEqual(5.328125, wg_noise_chunk:sample_block_density(SynGrid, 1, 2, 3)).

test_noise_chunk_real_overworld() ->
    ok = wg_config:init(#{seed => 77}),
    SeedCfg = wg_config:seed_config(),
    {Grid1, Aq1} = wg_noise_chunk:evaluate_chunk(SeedCfg, 3, -5),
    {Grid2, Aq2} = wg_noise_chunk:evaluate_chunk(SeedCfg, 3, -5),
    ?assertEqual(Grid1, Grid2),
    ?assertEqual(Aq1, Aq2),
    ?assertEqual(ok, wg_noise_backend:validate_output(SeedCfg, 3, -5, {Grid1, Aq1})),
    %% Bottom corner (Y = -64) is solid (> 0.0), top corner (Y = 320) is air (< 0.0)
    ?assert(wg_noise_chunk:get_corner_density(Grid1, 0, 0, 0) > 0.0),
    ?assert(wg_noise_chunk:get_corner_density(Grid1, 0, 48, 0) < 0.0),
    Prelim = wg_noise_chunk:get_preliminary_surface(Grid1, 2, 3),
    ?assert(Prelim >= -64.0 andalso Prelim =< 320.0).

test_noise_backend_swap_and_validation() ->
    ok = wg_config:init(#{seed => 10, noise_backend => ?MODULE}),
    ?assertEqual(?MODULE, wg_config:noise_backend()),
    SeedCfg = wg_config:seed_config(),
    BaselineCfg = SeedCfg#worldgen_records:wg_seed_config{
        noise_router = undefined,
        surface_rule = undefined
    },
    Col = wg_pipeline:generate_chunk(BaselineCfg, 0, 0),
    %% With custom backend surface at Y = 80, Y = 79 is stone (Sec 4, local Y=15)
    %% and Y = 80 is air (Sec 5, local Y=0).
    Sec4 = chunk:get_chunk_from_chunk_column(Col, 64),
    Sec5 = chunk:get_chunk_from_chunk_column(Col, 80),
    ?assertEqual(wg_blocks:stone(), chunk:get_block_at_index(Sec4, 0, 15, 0)),
    ?assertEqual(wg_blocks:air(), chunk:get_block_at_index(Sec5, 0, 0, 0)),

    %% Validate output rejects wrong binary sizes and mismatched coords
    {ValidGrid, ValidAq} = wg_noise_chunk:evaluate_chunk(SeedCfg, 0, 0),
    ?assertEqual(ok, wg_noise_backend:validate_output(SeedCfg, 0, 0, {ValidGrid, ValidAq})),
    ?assertMatch(
        {error, {contract_mismatch, [grid_coords, aquifer_coords]}},
        wg_noise_backend:validate_output(SeedCfg, 1, 0, {ValidGrid, ValidAq})
    ),
    BadGrid = ValidGrid#worldgen_records:wg_density_grid{final_density = <<0:64>>},
    ?assertMatch(
        {error, {contract_mismatch, [final_density_size]}},
        wg_noise_backend:validate_output(SeedCfg, 0, 0, {BadGrid, ValidAq})
    ),
    ?assertMatch(
        {error, {invalid_return_shape, bad}},
        wg_noise_backend:validate_output(SeedCfg, 0, 0, bad)
    ).

test_bulk_section_builder() ->
    ok = wg_blocks:init(),
    Stone = wg_blocks:stone(),
    Air = wg_blocks:air(),
    Water = wg_blocks:water(),

    %% 1. Single-valued uniform blocks + single biome
    SecUniform = chunk:build_section_from_blocks({uniform, Water}, 3),
    ?assertEqual(4096, SecUniform#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(4096, SecUniform#chunk_records:chunk_section.fluid_count),
    ?assertEqual(single_valued, (SecUniform#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(single_valued, (SecUniform#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(Water, chunk:get_block_at_index(SecUniform, 7, 8, 9)),
    ?assertEqual(3, chunk:get_biome_at_quart(SecUniform, 1, 2, 3)),
    ?assert(is_binary(chunk:chunk_section_to_binary(SecUniform))),

    %% 2. Indirect blocks (BPE 4..8) and indirect biomes (BPE 1..3)
    %% Use 20 distinct block states -> indirect BPE 5, plus water & air for counts
    BlocksIndirect = [
        case I of
            0 -> Air;
            1 -> Water;
            N when N < 20 -> N;
            _ -> Stone
        end
        || I <- lists:seq(0, 4095)
    ],
    BiomesIndirect = [I rem 6 || I <- lists:seq(0, 63)], %% 6 biomes -> BPE 3
    SecIndirect = chunk:build_section_from_blocks(BlocksIndirect, BiomesIndirect),
    ?assertEqual(4095, SecIndirect#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(1, SecIndirect#chunk_records:chunk_section.fluid_count),
    ?assertEqual(indirect, (SecIndirect#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(5, (SecIndirect#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(indirect, (SecIndirect#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(3, (SecIndirect#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(Air, chunk:get_block_at_index(SecIndirect, 0, 0, 0)),
    ?assertEqual(Water, chunk:get_block_at_index(SecIndirect, 1, 0, 0)),
    ?assertEqual(Stone, chunk:get_block_at_index(SecIndirect, 15, 15, 15)),
    ?assertEqual(5, chunk:get_biome_at_quart(SecIndirect, 1, 0, 1)), %% index 1 + 4 = 5
    ?assert(is_binary(chunk:chunk_section_to_binary(SecIndirect))),

    %% 3. Direct blocks (>256 unique -> BPE 15) and direct biomes (>8 unique -> BPE 7)
    BlocksDirect = [(I rem 300) || I <- lists:seq(0, 4095)],
    BiomesDirect = [(I rem 12) || I <- lists:seq(0, 63)],
    SecDirect = chunk:build_section_from_blocks(BlocksDirect, BiomesDirect),
    ?assertEqual(direct, (SecDirect#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.type),
    ?assertEqual(15, (SecDirect#chunk_records:chunk_section.block_states)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(direct, (SecDirect#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.type),
    ?assertEqual(7, (SecDirect#chunk_records:chunk_section.biomes)#chunk_records:paletted_container.bits_per_entry),
    ?assertEqual(257 band 255, 1),
    ?assertEqual(0, chunk:get_block_at_index(SecDirect, 0, 0, 0)),
    ?assertEqual(17, chunk:get_block_at_index(SecDirect, 1, 0, 1)), %% index 1 + 16 = 17
    ?assertEqual(11, chunk:get_biome_at_quart(SecDirect, 3, 0, 2)), %% index 3 + 8 = 11
    ?assert(is_binary(chunk:chunk_section_to_binary(SecDirect))).

test_pipeline_end_to_end() ->
    ok = wg_config:init(#{seed => 99}),
    ?assertEqual(12, length(wg_pipeline:stages())),
    ?assertEqual(0, wg_pipeline:stage_index(empty)),
    ?assertEqual(11, wg_pipeline:stage_index(full)),
    ?assertEqual(8, wg_pipeline:stage_neighbor_radius(structure_references)),
    ?assertEqual(1, wg_pipeline:stage_neighbor_radius(features)),
    ?assertEqual(1, wg_pipeline:stage_neighbor_radius(light)),
    ?assertEqual(0, wg_pipeline:stage_neighbor_radius(noise)),

    Col = wg_pipeline:generate_chunk(
        (wg_config:seed_config())#worldgen_records:wg_seed_config{noise_router = undefined},
        -2,
        5
    ),
    ?assertMatch(#chunk_records:chunk_column{x = -2, z = 5, min_y = -64, max_y = 320}, Col),
    ?assertEqual(24, map_size(Col#chunk_records:chunk_column.chunk_sections)),

    %% Baseline sea level = 63:
    %% Section 3 covers Y = 48..63 -> Y=62 is stone (local Y=14), Y=63 is air (local Y=15).
    Sec3 = chunk:get_chunk_from_chunk_column(Col, 48),
    ?assertEqual(wg_blocks:stone(), chunk:get_block_at_index(Sec3, 0, 14, 0)),
    ?assertEqual(wg_blocks:air(), chunk:get_block_at_index(Sec3, 0, 15, 0)),
    %% Section 0 (Y = 0..15) is all stone, Section 10 (Y = 160..175) is all air.
    Sec0 = chunk:get_chunk_from_chunk_column(Col, 0),
    Sec10 = chunk:get_chunk_from_chunk_column(Col, 160),
    ?assertEqual(4096, Sec0#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(0, Sec10#chunk_records:chunk_section.non_air_blocks),

    %% Serializes cleanly to Protocol 776 level_chunk_with_light
    Packet = chunk:chunk_column_to_level_chunk_record(Col),
    ?assertMatch(#chunk_records:'minecraft:level_chunk_with_light'{chunk_x = -2, chunk_z = 5}, Packet),
    ?assert(is_binary(Packet#chunk_records:'minecraft:level_chunk_with_light'.data)).

test_pipeline_real_overworld_end_to_end() ->
    ok = wg_config:init(#{seed => 99}),
    Col = wg_pipeline:generate_chunk(-2, 5),
    ?assertMatch(#chunk_records:chunk_column{x = -2, z = 5, min_y = -64, max_y = 320}, Col),
    ?assertEqual(24, map_size(Col#chunk_records:chunk_column.chunk_sections)),
    %% Bottom section (-64..-49) has bedrock at Y=-64 and deepslate below Y=-49;
    %% top section (304..319) is all air.
    SecBottom = chunk:get_chunk_from_chunk_column(Col, -64),
    SecTop = chunk:get_chunk_from_chunk_column(Col, 304),
    ?assert(SecBottom#chunk_records:chunk_section.non_air_blocks > 0),
    ?assertEqual(wg_blocks:bedrock(), chunk:get_block_at_index(SecBottom, 0, 0, 0)),
    ?assertEqual(0, SecTop#chunk_records:chunk_section.non_air_blocks),
    ?assertEqual(5, map_size(Col#chunk_records:chunk_column.heightmaps)),
    Packet = chunk:chunk_column_to_level_chunk_record(Col),
    ?assertMatch(#chunk_records:'minecraft:level_chunk_with_light'{chunk_x = -2, chunk_z = 5}, Packet),
    ?assertEqual(3, length(Packet#chunk_records:'minecraft:level_chunk_with_light'.heightmaps)),
    ?assert(is_binary(Packet#chunk_records:'minecraft:level_chunk_with_light'.data)),
    PacketTuple = chunk:chunk_column_to_level_chunk_tuple(Col),
    WireBin = encode:encode_message(PacketTuple, 'minecraft:level_chunk_with_light', 5),
    ?assert(is_binary(WireBin) andalso byte_size(WireBin) > 0).

test_chunk_manager_pipeline_integration() ->
    ok = wg_config:init(#{seed => 123, max_workers => 2}),
    BaselineCfg = (wg_config:seed_config())#worldgen_records:wg_seed_config{noise_router = undefined},
    {ok, _} = wg_scheduler:start_link(),
    {ok, _} = chunk_sup:start_link(),
    {ok, _} = world_manager:start_link(#{
        chunk_opts => #{generator => fun(X, Z) -> wg_pipeline:generate_chunk(BaselineCfg, X, Z) end}
    }),

    world_manager:request_chunk(1, -1, self()),
    ChunkCol = receive
        {chunk_ready, {1, -1}, Col} -> Col
    after 5000 ->
        error(chunk_timeout)
    end,
    ?assertMatch(#chunk_records:chunk_column{x = 1, z = -1, min_y = -64, max_y = 320}, ChunkCol),
    Sec3 = chunk:get_chunk_from_chunk_column(ChunkCol, 48),
    ?assertEqual(wg_blocks:stone(), chunk:get_block_at_index(Sec3, 8, 14, 8)),
    ?assertEqual(wg_blocks:air(), chunk:get_block_at_index(Sec3, 8, 15, 8)).

test_chunk_manager_real_overworld_integration() ->
    ok = wg_config:init(#{seed => 123, max_workers => 2}),
    {ok, _} = wg_scheduler:start_link(),
    {ok, _} = chunk_sup:start_link(),
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => fun wg_pipeline:generate_chunk/2}}),

    world_manager:request_chunk(1, -1, self()),
    ChunkCol = receive
        {chunk_ready, {1, -1}, Col} -> Col
    after 5000 ->
        error(chunk_timeout)
    end,
    ?assertMatch(#chunk_records:chunk_column{x = 1, z = -1, min_y = -64, max_y = 320}, ChunkCol),
    ?assertEqual(24, map_size(ChunkCol#chunk_records:chunk_column.chunk_sections)),
    SecBottom = chunk:get_chunk_from_chunk_column(ChunkCol, -64),
    SecTop = chunk:get_chunk_from_chunk_column(ChunkCol, 304),
    ?assert(SecBottom#chunk_records:chunk_section.non_air_blocks > 0),
    ?assertEqual(0, SecTop#chunk_records:chunk_section.non_air_blocks).
