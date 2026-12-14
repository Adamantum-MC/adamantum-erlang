-module(wg_density_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_density_unit_test_() ->
    [
        {"Constant folding, identity simplification, and zero short-circuit", fun test_constant_folding_and_short_circuit/0},
        {"Arithmetic, unary, clamp, y_clamped_gradient, and range_choice", fun test_operators_and_vertical/0},
        {"Minecraft 26.2 interval_select operator", fun test_interval_select/0},
        {"Minecraft 26.2 invert operator with zero guard", fun test_invert/0},
        {"Nested cubic Hermite spline and endpoint extrapolation", fun test_spline/0},
        {"Noise, shifted_noise, shift_a, shift_b, and old_blended_noise", fun test_noise_nodes/0},
        {"flat_cache, cache_2d, cache_once, and find_top_surface", fun test_caches_and_find_top_surface/0},
        {"Cycle detection, unknown references, and cache-ID deduplication", fun test_compiler_validation_and_dedup/0}
    ].

wg_overworld_router_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
         {"Overworld registry loads 35 files and compiles all 15 router channels", fun test_overworld_router_and_sampling/0},
         {"Overworld cached vs uncached evaluation equivalence", fun test_cached_uncached_equivalence/0},
         {"Overworld chunk evaluation and pipeline generation within performance budget", fun test_overworld_performance_budget/0}
     ]}.

setup() ->
    try persistent_term:erase({wg_config, settings}) catch _:_ -> ok end,
    try persistent_term:erase({wg_blocks, table}) catch _:_ -> ok end,
    ok.

cleanup(_State) ->
    try persistent_term:erase({wg_config, settings}) catch _:_ -> ok end,
    try persistent_term:erase({wg_blocks, table}) catch _:_ -> ok end,
    ok.

%%====================================================================
%% Unit tests for all 30 node types & compiler
%%====================================================================

test_constant_folding_and_short_circuit() ->
    Ctx0 = wg_density:new_compile_ctx(#{}),
    {AddZero, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:add">>,
        <<"argument1">> => 0.0,
        <<"argument2">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 10.0
        }
    }, Ctx0),
    ?assertEqual({y_clamped_gradient, 0, 10, 0.0, 10.0}, AddZero),

    {MulOne, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:mul">>,
        <<"argument1">> => 1.0,
        <<"argument2">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 10.0
        }
    }, Ctx0),
    ?assertEqual({y_clamped_gradient, 0, 10, 0.0, 10.0}, MulOne),

    %% Mul by 0.0 folds to constant 0.0
    {MulZero, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:mul">>,
        <<"argument1">> => 0.0,
        <<"argument2">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 10.0
        }
    }, Ctx0),
    ?assertEqual({const, 0.0}, MulZero),

    %% Runtime zero short-circuit avoids evaluating argument2 when argument1 == 0.0
    {RuntimeMul, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:mul">>,
        <<"argument1">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 2.0
        },
        <<"argument2">> => #{
            <<"type">> => <<"minecraft:cache_once">>,
            <<"argument">> => #{
                <<"type">> => <<"minecraft:y_clamped_gradient">>,
                <<"from_y">> => 0, <<"to_y">> => 10,
                <<"from_value">> => 5.0, <<"to_value">> => 5.0
            }
        }
    }, Ctx0),
    ?assertEqual(0.0, wg_density:eval(RuntimeMul, 0, 0, 0)),
    ?assertEqual(10.0, wg_density:eval(RuntimeMul, 0, 10, 0)).

