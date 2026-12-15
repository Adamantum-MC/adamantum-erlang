-module(wg_phase5_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_phase5_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
         {"wg_region 1x1 and 3x3 get/set, bounds, heightmaps, and uniform collapse",
          fun test_wg_region/0},
         {"wg_carvers loads all 4 definitions and carves caves safely without breaking bedrock",
          fun test_wg_carvers/0},
         {"wg_features loads all 262 placed + 226 configured features and evaluates all modifiers",
          fun test_wg_features_registry_and_modifiers/0},
         {"wg_features places core Overworld feature types in 3x3 region",
          fun test_wg_features_placement_and_3x3/0},
         {timeout, 60,
          {"wg_stage_manager orchestrates multi-stage dependencies deadlock-free with max_workers=1",
           fun test_stage_manager_max_workers_1/0}},
         {timeout, 60,
          {"wg_stage_manager executes features and light with region_3x3 leases when max_workers=2",
           fun test_stage_manager_leases_and_neighbors/0}},
         {timeout, 60,
          {"wg_stage_manager delivers spawn chunk rapidly during 625-chunk login storm",
           fun test_login_chunk_storm_fast_spawn/0}},
         {timeout, 60,
          {"wg_features produces zero floating or bad-soil plants in Overworld 3x3",
           fun test_no_floating_plants_in_overworld/0}},
         {timeout, 60,
          {"wg_features sets valid leaf distances (1..6) and sparse monster rooms",
           fun test_leaf_distance_and_monster_room_rarity/0}},
         {"wg_light attenuates vertical sky light through tree leaves",
          fun test_sky_light_canopy_shadow/0}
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

test_wg_region() ->
    ok = wg_config:init(#{seed => 101}),
    SeedCfg = wg_config:seed_config(),
    Stone = wg_blocks:stone(),
    Air = wg_blocks:air(),
    Water = wg_blocks:water(),

    P0 = (wg_pipeline:new_proto_chunk(SeedCfg, 0, 0))#worldgen_records:proto_chunk{
        sections = #{0 => {uniform, Stone}, 1 => {uniform, Air}}
    },
    P1 = (wg_pipeline:new_proto_chunk(SeedCfg, 1, 0))#worldgen_records:proto_chunk{
        sections = #{0 => {uniform, Air}}
    },
    Reg = wg_region:from_proto_chunks({0, 0}, #{{0, 0} => P0, {1, 0} => P1}),
    ?assert(wg_region:in_bounds(Reg, 5, 10, 5)),
    ?assert(wg_region:in_bounds(Reg, 17, 10, 5)),
    ?assertNot(wg_region:in_bounds(Reg, 32, 10, 5)),
    ?assertNot(wg_region:in_bounds(Reg, 0, -65, 0)),
    ?assertEqual(Stone, wg_region:get_block(Reg, 5, 10, 5)),
    ?assertEqual(Air, wg_region:get_block(Reg, 17, 10, 5)),
    %% Out-of-bounds reads air; out-of-bounds writes are ignored safely
    ?assertEqual(Air, wg_region:get_block(Reg, 100, 10, 100)),
    Reg1 = wg_region:set_block(Reg, 100, 10, 100, Stone),
    Reg2 = wg_region:set_block(Reg1, 17, 5, 5, Water),
    ?assertEqual(Water, wg_region:get_block(Reg2, 17, 5, 5)),
    ?assertEqual(16, wg_region:get_height(Reg2, world_surface_wg, 5, 5)),
    ?assertEqual(6, wg_region:get_height(Reg2, motion_blocking, 17, 5)),

    %% Setting a uniform section back to all-Stone collapses to {uniform, Stone}
    Reg3 = wg_region:set_block(Reg2, 0, 20, 0, Stone),
    Reg4 = wg_region:set_block(Reg3, 0, 20, 0, Air),
    OutMap = wg_region:to_proto_chunks(Reg4),
    OutCenter = maps:get({0, 0}, OutMap),
    ?assertEqual({uniform, Air}, maps:get(1, OutCenter#worldgen_records:proto_chunk.sections)).

test_wg_carvers() ->
    ok = wg_config:init(#{seed => 777}),
    SeedCfg = wg_config:seed_config(),
    AllCarvers = wg_carvers:all_carvers(),
    ?assertEqual(4, map_size(AllCarvers)),
    ?assert(maps:is_key(<<"minecraft:cave">>, AllCarvers)),
    ?assert(maps:is_key(<<"minecraft:cave_extra_underground">>, AllCarvers)),
    ?assert(maps:is_key(<<"minecraft:canyon">>, AllCarvers)),
    ?assert(maps:is_key(<<"minecraft:nether_cave">>, AllCarvers)),

    %% noise_router = undefined is a clean no-op
    NoopCfg = SeedCfg#worldgen_records:wg_seed_config{noise_router = undefined},
    EmptyP = wg_pipeline:new_proto_chunk(NoopCfg, 0, 0),
    NoopP = wg_carvers:apply_carvers(EmptyP, NoopCfg),
    ?assertEqual(carvers, NoopP#worldgen_records:proto_chunk.status),

    %% Run biomes -> noise -> surface -> carvers across several chunks to ensure caves carve
    {TotalCarved, BedrockSafe} = lists:foldl(
        fun({CX, CZ}, {CarvedAcc, SafeAcc}) ->
            P0 = wg_pipeline:new_proto_chunk(SeedCfg, CX, CZ),
            P1 = wg_pipeline:run_biomes_stage(P0, SeedCfg),
            P2 = wg_pipeline:run_noise_stage(P1, SeedCfg),
            P3 = wg_pipeline:run_surface_stage(P2, SeedCfg),
            P4 = wg_pipeline:run_carvers_stage(P3, SeedCfg),
            ?assertEqual(carvers, P4#worldgen_records:proto_chunk.status),
            Mask = P4#worldgen_records:proto_chunk.carver_mask,
            ?assert(is_binary(Mask)),
            C = wg_carvers:carved_count(Mask),
            SecBot = maps:get(-4, P4#worldgen_records:proto_chunk.sections),
            BedrockOk = case SecBot of
                {uniform, Id} -> Id =:= wg_blocks:bedrock();
                List when is_list(List) ->
                    T = list_to_tuple(List),
                    lists:all(
                        fun(I) -> element(I, T) =:= wg_blocks:bedrock() end,
                        lists:seq(1, 256)
                    )
            end,
            {CarvedAcc + C, SafeAcc andalso BedrockOk}
        end,
        {0, true},
        [{0, 0}, {1, 0}, {0, 1}, {2, -1}, {-1, 2}, {3, 3}]
    ),
    ?assert(BedrockSafe),
    ?assert(TotalCarved > 0).

test_wg_features_registry_and_modifiers() ->
    ok = wg_config:init(#{seed => 888}),
    ?assertEqual(262, wg_features:placed_feature_count()),
    ?assertEqual(226, wg_features:configured_feature_count()),
    ?assertMatch(#{<<"feature">> := <<"minecraft:ore_coal">>}, wg_features:placed_feature(<<"minecraft:ore_coal_upper">>)),
    ?assertMatch(#{<<"type">> := <<"minecraft:tree">>}, wg_features:configured_feature(<<"minecraft:oak">>)),

    SeedCfg = wg_config:seed_config(),
    Stone = wg_blocks:stone(),
    Dirt = wg_blocks:dirt(),
    Grass = wg_blocks:grass_block(),
    Water = wg_blocks:water(),
    Air = wg_blocks:air(),

    %% Build a clean flat proto chunk at Y = 64 grass over dirt/stone
    Sec3 = [
        begin
            WY = 48 + Y,
            if
                WY < 60 -> Stone;
                WY < 63 -> Dirt;
                WY =:= 63 -> Grass;
                true -> Air
            end
        end
        || Y <- lists:seq(0, 15), _Z <- lists:seq(0, 15), _X <- lists:seq(0, 15)
    ],
    PlainsId = wg_biome_source:biome_id(<<"minecraft:plains">>),
    AllPlainsBiomes = maps:from_list([{S, PlainsId} || S <- lists:seq(-4, 19)]),
    Proto = (wg_pipeline:new_proto_chunk(SeedCfg, 0, 0))#worldgen_records:proto_chunk{
        sections = #{3 => Sec3, 4 => {uniform, Air}},
        biomes = AllPlainsBiomes
    },
    Reg = wg_region:from_proto_chunk(Proto),
    Rng0 = wg_random:from_seed(12345),
    Ctx = #{min_y => -64, height => 384, current_biome_set => #{PlainsId => true}},

    %% count + in_square + height_range + biome
    Mods1 = [
        #{<<"type">> => <<"minecraft:count">>, <<"count">> => 5},
        #{<<"type">> => <<"minecraft:in_square">>},
        #{<<"type">> => <<"minecraft:height_range">>,
          <<"height">> => #{<<"type">> => <<"minecraft:uniform">>,
                            <<"min_inclusive">> => #{<<"absolute">> => 10},
                            <<"max_inclusive">> => #{<<"absolute">> => 20}}},
        #{<<"type">> => <<"minecraft:biome">>}
    ],
    {Pos1, Rng1} = wg_features:eval_modifiers(Mods1, [{0, -64, 0}], Rng0, Reg, Ctx),
    ?assertEqual(5, length(Pos1)),
    lists:foreach(
        fun({PX, PY, PZ}) ->
            ?assert(PX >= 0 andalso PX =< 15),
            ?assert(PZ >= 0 andalso PZ =< 15),
            ?assert(PY >= 10 andalso PY =< 20)
        end,
        Pos1
    ),

    %% heightmap + surface_water_depth_filter + block_predicate_filter + environment_scan + noise_threshold_count
    Mods2 = [
        #{<<"type">> => <<"minecraft:noise_threshold_count">>,
          <<"noise_level">> => -2.0, <<"below_noise">> => 1, <<"above_noise">> => 4},
        #{<<"type">> => <<"minecraft:heightmap">>, <<"heightmap">> => <<"WORLD_SURFACE_WG">>},
        #{<<"type">> => <<"minecraft:surface_water_depth_filter">>, <<"max_water_depth">> => 0},
        #{<<"type">> => <<"minecraft:block_predicate_filter">>,
          <<"predicate">> => #{<<"type">> => <<"minecraft:matching_blocks">>,
                               <<"blocks">> => <<"minecraft:grass_block">>,
                               <<"offset">> => [0, -1, 0]}},
        #{<<"type">> => <<"minecraft:environment_scan">>,
          <<"direction_of_search">> => <<"down">>,
          <<"max_steps">> => 2,
          <<"target_condition">> => #{<<"type">> => <<"minecraft:matching_blocks">>,
                                      <<"blocks">> => <<"minecraft:grass_block">>}}
    ],
    {Pos2, Rng2} = wg_features:eval_modifiers(Mods2, [{4, -64, 4}], Rng1, Reg, Ctx),
    ?assertEqual(4, length(Pos2)),
    ?assertEqual([{4, 63, 4}, {4, 63, 4}, {4, 63, 4}, {4, 63, 4}], Pos2),

    %% rarity_filter deterministically filters over repeated trials
    RarityMod = [#{<<"type">> => <<"minecraft:rarity_filter">>, <<"chance">> => 2}],
    {PosRarity, _} = wg_features:eval_modifiers(RarityMod, lists:duplicate(40, {0, 64, 0}), Rng2, Reg, Ctx),
    ?assert(length(PosRarity) > 0 andalso length(PosRarity) < 40),
    _ = Water.

test_wg_features_placement_and_3x3() ->
    ok = wg_config:init(#{seed => 555}),
    SeedCfg = wg_config:seed_config(),
    Stone = wg_blocks:stone(),
    Dirt = wg_blocks:dirt(),
    Grass = wg_blocks:grass_block(),
    Water = wg_blocks:water(),
    Air = wg_blocks:air(),
    PlainsId = wg_biome_source:biome_id(<<"minecraft:plains">>),
    SnowyId = wg_biome_source:biome_id(<<"minecraft:snowy_plains">>),

    %% Verify freeze_top_layer in snowy_plains freezes water and places snow
    Sec3Snow = [
        begin
            WY = 48 + Y,
            if
                WY < 62 -> Stone;
                WY =:= 62 -> Dirt;
                WY =:= 63 andalso X < 8 -> Water;
                WY =:= 63 -> Grass;
                true -> Air
            end
        end
        || Y <- lists:seq(0, 15), _Z <- lists:seq(0, 15), X <- lists:seq(0, 15)
    ],
    SnowProto = (wg_pipeline:new_proto_chunk(SeedCfg, 0, 0))#worldgen_records:proto_chunk{
        status = carvers,
        sections = #{-4 => {uniform, wg_blocks:bedrock()}, 3 => Sec3Snow, 4 => {uniform, Air}},
        biomes = #{3 => SnowyId, 4 => SnowyId}
    },
    SnowAfter = wg_features:apply_features(SnowProto, SeedCfg),
    ?assertEqual(features, SnowAfter#worldgen_records:proto_chunk.status),
    SnowReg = wg_region:from_proto_chunk(SnowAfter),
    ?assertEqual(wg_blocks:ice(), wg_region:get_block(SnowReg, 2, 63, 2)),
    ?assertEqual(wg_blocks:snow(), wg_region:get_block(SnowReg, 12, 64, 12)),

    %% Verify real Overworld 3x3 features stage runs cleanly on carvers-ready chunks
    {P00, PNeighbors} = build_carved_3x3(SeedCfg, 0, 0),
    OutMap = wg_features:apply_features({0, 0}, PNeighbors#{{0, 0} => P00}, SeedCfg),
    ?assertEqual(features, (maps:get({0, 0}, OutMap))#worldgen_records:proto_chunk.status),
    _ = PlainsId.

test_stage_manager_max_workers_1() ->
    ok = wg_config:init(#{seed => 4242, max_workers => 1}),
    {ok, _} = wg_scheduler:start_link(#{max_workers => 1}),
    {ok, _} = wg_stage_manager:start_link(#{}),

    %% Must complete without deadlock even with 1 worker across radius-1 & radius-8 deps!
    {ok, ChunkCol} = wg_stage_manager:generate_chunk(0, 0),
    ?assertMatch(#chunk_records:chunk_column{x = 0, z = 0, min_y = -64, max_y = 320}, ChunkCol),
    ?assertNotEqual(undefined, ChunkCol#chunk_records:chunk_column.light),
    Stats = wg_stage_manager:stats(),
    ?assert(maps:get(region_3x3, maps:get(lease_counts, Stats), 0) >= 2).

test_stage_manager_leases_and_neighbors() ->
    ok = wg_config:init(#{seed => 4242, max_workers => 2}),
    {ok, _} = wg_scheduler:start_link(#{max_workers => 2}),
    {ok, _} = wg_stage_manager:start_link(#{}),

    {ok, ProtoFeatures} = wg_stage_manager:ensure_stage({0, 0}, features, 60000),
    ?assertEqual(features, ProtoFeatures#worldgen_records:proto_chunk.status),

    %% All 8 neighbors around (0,0) must have reached at least `carvers`
    lists:foreach(
        fun({NX, NZ}) ->
            {ok, NP} = wg_stage_manager:get_proto_chunk(NX, NZ),
            ?assert(
                wg_pipeline:stage_index(NP#worldgen_records:proto_chunk.status) >=
                wg_pipeline:stage_index(carvers)
            )
        end,
        [{DX, DZ} || DX <- [-1, 0, 1], DZ <- [-1, 0, 1], {DX, DZ} =/= {0, 0}]
    ),

    %% Advance to `light` and confirm neighbors reached at least `initialize_light`
    {ok, ProtoLight} = wg_stage_manager:ensure_stage({0, 0}, light, 60000),
    ?assertEqual(light, ProtoLight#worldgen_records:proto_chunk.status),
    ?assertMatch(#packet_records:light_data{}, ProtoLight#worldgen_records:proto_chunk.light_data),
    lists:foreach(
        fun({NX, NZ}) ->
            {ok, NP} = wg_stage_manager:get_proto_chunk(NX, NZ),
            ?assert(
                wg_pipeline:stage_index(NP#worldgen_records:proto_chunk.status) >=
                wg_pipeline:stage_index(initialize_light)
            )
        end,
        [{DX, DZ} || DX <- [-1, 0, 1], DZ <- [-1, 0, 1], {DX, DZ} =/= {0, 0}]
    ),

    Stats = wg_stage_manager:stats(),
    LeaseCounts = maps:get(lease_counts, Stats),
    ?assert(maps:get(region_3x3, LeaseCounts, 0) >= 2),
    ?assert(maps:get(single, LeaseCounts, 0) > 0).

test_login_chunk_storm_fast_spawn() ->
    ok = wg_config:init(#{seed => 0}),
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    {ok, _} = chunk_sup:start_link(),
    {ok, _} = world_manager:start_link(),
    {ok, _} = wg_scheduler:start_link(),
    {ok, _} = wg_stage_manager:start_link(),
    wg_scheduler:update_player_chunk(self(), {0, 0}),
    R = 12,
    Coords = lists:sort(
        fun({X1, Z1}, {X2, Z2}) -> (X1 * X1 + Z1 * Z1) =< (X2 * X2 + Z2 * Z2) end,
        [{X, Z} || X <- lists:seq(-R, R), Z <- lists:seq(-R, R)]
    ),
    ?assertEqual(625, length(Coords)),
    lists:foreach(fun({CX, CZ}) -> world_manager:request_chunk(CX, CZ, self()) end, Coords),
    SpawnChunk = receive
        {chunk_ready, {0, 0}, Col} -> Col
    after 5000 ->
        error(spawn_chunk_timeout)
    end,
    ?assertMatch(#chunk_records:chunk_column{x = 0, z = 0}, SpawnChunk),
    Stats = wg_stage_manager:stats(),
    ?assert(maps:is_key(active_requests, Stats)).

test_no_floating_plants_in_overworld() ->
    ok = wg_config:init(#{seed => 0}),
    wg_blocks:ensure_initialized(),
    wg_features:ensure_initialized(),
    SeedCfg = wg_config:seed_config(),
    PlantNames = [
        'minecraft:short_grass', 'minecraft:tall_grass', 'minecraft:fern', 'minecraft:large_fern',
        'minecraft:dandelion', 'minecraft:poppy', 'minecraft:blue_orchid', 'minecraft:allium',
        'minecraft:azure_bluet', 'minecraft:red_tulip', 'minecraft:orange_tulip', 'minecraft:white_tulip',
        'minecraft:pink_tulip', 'minecraft:oxeye_daisy', 'minecraft:cornflower', 'minecraft:lily_of_the_valley',
        'minecraft:sunflower', 'minecraft:lilac', 'minecraft:rose_bush', 'minecraft:peony',
        'minecraft:wildflowers', 'minecraft:pink_petals', 'minecraft:leaf_litter', 'minecraft:bush',
        'minecraft:firefly_bush', 'minecraft:short_dry_grass', 'minecraft:tall_dry_grass',
        'minecraft:dead_bush', 'minecraft:cactus', 'minecraft:sugar_cane', 'minecraft:brown_mushroom',
        'minecraft:red_mushroom', 'minecraft:sweet_berry_bush', 'minecraft:snow', 'minecraft:bamboo',
        'minecraft:lily_pad', 'minecraft:seagrass', 'minecraft:tall_seagrass', 'minecraft:kelp', 'minecraft:kelp_plant'
    ],
    PlantSet = maps:from_list([{N, true} || N <- PlantNames]),
    Coords = [{CX, CZ} || CX <- lists:seq(-1, 1), CZ <- lists:seq(-1, 1)],
    BadPlants = lists:foldl(
        fun({CX, CZ}, Acc0) ->
            Col = wg_pipeline:generate_chunk(SeedCfg, CX, CZ),
            Secs = Col#chunk_records:chunk_column.chunk_sections,
            lists:foldl(
                fun(SecIdx, Acc1) ->
                    Sec = maps:get(SecIdx, Secs),
                    BaseY = SecIdx * 16,
                    lists:foldl(
                        fun(LY, Acc2) ->
                            WY = BaseY + LY,
                            lists:foldl(
                                fun({LX, LZ}, Acc3) ->
                                    Id = chunk:get_block_at_index(Sec, LX, LY, LZ),
                                    Name = wg_blocks:block_name(Id),
                                    case maps:is_key(Name, PlantSet) of
                                        false ->
                                            Acc3;
                                        true ->
                                            IsUpper = maps:get(<<"half">>, wg_blocks:properties(Id), <<>>) =:= <<"upper">>,
                                            BelowId = if
                                                WY =< -64 -> 0;
                                                true -> chunk:get_block_at_index(maps:get((WY - 1) bsr 4, Secs), LX, (WY - 1) band 15, LZ)
                                            end,
                                            IsFloating = case IsUpper of
                                                true -> false;
                                                false ->
                                                    wg_blocks:is_air(BelowId) orelse
                                                    wg_blocks:is_leaves(BelowId) orelse
                                                    (Name =/= 'minecraft:lily_pad' andalso
                                                     Name =/= 'minecraft:seagrass' andalso
                                                     Name =/= 'minecraft:tall_seagrass' andalso
                                                     Name =/= 'minecraft:kelp' andalso
                                                     Name =/= 'minecraft:kelp_plant' andalso
                                                     wg_blocks:is_water(BelowId)) orelse
                                                    (Name =:= 'minecraft:short_grass' andalso (not wg_blocks:is_in_tag(BelowId, <<"#minecraft:supports_vegetation">>))) orelse
                                                    (Name =:= 'minecraft:bush' andalso (not wg_blocks:is_in_tag(BelowId, <<"#minecraft:supports_vegetation">>)))
                                            end,
                                            case IsFloating of
                                                true -> [{CX, CZ, LX, WY, LZ, Name, wg_blocks:block_name(BelowId)} | Acc3];
                                                false -> Acc3
                                            end
                                    end
                                end,
                                Acc2,
                                [{LX, LZ} || LZ <- lists:seq(0, 15), LX <- lists:seq(0, 15)]
                            )
                        end,
                        Acc1,
                        lists:seq(0, 15)
                    )
                end,
                Acc0,
                lists:seq(-4, 19)
            )
        end,
        [],
        Coords
    ),
    ?assertEqual([], BadPlants).

test_leaf_distance_and_monster_room_rarity() ->
    ok = wg_config:init(#{seed => 0}),
    wg_blocks:ensure_initialized(),
    wg_features:ensure_initialized(),
    SeedCfg = wg_config:seed_config(),
    Coords = [{CX, CZ} || CX <- lists:seq(-1, 1), CZ <- lists:seq(-1, 1)],
    {ValidDistLeaves, SpawnerCount} = lists:foldl(
        fun({CX, CZ}, {LeafAcc, SpawnerAcc}) ->
            Col = wg_pipeline:generate_chunk(SeedCfg, CX, CZ),
            Secs = Col#chunk_records:chunk_column.chunk_sections,
            lists:foldl(
                fun(SecIdx, {LA, SA}) ->
                    Sec = maps:get(SecIdx, Secs),
                    lists:foldl(
                        fun({LX, LY, LZ}, {L0, S0}) ->
                            Id = chunk:get_block_at_index(Sec, LX, LY, LZ),
                            case wg_blocks:is_leaves(Id) of
                                true ->
                                    Dist = maps:get(<<"distance">>, wg_blocks:properties(Id), <<"7">>),
                                    L1 = case lists:member(Dist, [<<"1">>, <<"2">>, <<"3">>, <<"4">>, <<"5">>, <<"6">>]) of
                                        true -> L0 + 1;
                                        false -> L0
                                    end,
                                    {L1, S0};
                                false ->
                                    S1 = case wg_blocks:block_name(Id) of
                                        'minecraft:spawner' -> S0 + 1;
                                        _ -> S0
                                    end,
                                    {L0, S1}
                            end
                        end,
                        {LA, SA},
                        [{LX, LY, LZ} || LY <- lists:seq(0, 15), LZ <- lists:seq(0, 15), LX <- lists:seq(0, 15)]
                    )
                end,
                {LeafAcc, SpawnerAcc},
                lists:seq(-4, 19)
            )
        end,
        {0, 0},
        Coords
    ),
    ?assert(ValidDistLeaves > 0),
    ?assert(SpawnerCount =< 5).

test_sky_light_canopy_shadow() ->
    ok = wg_config:init(#{seed => 1}),
    wg_blocks:ensure_initialized(),
    SeedCfg = wg_config:seed_config(),
    Air = wg_blocks:air(),
    Stone = wg_blocks:stone(),
    OakLeaves = wg_blocks:state_id(<<"minecraft:oak_leaves">>, #{<<"distance">> => <<"1">>, <<"persistent">> => <<"false">>, <<"waterlogged">> => <<"false">>}),
    %% Place stone floor at Y=63 and a 5x5 oak leaf canopy at Y=67..69 centered at (8,8)
    Sec3 = [
        begin
            WY = 48 + Y,
            if WY =< 63 -> Stone; true -> Air end
        end
        || Y <- lists:seq(0, 15), _Z <- lists:seq(0, 15), _X <- lists:seq(0, 15)
    ],
    Sec4 = [
        begin
            WY = 64 + Y,
            case WY >= 67 andalso WY =< 69 andalso X >= 6 andalso X =< 10 andalso Z >= 6 andalso Z =< 10 of
                true -> OakLeaves;
                false -> Air
            end
        end
        || Y <- lists:seq(0, 15), Z <- lists:seq(0, 15), X <- lists:seq(0, 15)
    ],
    Proto0 = (wg_pipeline:new_proto_chunk(SeedCfg, 0, 0))#worldgen_records:proto_chunk{
        status = features,
        sections = #{3 => Sec3, 4 => Sec4}
    },
    ProtoInit = wg_light:initialize_light(Proto0, SeedCfg),
    ?assertEqual(15, wg_light:get_sky_light(ProtoInit, 2, 64, 2, undefined)),
    %% Directly under 3 leaf layers, vertical sky light is attenuated (15 - 1 - 1 - 1 - 1 = 11)
    ?assert(wg_light:get_sky_light(ProtoInit, 8, 66, 8, undefined) < 15),
    %% Lateral BFS should propagate open-sky light smoothly under canopy edges, while staying =< 14 under shade
    ProtoLit = wg_light:propagate_light(ProtoInit, SeedCfg),
    ShadeSky = wg_light:get_sky_light(ProtoLit, 8, 66, 8, undefined),
    ?assert(ShadeSky >= 11 andalso ShadeSky =< 14).

build_carved_3x3(SeedCfg, CX, CZ) ->
    Pairs = [
        begin
            P0 = wg_pipeline:new_proto_chunk(SeedCfg, NX, NZ),
            P1 = wg_pipeline:run_structure_starts_stage(P0, SeedCfg),
            P2 = wg_pipeline:run_structure_references_stage(P1, SeedCfg),
            P3 = wg_pipeline:run_biomes_stage(P2, SeedCfg),
            P4 = wg_pipeline:run_noise_stage(P3, SeedCfg),
            P5 = wg_pipeline:run_surface_stage(P4, SeedCfg),
            P6 = wg_pipeline:run_carvers_stage(P5, SeedCfg),
            {{NX, NZ}, P6}
        end
        || NX <- [CX - 1, CX, CX + 1],
           NZ <- [CZ - 1, CZ, CZ + 1]
    ],
    Map = maps:from_list(Pairs),
    {maps:get({CX, CZ}, Map), Map}.
