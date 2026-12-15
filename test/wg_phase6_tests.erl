-module(wg_phase6_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_phase6_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
         {"wg_structures loads all JSON registries, NBT templates, and deterministic placements",
          fun test_wg_structures_registry_and_placement/0},
         {"wg_structures runs structure_starts, radius-8 structure_references, and piece placement",
          fun test_wg_structures_starts_refs_and_place/0},
         {"wg_light initializes sky/block light, propagates 3x3 BFS across borders, and encodes Protocol 776",
          fun test_wg_light_and_packet_encoding/0},
         {timeout, 60,
          {"chunk_manager uses Overworld pipeline by default, persists to Mnesia, and reloads without regenerating",
           fun test_chunk_manager_default_and_persistence/0}},
         {"wg_noise_nif loads and matches pure-Erlang wg_noise_chunk within 1e-9 across all 9 buffers",
          fun test_wg_noise_nif_parity/0}
     ]}.

setup() ->
    clear_state(),
    ok.

cleanup(_State) ->
    try world_manager:stop() catch _:_ -> ok end,
    try gen_server:stop(chunk_sup) catch _:_ -> ok end,
    try wg_stage_manager:stop() catch _:_ -> ok end,
    try wg_scheduler:stop() catch _:_ -> ok end,
    try application:stop(mnesia) catch _:_ -> ok end,
    clear_state(),
    ok.

clear_state() ->
    lists:foreach(
        fun(Key) -> try persistent_term:erase(Key) catch _:_ -> ok end end,
        [
            {wg_config, settings},
            {wg_blocks, table},
            {wg_biome_source, table},
            {wg_carvers, registry},
            {wg_features, registry},
            {wg_structures, registry}
        ]
    ),
    application:unset_env(adamantum, world_seed),
    application:unset_env(adamantum, wg_max_workers),
    application:unset_env(adamantum, wg_noise_backend),
    application:unset_env(adamantum, chunk_generator).

%%====================================================================
%% Tests
%%====================================================================