test_operators_and_vertical() ->
    Ctx = wg_density:new_compile_ctx(#{}),
    YGrad = #{
        <<"type">> => <<"minecraft:y_clamped_gradient">>,
        <<"from_y">> => -10, <<"to_y">> => 10,
        <<"from_value">> => -2.0, <<"to_value">> => 2.0
    },
    Cases = [
        {#{<<"type">> => <<"minecraft:add">>, <<"argument1">> => YGrad, <<"argument2">> => 1.5}, 0, 1.5},
        {#{<<"type">> => <<"minecraft:min">>, <<"argument1">> => YGrad, <<"argument2">> => 0.5}, 10, 0.5},
        {#{<<"type">> => <<"minecraft:max">>, <<"argument1">> => YGrad, <<"argument2">> => -0.5}, -10, -0.5},
        {#{<<"type">> => <<"minecraft:abs">>, <<"argument">> => YGrad}, -10, 2.0},
        {#{<<"type">> => <<"minecraft:square">>, <<"argument">> => YGrad}, -10, 4.0},
        {#{<<"type">> => <<"minecraft:cube">>, <<"argument">> => YGrad}, -10, -8.0},
        {#{<<"type">> => <<"minecraft:half_negative">>, <<"argument">> => YGrad}, -10, -1.0},
        {#{<<"type">> => <<"minecraft:half_negative">>, <<"argument">> => YGrad}, 10, 2.0},
        {#{<<"type">> => <<"minecraft:quarter_negative">>, <<"argument">> => YGrad}, -10, -0.5},
        {#{<<"type">> => <<"minecraft:quarter_negative">>, <<"argument">> => YGrad}, 10, 2.0},
        {#{<<"type">> => <<"minecraft:clamp">>, <<"input">> => YGrad, <<"min">> => -1.0, <<"max">> => 1.0}, 10, 1.0},
        {#{<<"type">> => <<"minecraft:blend_alpha">>}, 0, 1.0},
        {#{<<"type">> => <<"minecraft:blend_offset">>}, 0, 0.0},
        {#{<<"type">> => <<"minecraft:end_islands">>}, 0, 0.0},
        {#{<<"type">> => <<"minecraft:blend_density">>, <<"argument">> => YGrad}, 10, 2.0},
        {#{<<"type">> => <<"minecraft:interpolated">>, <<"argument">> => YGrad}, 10, 2.0}
    ],
    lists:foreach(
        fun({Json, Y, Expected}) ->
            {Ast, _} = wg_density:compile(Json, Ctx),
            ?assertEqual(Expected, wg_density:eval(Ast, 0, Y, 0))
        end,
        Cases
    ),

    %% squeeze(0.5) = 0.5/2 - 0.125/24
    {SqueezeAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:squeeze">>,
        <<"argument">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 0.5
        }
    }, Ctx),
    ?assert(abs(wg_density:eval(SqueezeAst, 0, 10, 0) - (0.25 - 0.125 / 24.0)) < 1.0e-12),

    %% range_choice: [min_inclusive, max_exclusive)
    {RangeAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:range_choice">>,
        <<"input">> => YGrad,
        <<"min_inclusive">> => -1.0,
        <<"max_exclusive">> => 1.0,
        <<"when_in_range">> => 100.0,
        <<"when_out_of_range">> => -100.0
    }, Ctx),
    ?assertEqual(100.0, wg_density:eval(RangeAst, 0, -5, 0)),  %% -1.0 inclusive
    ?assertEqual(-100.0, wg_density:eval(RangeAst, 0, 5, 0)),  %%  1.0 exclusive
    ?assertEqual(100.0, wg_density:eval(RangeAst, 0, 0, 0)).

test_interval_select() ->
    Ctx = wg_density:new_compile_ctx(#{}),
    {Ast, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:interval_select">>,
        <<"input">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 40,
            <<"from_value">> => -1.0, <<"to_value">> => 1.0
        },
        <<"thresholds">> => [-0.5, 0.0, 0.5],
        <<"functions">> => [10.0, 20.0, 30.0, 40.0]
    }, Ctx),
    ?assertEqual(10.0, wg_density:eval(Ast, 0, 0, 0)),   %% -1.0 < -0.5
    ?assertEqual(20.0, wg_density:eval(Ast, 0, 10, 0)),  %% -0.5 -> in [-0.5, 0.0)
    ?assertEqual(30.0, wg_density:eval(Ast, 0, 20, 0)),  %%  0.0 -> in [0.0, 0.5)
    ?assertEqual(40.0, wg_density:eval(Ast, 0, 30, 0)),  %%  0.5 -> >= 0.5
    ?assertEqual(40.0, wg_density:eval(Ast, 0, 40, 0)).  %%  1.0 -> >= 0.5

test_invert() ->
    Ctx = wg_density:new_compile_ctx(#{}),
    {Ast, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:invert">>,
        <<"argument">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 0.0, <<"to_value">> => 4.0
        }
    }, Ctx),
    ?assertEqual(0.0, wg_density:eval(Ast, 0, 0, 0)),
    ?assertEqual(0.25, wg_density:eval(Ast, 0, 10, 0)),
    ?assertEqual(0.5, wg_density:eval(Ast, 0, 5, 0)).

test_spline() ->
    Ctx = wg_density:new_compile_ctx(#{}),
    %% Nested spline with linear endpoint extrapolation
    {Ast, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:spline">>,
        <<"spline">> => #{
            <<"coordinate">> => #{
                <<"type">> => <<"minecraft:y_clamped_gradient">>,
                <<"from_y">> => -10, <<"to_y">> => 20,
                <<"from_value">> => -1.0, <<"to_value">> => 2.0
            },
            <<"points">> => [
                #{
                    <<"location">> => 0.0,
                    <<"derivative">> => 2.0,
                    <<"value">> => #{
                        <<"coordinate">> => #{
                            <<"type">> => <<"minecraft:y_clamped_gradient">>,
                            <<"from_y">> => 0, <<"to_y">> => 10,
                            <<"from_value">> => 0.0, <<"to_value">> => 1.0
                        },
                        <<"points">> => [
                            #{<<"location">> => 0.0, <<"value">> => 1.0, <<"derivative">> => 0.0},
                            #{<<"location">> => 1.0, <<"value">> => 3.0, <<"derivative">> => 0.0}
                        ]
                    }
                },
                #{
                    <<"location">> => 1.0,
                    <<"derivative">> => 0.0,
                    <<"value">> => 5.0
                }
            ]
        }
    }, Ctx),
    %% At Y = 0 -> coord = 0.0 -> inner coord = 0.0 -> value = 1.0
    ?assertEqual(1.0, wg_density:eval(Ast, 0, 0, 0)),
    %% At Y = 10 -> coord = 1.0 -> value = 5.0
    ?assertEqual(5.0, wg_density:eval(Ast, 0, 10, 0)),
    %% At Y = -10 -> coord = -1.0 < 0.0 -> inner value at Y=-10 (clamped to 0.0) = 1.0, extrapolates 1.0 + 2.0*(-1.0) = -1.0
    ?assertEqual(-1.0, wg_density:eval(Ast, 0, -10, 0)),
    %% At Y = 20 -> coord = 2.0 > 1.0 -> extrapolates 5.0 + 0.0*(1.0) = 5.0
    ?assertEqual(5.0, wg_density:eval(Ast, 0, 20, 0)),
    %% At Y = 5 -> coord = 0.5 -> midpoint between inner(0.5) and 5.0
    MidVal = wg_density:eval(Ast, 0, 5, 0),
    ?assert(MidVal > 1.0 andalso MidVal < 5.0).

test_noise_nodes() ->
    Params = #worldgen_records:wg_noise_params{
        name = <<"minecraft:test">>,
        first_octave = -4,
        amplitudes = [1.0, 0.5]
    },
    {N, _} = wg_normal_noise:new(wg_random:from_seed(42), Params),
    Ctx = wg_density:new_compile_ctx(#{
        noises => #{<<"minecraft:test">> => N},
        seed => 42
    }),
    {NoiseAst, Ctx1} = wg_density:compile(#{
        <<"type">> => <<"minecraft:noise">>,
        <<"noise">> => <<"minecraft:test">>,
        <<"xz_scale">> => 0.25, <<"y_scale">> => 0.5
    }, Ctx),
    {ShiftAAst, Ctx2} = wg_density:compile(#{
        <<"type">> => <<"minecraft:shift_a">>,
        <<"argument">> => <<"minecraft:test">>
    }, Ctx1),
    {ShiftBAst, Ctx3} = wg_density:compile(#{
        <<"type">> => <<"minecraft:shift_b">>,
        <<"argument">> => <<"minecraft:test">>
    }, Ctx2),
    {ShiftedAst, Ctx4} = wg_density:compile(#{
        <<"type">> => <<"minecraft:shifted_noise">>,
        <<"noise">> => <<"minecraft:test">>,
        <<"shift_x">> => #{<<"type">> => <<"minecraft:shift_a">>, <<"argument">> => <<"minecraft:test">>},
        <<"shift_y">> => 0.0,
        <<"shift_z">> => #{<<"type">> => <<"minecraft:shift_b">>, <<"argument">> => <<"minecraft:test">>},
        <<"xz_scale">> => 0.25, <<"y_scale">> => 0.5
    }, Ctx3),
    {BlendedAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:old_blended_noise">>,
        <<"xz_scale">> => 0.25, <<"y_scale">> => 0.125,
        <<"xz_factor">> => 80.0, <<"y_factor">> => 160.0,
        <<"smear_scale_multiplier">> => 8.0
    }, Ctx4),
    ?assertEqual(wg_normal_noise:sample(N, 2.5, 5.0, -5.0), wg_density:eval(NoiseAst, 10, 10, -20)),
    ?assertEqual(wg_normal_noise:sample(N, 2.5, 0.0, -5.0) * 4.0, wg_density:eval(ShiftAAst, 10, 99, -20)),
    ?assertEqual(wg_normal_noise:sample(N, -5.0, 2.5, 0.0) * 4.0, wg_density:eval(ShiftBAst, 10, 99, -20)),
    ?assert(is_float(wg_density:eval(ShiftedAst, 10, 10, -20))),
    ?assert(is_float(wg_density:eval(BlendedAst, 10, 10, -20))).

