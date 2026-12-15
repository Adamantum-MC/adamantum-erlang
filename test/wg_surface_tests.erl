-module(wg_surface_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_surface_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
         {"All 15 surface_rule rule and condition types evaluate accurately", fun test_all_rule_and_condition_types/0},
         {"Overworld surface_rule compiles and places bedrock, deepslate, and topsoil", fun test_overworld_surface_generation/0},
         {"Bandlands terracotta strata generation is deterministic and cyclic", fun test_bandlands_strata/0},
         {"Ore vein blocks survive surface stage untouched", fun test_ore_vein_preservation/0}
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
%% Unit Tests for All 15 Rule & Condition Types
%%====================================================================

test_all_rule_and_condition_types() ->
    ok = wg_config:init(#{seed => 555}),
    SeedCfg = wg_config:seed_config(),
    #worldgen_records:wg_noise_router{} = _Router = SeedCfg#worldgen_records:wg_seed_config.noise_router,
    RootRng = wg_random:from_seed(555),
    {PF, _} = wg_random:fork_positional(RootRng),
    NoiseParams = wg_config:noise_params(),
    Noises = maps:map(
        fun(Name, P) ->
            {N, _} = wg_normal_noise:new(wg_random:from_hash_of(PF, Name), P),
            N
        end,
        NoiseParams
    ),

    PlainsId = wg_biome_source:biome_id(<<"minecraft:plains">>),
    DesertId = wg_biome_source:biome_id(<<"minecraft:desert">>),
    SnowyPlainsId = wg_biome_source:biome_id(<<"minecraft:snowy_plains">>),
    GrassId = wg_blocks:grass_block(),
    DirtId = wg_blocks:dirt(),
    SandId = wg_blocks:sand(),
    StoneId = wg_blocks:stone(),

    %% Compile a synthetic rule exercising:
    %% sequence, condition, block, bandlands, not, biome (single & list),
    %% y_above, water, stone_depth (floor & ceiling), vertical_gradient,
    %% noise_threshold (is_3d=false & is_3d=true), above_preliminary_surface,
    %% steep, hole, temperature.
    RuleJson = #{
        <<"type">> => <<"minecraft:sequence">>,
        <<"sequence">> => [
            #{
                <<"type">> => <<"minecraft:condition">>,
                <<"if_true">> => #{
                    <<"type">> => <<"minecraft:vertical_gradient">>,
                    <<"random_name">> => <<"minecraft:test_bedrock">>,
                    <<"true_at_and_below">> => #{<<"above_bottom">> => 0},
                    <<"false_at_and_above">> => #{<<"above_bottom">> => 5}
                },
                <<"then_run">> => #{
                    <<"type">> => <<"minecraft:block">>,
                    <<"result_state">> => #{<<"Name">> => <<"minecraft:bedrock">>}
                }
            },
            #{
                <<"type">> => <<"minecraft:condition">>,
                <<"if_true">> => #{<<"type">> => <<"minecraft:steep">>},
                <<"then_run">> => #{
                    <<"type">> => <<"minecraft:block">>,
                    <<"result_state">> => #{<<"Name">> => <<"minecraft:stone">>}
                }
            },
            #{
                <<"type">> => <<"minecraft:condition">>,
                <<"if_true">> => #{<<"type">> => <<"minecraft:hole">>},
                <<"then_run">> => #{
                    <<"type">> => <<"minecraft:block">>,
                    <<"result_state">> => #{<<"Name">> => <<"minecraft:dirt">>}
                }
            },
            #{
                <<"type">> => <<"minecraft:condition">>,
                <<"if_true">> => #{<<"type">> => <<"minecraft:biome">>, <<"biome_is">> => <<"minecraft:desert">>},
                <<"then_run">> => #{<<"type">> => <<"minecraft:bandlands">>}
            },
            #{
                <<"type">> => <<"minecraft:condition">>,
                <<"if_true">> => #{
                    <<"type">> => <<"minecraft:biome">>,
                    <<"biome_is">> => [<<"minecraft:plains">>, <<"minecraft:snowy_plains">>]
                },
                <<"then_run">> => #{
                    <<"type">> => <<"minecraft:condition">>,
                    <<"if_true">> => #{<<"type">> => <<"minecraft:above_preliminary_surface">>},
                    <<"then_run">> => #{
                        <<"type">> => <<"minecraft:condition">>,
                        <<"if_true">> => #{
                            <<"type">> => <<"minecraft:water">>,
                            <<"offset">> => 0,
                            <<"surface_depth_multiplier">> => 0,
                            <<"add_stone_depth">> => false
                        },
                        <<"then_run">> => #{
                            <<"type">> => <<"minecraft:condition">>,
                            <<"if_true">> => #{
                                <<"type">> => <<"minecraft:stone_depth">>,
                                <<"offset">> => 0,
                                <<"add_surface_depth">> => false,
                                <<"secondary_depth_range">> => 0,
                                <<"surface_type">> => <<"floor">>
                            },
                            <<"then_run">> => #{
                                <<"type">> => <<"minecraft:condition">>,
                                <<"if_true">> => #{<<"type">> => <<"minecraft:temperature">>},
                                <<"then_run">> => #{
                                    <<"type">> => <<"minecraft:block">>,
                                    <<"result_state">> => #{<<"Name">> => <<"minecraft:sand">>}
                                }
                            }
                        }
                    }
                }
            },
            #{
                <<"type">> => <<"minecraft:block">>,
                <<"result_state">> => #{
                    <<"Name">> => <<"minecraft:grass_block">>,
                    <<"Properties">> => #{<<"snowy">> => <<"false">>}
                }
            }
        ]
    },
    Sys = wg_surface:compile(RuleJson, #{
        noises => Noises,
        pos_factory => PF,
        min_y => -64,
        height => 384
    }),
    %% Extract compiled AST from record via apply or test individual conditions directly
    ClayBands = wg_surface:generate_clay_bands(wg_random:from_hash_of(PF, <<"minecraft:clay_bands">>)),
    BaseOpts = #{
        world_x => 10, world_y => 70, world_z => -5,
        biome_id => PlainsId,
        stone_depth_above => 1,
        stone_depth_below => 1,
        water_height => -1000000000,
        surface_depth => 3,
        surface_secondary => 0.0,
        min_surface_level => 60,
        is_steep => false,
        clay_bands => ClayBands,
        clay_bands_offset_noise => maps:get(<<"minecraft:clay_bands_offset">>, Noises)
    },
    BaseCtx = wg_surface:new_eval_ctx(BaseOpts),

    %% Test compiled full rule via sequence AST stored in record
    RuleAst = wg_surface:rule_ast(Sys),

    %% Bedrock at Y=-64
    {ok, BedrockOut, _} = wg_surface:eval_rule(RuleAst, wg_surface:new_eval_ctx(BaseOpts#{world_y => -64})),
    ?assertEqual(wg_blocks:bedrock(), BedrockOut),
    %% Steep overrides to stone
    {ok, SteepOut, _} = wg_surface:eval_rule(RuleAst, wg_surface:new_eval_ctx(BaseOpts#{is_steep => true})),
    ?assertEqual(StoneId, SteepOut),
    %% Hole overrides to dirt
    {ok, HoleOut, _} = wg_surface:eval_rule(RuleAst, wg_surface:new_eval_ctx(BaseOpts#{surface_depth => 0})),
    ?assertEqual(DirtId, HoleOut),
    %% Desert triggers bandlands
    {ok, BandOut, _} = wg_surface:eval_rule(RuleAst, wg_surface:new_eval_ctx(BaseOpts#{biome_id => DesertId})),
    ?assert(lists:member(BandOut, tuple_to_list(ClayBands))),
    %% Snowy plains triggers temperature -> sand
    {ok, SnowTempOut, _} = wg_surface:eval_rule(RuleAst, wg_surface:new_eval_ctx(BaseOpts#{biome_id => SnowyPlainsId})),
    ?assertEqual(SandId, SnowTempOut),
    %% Plains at Y=70 is warm -> falls through to grass_block
    {ok, PlainsOut, _} = wg_surface:eval_rule(RuleAst, BaseCtx),
    ?assertEqual(GrassId, PlainsOut),

    %% Direct condition tests: not, y_above, water, stone_depth ceiling, noise_threshold (2D and 3D)
    {false, _} = wg_surface:eval_cond({not_cond, steep}, wg_surface:new_eval_ctx(BaseOpts#{is_steep => true})),
    {true, _} = wg_surface:eval_cond({y_above, 64, 2, false}, wg_surface:new_eval_ctx(BaseOpts#{world_y => 70, surface_depth => 3})),
    {false, _} = wg_surface:eval_cond({y_above, 64, 2, false}, wg_surface:new_eval_ctx(BaseOpts#{world_y => 69, surface_depth => 3})),
    %% Water condition: true when no water above, false when submerged below water_height
    {true, _} = wg_surface:eval_cond({water, 0, 0, false}, BaseCtx),
    {false, _} = wg_surface:eval_cond({water, 0, 0, false}, wg_surface:new_eval_ctx(BaseOpts#{world_y => 60, water_height => 63})),
    {true, _} = wg_surface:eval_cond({water, -6, 0, true}, wg_surface:new_eval_ctx(BaseOpts#{world_y => 60, water_height => 63, stone_depth_above => 1})),
    %% Ceiling stone_depth checks stone_depth_below
    {true, _} = wg_surface:eval_cond({stone_depth, 0, false, 0, ceiling}, wg_surface:new_eval_ctx(BaseOpts#{stone_depth_below => 1})),
    {false, _} = wg_surface:eval_cond({stone_depth, 0, false, 0, ceiling}, wg_surface:new_eval_ctx(BaseOpts#{stone_depth_below => 2})),
    %% Noise threshold 2D caches per column; 3D samples Y
    SurfNoise = maps:get(<<"minecraft:surface">>, Noises),
    Val2D = wg_normal_noise:sample(SurfNoise, 10.0, 0.0, -5.0),
    {true, CtxCached} = wg_surface:eval_cond(
        {noise_threshold, <<"minecraft:surface">>, SurfNoise, Val2D - 0.01, Val2D + 0.01, false},
        BaseCtx
    ),
    {false, _} = wg_surface:eval_cond(
        {noise_threshold, <<"minecraft:surface">>, SurfNoise, 999.0, 1000.0, false},
        CtxCached
    ),
    {true, _} = wg_surface:eval_cond(
        {noise_threshold, <<"minecraft:surface">>, SurfNoise, 998.0, 1000.0, false},
        wg_surface:new_eval_ctx(BaseOpts#{col_noise_cache => #{<<"minecraft:surface">> => 999.0}})
    ),
    SulfurGrad = maps:get(<<"minecraft:sulfur_cave_gradient">>, Noises),
    Val3D = wg_normal_noise:sample(SulfurGrad, 10.0, 70.0, -5.0),
    {true, _} = wg_surface:eval_cond(
        {noise_threshold, <<"minecraft:sulfur_cave_gradient">>, SulfurGrad, Val3D - 0.01, Val3D + 0.01, true},
        BaseCtx
    ).

%%====================================================================
%% Overworld End-to-End Surface Rules
%%====================================================================

test_overworld_surface_generation() ->
    ok = wg_config:init(#{seed => 123456}),
    SeedCfg = wg_config:seed_config(),
    Bedrock = wg_blocks:bedrock(),
    Deepslate = wg_blocks:state_id(<<"minecraft:deepslate">>, #{<<"axis">> => <<"y">>}),
    Grass = wg_blocks:grass_block(),
    Dirt = wg_blocks:dirt(),
    Sand = wg_blocks:sand(),
    SnowBlock = wg_blocks:snow_block(),
    Stone = wg_blocks:stone(),

    Col = wg_pipeline:generate_chunk(SeedCfg, 0, 0),
    SecBottom = chunk:get_chunk_from_chunk_column(Col, -64),
    %% Y = -64 (local Y = 0) must be 100% bedrock
    BedrockY0 = [
        chunk:get_block_at_index(SecBottom, X, 0, Z)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    ?assert(lists:all(fun(B) -> B =:= Bedrock end, BedrockY0)),
    %% Y = -59 (local Y = 5) must have 0 bedrock
    BedrockY5 = [
        chunk:get_block_at_index(SecBottom, X, 5, Z)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    ?assert(lists:all(fun(B) -> B =/= Bedrock end, BedrockY5)),

    %% Check deepslate below Y=0 (e.g. Y=-16, Sec -1) and no deepslate at Y=16 (Sec 1)
    SecNeg1 = chunk:get_chunk_from_chunk_column(Col, -16),
    SecPos1 = chunk:get_chunk_from_chunk_column(Col, 16),
    NegBlocks = [
        chunk:get_block_at_index(SecNeg1, X, 0, Z)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    PosBlocks = [
        chunk:get_block_at_index(SecPos1, X, 0, Z)
        || X <- lists:seq(0, 15), Z <- lists:seq(0, 15)
    ],
    ?assert(lists:any(fun(B) -> B =:= Deepslate end, NegBlocks)),
    ?assert(lists:all(fun(B) -> B =/= Deepslate end, PosBlocks)),

    %% Across a few Overworld chunks, surface topsoil blocks (grass_block/dirt/sand/snow_block) appear
    TopBlocks = lists:flatmap(
        fun({CX, CZ}) ->
            C = wg_pipeline:generate_chunk(SeedCfg, CX, CZ),
            HM = C#chunk_records:chunk_column.heightmaps,
            WS = maps:get(world_surface, HM),
            [
                begin
                    TopY = wg_heightmaps:get_height(WS, X, Z, -64, 384) - 1,
                    if
                        TopY >= -64 ->
                            Sec = chunk:get_chunk_from_chunk_column(C, TopY),
                            chunk:get_block_at_index(Sec, X, TopY band 15, Z);
                        true ->
                            wg_blocks:air()
                    end
                end
                || X <- [0, 8], Z <- [0, 8]
            ]
        end,
        [{0, 0}, {5, 5}, {-5, 5}, {10, -10}, {-15, -15}]
    ),
    SurfaceSet = [Grass, Dirt, Sand, SnowBlock, wg_blocks:gravel(), wg_blocks:water(), Stone],
    ?assert(lists:any(fun(B) -> lists:member(B, [Grass, Dirt, Sand, SnowBlock]) end, TopBlocks)),
    ?assert(lists:all(fun(B) -> B =/= Bedrock end, TopBlocks)),
    _ = SurfaceSet.

test_bandlands_strata() ->
    ok = wg_blocks:init(),
    Rng1 = wg_random:from_seed(98765),
    Rng2 = wg_random:from_seed(98765),
    Bands1 = wg_surface:generate_clay_bands(Rng1),
    Bands2 = wg_surface:generate_clay_bands(Rng2),
    ?assertEqual(192, tuple_size(Bands1)),
    ?assertEqual(Bands1, Bands2),
    Distinct = lists:usort(tuple_to_list(Bands1)),
    ?assert(length(Distinct) >= 4),
    ?assert(lists:member(wg_blocks:terracotta(), Distinct)),
    ?assert(lists:member(wg_blocks:state_id(<<"minecraft:orange_terracotta">>, #{}), Distinct)).

test_ore_vein_preservation() ->
    ok = wg_config:init(#{seed => 42}),
    SeedCfg = wg_config:seed_config(),
    Tuff = wg_blocks:tuff(),
    IronOre = wg_blocks:deepslate_iron_ore(),
    P0 = wg_pipeline:new_proto_chunk(SeedCfg, 0, 0),
    P1 = wg_pipeline:run_biomes_stage(P0, SeedCfg),
    P2 = wg_pipeline:run_noise_stage(P1, SeedCfg),
    %% Inject tuff and deepslate_iron_ore into section -2 (Y = -32..-17) where deepslate rule would run
    RawSecNeg2 = case maps:get(-2, P2#worldgen_records:proto_chunk.sections) of
        {uniform, B} -> lists:duplicate(4096, B);
        List -> List
    end,
    %% Replace index 0 (X=0, Y=-32, Z=0) with Tuff and index 1 (X=1, Y=-32, Z=0) with IronOre
    [_Old0, _Old1 | Rest] = RawSecNeg2,
    PatchedSec = [Tuff, IronOre | Rest],
    P2Patched = P2#worldgen_records:proto_chunk{
        sections = (P2#worldgen_records:proto_chunk.sections)#{-2 => PatchedSec}
    },
    P3 = wg_pipeline:run_surface_stage(P2Patched, SeedCfg),
    Col = wg_pipeline:finalize_chunk(P3),
    SecNeg2 = chunk:get_chunk_from_chunk_column(Col, -32),
    ?assertEqual(Tuff, chunk:get_block_at_index(SecNeg2, 0, 0, 0)),
    ?assertEqual(IronOre, chunk:get_block_at_index(SecNeg2, 1, 0, 0)).