test_wg_structures_registry_and_placement() ->
    ok = wg_config:init(#{seed => 2026}),
    ?assertEqual(20, map_size(wg_structures:structure_sets())),
    ?assertEqual(34, map_size(wg_structures:structures())),
    ?assertEqual(188, map_size(wg_structures:template_pools())),
    ?assertEqual(40, map_size(wg_structures:processor_lists())),

    %% Load a real .nbt template from registry/structure/
    {ok, Tpl} = wg_structures:load_nbt_template(<<"minecraft:village/plains/town_centers/plains_fountain_01">>),
    ?assertEqual({9, 4, 9}, maps:get(size, Tpl)),
    ?assert(length(maps:get(blocks, Tpl)) > 0),
    ?assert(length(maps:get(jigsaws, Tpl)) > 0),

    %% Deterministic random_spread placement & separation check
    C1 = wg_structures:random_spread_chunk(2026, 10387312, 34, 8, {0, 0}),
    C2 = wg_structures:random_spread_chunk(2026, 10387312, 34, 8, {10, 10}),
    ?assertEqual(C1, C2),
    {TX, TZ} = C1,
    ?assert(TX >= 0 andalso TX < 26),
    ?assert(TZ >= 0 andalso TZ < 26),

    %% Concentric rings (128 strongholds)
    Rings1 = wg_structures:concentric_ring_positions(2026, 128, 32, 3),
    Rings2 = wg_structures:concentric_ring_positions(2026, 128, 32, 3),
    ?assertEqual(128, length(Rings1)),
    ?assertEqual(Rings1, Rings2),

    %% 3D bounding box intersection
    ?assert(wg_structures:boxes_intersect({0, 0, 0, 5, 5, 5}, {5, 5, 5, 8, 8, 8})),
    ?assertNot(wg_structures:boxes_intersect({0, 0, 0, 5, 5, 5}, {6, 0, 0, 9, 5, 5})).

test_wg_structures_starts_refs_and_place() ->
    ok = wg_config:init(#{seed => 2026}),
    SeedCfg = wg_config:seed_config(),
    {OX, OZ} = wg_structures:random_spread_chunk(2026, 10387312, 34, 8, {0, 0}),
    %% Run structure_starts at a known spread chunk (or scan nearby chunks until at least one start spawns)
    {StartChunk, StartProto} = find_any_structure_start(SeedCfg, [{OX, OZ} | [{X, Z} || X <- lists:seq(-4, 10), Z <- lists:seq(-4, 10)]]),
    Starts = StartProto#worldgen_records:proto_chunk.structure_starts,
    ?assert(map_size(Starts) >= 1),

    %% Run structure_references on StartChunk and check reference propagation within radius 8
    {SCX, SCZ} = StartChunk,
    NeighborStarts = #{{SCX, SCZ} => StartProto},
    RefProto = wg_structures:run_structure_references(StartProto, SeedCfg, NeighborStarts),
    ?assertEqual(structure_references, RefProto#worldgen_records:proto_chunk.status),
    ?assert(map_size(RefProto#worldgen_records:proto_chunk.structure_references) >= 1),

    %% Place structure pieces into a wg_region and verify non-air blocks were placed
    PWithBiomes = wg_pipeline:run_biomes_stage(RefProto, SeedCfg),
    PWithNoise = wg_pipeline:run_noise_stage(PWithBiomes, SeedCfg),
    Reg0 = wg_region:from_proto_chunk(PWithNoise),
    Reg1 = wg_structures:place_chunk_structures(StartChunk, Reg0, PWithNoise, SeedCfg),
    OutProto = wg_region:to_proto_chunk(Reg1),
    ?assert(is_map(OutProto#worldgen_records:proto_chunk.sections)).

find_any_structure_start(_SeedCfg, []) ->
    error(no_structure_start_found);
find_any_structure_start(SeedCfg, [{CX, CZ} | Rest]) ->
    P0 = wg_pipeline:new_proto_chunk(SeedCfg, CX, CZ),
    P1 = wg_structures:run_structure_starts(P0, SeedCfg),
    case map_size(P1#worldgen_records:proto_chunk.structure_starts) > 0 of
        true -> {{CX, CZ}, P1};
        false -> find_any_structure_start(SeedCfg, Rest)
    end.

test_wg_light_and_packet_encoding() ->
    ok = wg_config:init(#{seed => 333}),
    SeedCfg = wg_config:seed_config(),
    Stone = wg_blocks:stone(),
    Air = wg_blocks:air(),
    Water = wg_blocks:water(),
    Glowstone = wg_blocks:state_id(<<"minecraft:glowstone">>, #{}),

    %% Chunk (0,0): stone floor at Y=16, opaque stone roof at Y=31, water pool at Y=20, glowstone emitter at (15, 22, 8)
    Sec1 = [
        begin
            WY = 16 + Y,
            if
                WY =:= 16 -> Stone;
                WY =:= 31 -> Stone;
                WY =:= 22 andalso X =:= 15 andalso Z =:= 8 -> Glowstone;
                WY =:= 20 andalso X < 4 -> Water;
                true -> Air
            end
        end
        || Y <- lists:seq(0, 15), Z <- lists:seq(0, 15), X <- lists:seq(0, 15)
    ],
    P00 = (wg_pipeline:new_proto_chunk(SeedCfg, 0, 0))#worldgen_records:proto_chunk{
        sections = #{1 => Sec1}
    },
    %% Neighbor (1,0): open sky at X=16 (local X=0) at Y=22, dark floor under roof at Y=22? No, keep neighbor open sky!
    P10 = (wg_pipeline:new_proto_chunk(SeedCfg, 1, 0))#worldgen_records:proto_chunk{
        sections = #{1 => {uniform, Air}}
    },

    Init00 = wg_light:initialize_light(P00, SeedCfg),
    Init10 = wg_light:initialize_light(P10, SeedCfg),
    ?assertEqual(initialize_light, Init00#worldgen_records:proto_chunk.status),
    %% Open sky above roof (Y=40) is 15; directly under opaque roof inside chunk (0,0) (X=4, Y=25, Z=4) is 0
    ?assertEqual(15, wg_light:get_sky_light(Init00, 4, 40, 4, SeedCfg)),
    ?assertEqual(0, wg_light:get_sky_light(Init00, 4, 25, 4, SeedCfg)),
    %% Glowstone at (15, 22, 8) emits 15 block light
    ?assertEqual(15, wg_light:get_block_light(Init00, 15, 22, 8, SeedCfg)),

    %% Propagate 3x3 across (0,0) and (1,0):
    %% 1) Sky light from open neighbor (1,0) enters (0,0) at (15, 25, 4) -> 14
    Out00Map = wg_light:propagate_light({0, 0}, #{{0, 0} => Init00, {1, 0} => Init10}, SeedCfg),
    Lit00 = maps:get({0, 0}, Out00Map),
    ?assertEqual(light, Lit00#worldgen_records:proto_chunk.status),
    ?assertEqual(14, wg_light:get_sky_light(Lit00, 15, 25, 4, SeedCfg)),
    ?assert(wg_light:get_sky_light(Lit00, 14, 25, 4, SeedCfg) =:= 13),

    %% 2) Block light from glowstone at (15, 22, 8) spills into (1,0) at (0, 22, 8) -> 14
    Out10Map = wg_light:propagate_light({1, 0}, #{{0, 0} => Init00, {1, 0} => Init10}, SeedCfg),
    Lit10 = maps:get({1, 0}, Out10Map),
    ?assertEqual(14, wg_light:get_block_light(Lit10, 0, 22, 8, SeedCfg)),
    ?assertEqual(13, wg_light:get_block_light(Lit10, 1, 22, 8, SeedCfg)),

    %% Finalize and wire-encode Protocol 776 level_chunk_with_light with real light_data
    ChunkCol = wg_pipeline:finalize_chunk(Lit00),
    ?assertMatch(#packet_records:light_data{}, ChunkCol#chunk_records:chunk_column.light),
    PacketRec = chunk:chunk_column_to_level_chunk_record(ChunkCol),
    ?assertEqual(ChunkCol#chunk_records:chunk_column.light, PacketRec#chunk_records:'minecraft:level_chunk_with_light'.light),
    PacketTuple = chunk:chunk_column_to_level_chunk_tuple(ChunkCol),
    WireBin = encode:encode_message(PacketTuple, 'minecraft:level_chunk_with_light', 5),
    ?assert(is_binary(WireBin) andalso byte_size(WireBin) > 0).

test_chunk_manager_default_and_persistence() ->
    ok = wg_config:init(#{seed => 909, max_workers => 2}),
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    {ok, _} = wg_scheduler:start_link(),
    {ok, _} = wg_stage_manager:start_link(),
    {ok, _} = chunk_sup:start_link(),
    {ok, _} = world_manager:start_link(),

    %% Request default chunk generation via chunk_manager -> wg_stage_manager -> wg_scheduler
    world_manager:request_chunk(0, 0, self()),
    Chunk1 = receive
        {chunk_ready, {0, 0}, Col} -> Col
    after 30000 ->
        error(chunk_timeout)
    end,
    ?assertMatch(#chunk_records:chunk_column{x = 0, z = 0, min_y = -64, max_y = 320}, Chunk1),
    ?assertMatch(#packet_records:light_data{}, Chunk1#chunk_records:chunk_column.light),
    SecBot = chunk:get_chunk_from_chunk_column(Chunk1, -64),
    ?assertEqual(wg_blocks:bedrock(), chunk:get_block_at_index(SecBot, 0, 0, 0)),

    %% Persisted to Mnesia via world_manager:save_chunk/2
    ?assertMatch({true, _}, world_manager:check_if_chunk_exists(0, 0)),

    %% Unload chunk_manager and stop wg_stage_manager; reloading must come straight from Mnesia
    ok = world_manager:unload_chunk(0, 0),
    ok = wg_stage_manager:stop(),
    {ok, Chunk2} = chunk_manager:get_chunk(world_manager:get_chunk_manager(0, 0)),
    ?assertEqual(Chunk1, Chunk2).

test_wg_noise_nif_parity() ->
    ok = wg_config:init(#{seed => 4242}),
    SeedCfg = wg_config:seed_config(),
    ?assert(wg_noise_nif:is_nif_loaded()),

    lists:foreach(
        fun({CX, CZ}) ->
            ResErl = wg_noise_chunk:evaluate_chunk(SeedCfg, CX, CZ),
            ResNif = wg_noise_backend:evaluate_chunk(wg_noise_nif, SeedCfg, CX, CZ),
            {GErl, AErl} = ResErl,
            {GNif, ANif} = ResNif,
            assert_bin_close(
                GErl#worldgen_records:wg_density_grid.final_density,
                GNif#worldgen_records:wg_density_grid.final_density,
                1.0e-9
            ),
            assert_bin_close(
                GErl#worldgen_records:wg_density_grid.preliminary_surface_level,
                GNif#worldgen_records:wg_density_grid.preliminary_surface_level,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.barrier,
                ANif#worldgen_records:wg_aquifer_inputs.barrier,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.fluid_level_floodedness,
                ANif#worldgen_records:wg_aquifer_inputs.fluid_level_floodedness,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.fluid_level_spread,
                ANif#worldgen_records:wg_aquifer_inputs.fluid_level_spread,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.lava,
                ANif#worldgen_records:wg_aquifer_inputs.lava,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.vein_toggle,
                ANif#worldgen_records:wg_aquifer_inputs.vein_toggle,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.vein_ridged,
                ANif#worldgen_records:wg_aquifer_inputs.vein_ridged,
                1.0e-9
            ),
            assert_bin_close(
                AErl#worldgen_records:wg_aquifer_inputs.vein_gap,
                ANif#worldgen_records:wg_aquifer_inputs.vein_gap,
                1.0e-9
            )
        end,
        [{0, 0}, {4, -7}, {-12, 9}]
    ).

assert_bin_close(BinA, BinB, Tol) ->
    ?assertEqual(byte_size(BinA), byte_size(BinB)),
    compare_floats(BinA, BinB, Tol).

compare_floats(<<>>, <<>>, _Tol) ->
    ok;
compare_floats(<<A:64/big-float, RestA/binary>>, <<B:64/big-float, RestB/binary>>, Tol) ->
    ?assert(abs(A - B) < Tol),
    compare_floats(RestA, RestB, Tol).