test_caches_and_find_top_surface() ->
    Ctx = wg_density:new_compile_ctx(#{}),
    %% flat_cache snaps (X, Z) to quart multiple ((X bsr 2) bsl 2) and sets Y = 0
    {FlatAst, Ctx1} = wg_density:compile(#{
        <<"type">> => <<"minecraft:flat_cache">>,
        <<"argument">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => -10, <<"to_y">> => 10,
            <<"from_value">> => -1.0, <<"to_value">> => 1.0
        }
    }, Ctx),
    %% Because Y is forced to 0 inside flat_cache, result is always 0.0 regardless of Y
    ?assertEqual(0.0, wg_density:eval(FlatAst, 3, 10, 3)),

    %% find_top_surface scans downward by cell_height (4) from floor(upper/cell_h)*cell_h
    %% Density > 0 when Y <= 16 (at Y=20 -> -4 <= 0, at Y=16 -> 0.0 <= 0, at Y=12 -> +4 > 0 -> returns 12.0)
    {TopAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:find_top_surface">>,
        <<"cell_height">> => 4,
        <<"lower_bound">> => -16,
        <<"upper_bound">> => #{
            <<"type">> => <<"minecraft:cache_2d">>,
            <<"argument">> => #{
                <<"type">> => <<"minecraft:add">>,
                <<"argument1">> => 20.0,
                <<"argument2">> => 3.0
            }
        },
        <<"density">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 32,
            <<"from_value">> => 16.0, <<"to_value">> => -16.0
        }
    }, Ctx1),
    %% upper = 23 -> TopY = floor(23/4)*4 = 20. At Y=20 -> -4, Y=16 -> 0, Y=12 -> +4 -> 12.0!
    ?assertEqual(12.0, wg_density:eval(TopAst, 0, 0, 0)),

    %% cache_once clears when {X, Y, Z} changes while cache_2d persists across Y
    {ComboAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:add">>,
        <<"argument1">> => #{
            <<"type">> => <<"minecraft:cache_2d">>,
            <<"argument">> => #{
                <<"type">> => <<"minecraft:y_clamped_gradient">>,
                <<"from_y">> => 0, <<"to_y">> => 10,
                <<"from_value">> => 1.0, <<"to_value">> => 11.0
            }
        },
        <<"argument2">> => #{
            <<"type">> => <<"minecraft:cache_once">>,
            <<"argument">> => #{
                <<"type">> => <<"minecraft:y_clamped_gradient">>,
                <<"from_y">> => 0, <<"to_y">> => 10,
                <<"from_value">> => 0.0, <<"to_value">> => 10.0
            }
        }
    }, Ctx1),
    Cache0 = wg_density:new_cache(),
    {V0, Cache1} = wg_density:eval(ComboAst, 5, 0, 5, Cache0),
    ?assertEqual(1.0, V0),
    %% At Y = 10, cache_2d still returns 1.0 (from (5, 0, 5)), while cache_once recomputes to 10.0
    {V1, _Cache2} = wg_density:eval(ComboAst, 5, 10, 5, Cache1),
    ?assertEqual(11.0, V1).

test_compiler_validation_and_dedup() ->
    CycleReg = #{
        <<"minecraft:a">> => <<"minecraft:b">>,
        <<"minecraft:b">> => <<"minecraft:a">>
    },
    Ctx = wg_density:new_compile_ctx(#{registry => CycleReg}),
    ?assertError({density_function_cycle, <<"minecraft:a">>},
                 wg_density:compile(<<"minecraft:a">>, Ctx)),
    ?assertError({unknown_density_function, <<"minecraft:missing">>},
                 wg_density:compile(<<"minecraft:missing">>, Ctx)),

    %% Cache ID deduplication across identical cache_once subtrees
    Node = #{
        <<"type">> => <<"minecraft:cache_once">>,
        <<"argument">> => #{
            <<"type">> => <<"minecraft:y_clamped_gradient">>,
            <<"from_y">> => 0, <<"to_y">> => 10,
            <<"from_value">> => 1.0, <<"to_value">> => 2.0
        }
    },
    {AddAst, _} = wg_density:compile(#{
        <<"type">> => <<"minecraft:add">>,
        <<"argument1">> => Node,
        <<"argument2">> => Node
    }, Ctx),
    ?assertMatch({add, {cache_once, Id, _}, {cache_once, Id, _}}, AddAst).

%%====================================================================
%% Overworld integration & benchmark tests
%%====================================================================

test_overworld_router_and_sampling() ->
    Reg = wg_density:load_registry("registry/worldgen/density_function"),
    ?assertEqual(35, map_size(Reg)),
    ?assertEqual(0.0, maps:get(<<"minecraft:zero">>, Reg)),

    ok = wg_config:init(#{seed => 12345}),
    SeedCfg = wg_config:seed_config(),
    Router = SeedCfg#worldgen_records:wg_seed_config.noise_router,
    ?assertMatch(#worldgen_records:wg_noise_router{seed = 12345, legacy_random_source = false}, Router),

    %% Check all 15 channels evaluate to finite floats
    Channels = [
        barrier, fluid_level_floodedness, fluid_level_spread, lava,
        temperature, vegetation, continents, erosion, depth, ridges,
        preliminary_surface_level, final_density, vein_toggle, vein_ridged, vein_gap
    ],
    lists:foreach(
        fun(Ch) ->
            V = wg_noise_router:sample_channel(Router, Ch, 16, 64, -32),
            ?assert(is_float(V))
        end,
        Channels
    ),

    %% Terrain sanity: deep underground Y=-64 is solid (>0), sky Y=319 is air (<0)
    ?assert(wg_noise_router:sample_channel(Router, final_density, 0, -64, 0) > 0.0),
    ?assert(wg_noise_router:sample_channel(Router, final_density, 0, 319, 0) < 0.0),
    ?assert(wg_noise_router:sample_channel(Router, final_density, 512, -64, -512) > 0.0),
    ?assert(wg_noise_router:sample_channel(Router, final_density, 512, 319, -512) < 0.0),

    %% Preliminary surface level lies in [-64, 320] and varies across distant columns
    Prelims = [
        wg_noise_router:sample_channel(Router, preliminary_surface_level, X, 0, Z)
        || {X, Z} <- [{0, 0}, {-300, 250}, {800, -400}, {1500, 1500}]
    ],
    ?assert(lists:all(fun(P) -> P >= -64.0 andalso P =< 320.0 end, Prelims)),
    ?assert(length(lists:usort(Prelims)) > 1),

    %% Climate channels vary across distant columns
    C1 = wg_noise_router:sample_climate(Router, 0, 64, 0),
    C2 = wg_noise_router:sample_climate(Router, 2000, 64, -2000),
    ?assertNotEqual(C1, C2).

test_cached_uncached_equivalence() ->
    ok = wg_config:init(#{seed => 999}),
    SeedCfg = wg_config:seed_config(),
    Router = SeedCfg#worldgen_records:wg_seed_config.noise_router,
    FinalAst = Router#worldgen_records:wg_noise_router.final_density,
    PrelimAst = Router#worldgen_records:wg_noise_router.preliminary_surface_level,

    Points = [{0, -64, 0}, {0, 0, 0}, {0, 64, 0}, {4, 64, 4}, {8, 128, 12}],
    {CachedVals, _FinalCache} = lists:mapfoldl(
        fun({X, Y, Z}, CacheAcc) ->
            {VP, C1} = wg_density:eval(PrelimAst, X, 0, Z, CacheAcc),
            {VD, C2} = wg_density:eval(FinalAst, X, Y, Z, C1),
            {{VP, VD}, C2}
        end,
        wg_density:new_cache(),
        Points
    ),
    UncachedVals = [
        {wg_density:eval(PrelimAst, X, 0, Z), wg_density:eval(FinalAst, X, Y, Z)}
        || {X, Y, Z} <- Points
    ],
    lists:foreach(
        fun({{CP, CD}, {UP, UD}}) ->
            ?assert(abs(CP - UP) < 1.0e-12),
            ?assert(abs(CD - UD) < 1.0e-12)
        end,
        lists:zip(CachedVals, UncachedVals)
    ).

test_overworld_performance_budget() ->
    ok = wg_config:init(#{seed => 4242}),
    SeedCfg = wg_config:seed_config(),
    {EvalUs, {Grid, _Aq}} = timer:tc(fun() -> wg_noise_chunk:evaluate_chunk(SeedCfg, 4, -7) end),
    {GenUs, Col} = timer:tc(fun() -> wg_pipeline:generate_chunk(SeedCfg, 4, -7) end),
    EvalMs = EvalUs / 1000.0,
    GenMs = GenUs / 1000.0,
    ?debugFmt("Overworld chunk (4,-7): evaluate_chunk=~.2f ms, generate_chunk=~.2f ms", [EvalMs, GenMs]),
    ?assertEqual(24, map_size(Col#chunk_records:chunk_column.chunk_sections)),
    ?assertEqual(5 * 5 * 49 * 8, byte_size(Grid#worldgen_records:wg_density_grid.final_density)),
    %% Guard against catastrophic regressions while avoiding slow-CI flakiness
    ?assert(EvalMs < 1000.0),
    ?assert(GenMs < 1000.0).
