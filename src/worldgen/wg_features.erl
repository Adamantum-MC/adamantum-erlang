-module(wg_features).
-moduledoc """
Minecraft 26.2 placed & configured feature registry and evaluator (`features` stage).

Loads all 262 `registry/worldgen/placed_feature/*.json` and 226
`registry/worldgen/configured_feature/*.json` definitions into `persistent_term`,
implements all 15 placement modifiers, int/height/blockstate providers, block
predicates, and core Overworld feature generators across the 11 vanilla
decoration steps (`0..10`), plus structure piece placement before vegetation.
""".

-export([
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    placed_feature/1,
    configured_feature/1,
    placed_feature_count/0,
    configured_feature_count/0,
    eval_modifiers/5,
    apply_features/2,
    apply_features/3
]).

-define(PT_KEY, {wg_features, registry}).
-define(DEFAULT_PLACED_DIR, "registry/worldgen/placed_feature").
-define(DEFAULT_CONFIGURED_DIR, "registry/worldgen/configured_feature").
-define(MAX_DECORATION_STEPS, 11).

%%====================================================================
%% Lifecycle & Registry API
%%====================================================================

-doc "Initialize feature registries from default asset directories.".
-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-doc """
Initialize feature registries with optional directory overrides:
`#{placed_feature_dir => Dir, configured_feature_dir => Dir}`.
""".
-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    PlacedDir = resolve_dir(placed_feature_dir, ?DEFAULT_PLACED_DIR, Opts),
    ConfiguredDir = resolve_dir(configured_feature_dir, ?DEFAULT_CONFIGURED_DIR, Opts),
    case persistent_term:get(?PT_KEY, undefined) of
        #{placed_dir := PlacedDir, configured_dir := ConfiguredDir} ->
            ok;
        _ ->
            try
                Placed = load_json_dir(PlacedDir, placed),
                Configured = load_json_dir(ConfiguredDir, configured),
                {BiomeInfoNoise, _} = wg_perlin:new_legacy_octaves(wg_random:legacy_from_seed(2345), [0]),
                persistent_term:put(?PT_KEY, #{
                    placed_dir => PlacedDir,
                    configured_dir => ConfiguredDir,
                    placed => Placed,
                    configured => Configured,
                    biome_info_noise => BiomeInfoNoise
                }),
                ok
            catch
                throw:{invalid_feature_config, Reason} ->
                    {error, Reason}
            end
    end.

-doc "Return `true` when `wg_features` has been initialized.".
-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-doc "Ensure `wg_features` is initialized, loading defaults if needed.".
-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-doc "Look up a placed feature map by identifier (e.g. `<<\"minecraft:trees_plains\">>`).".
-spec placed_feature(binary()) -> map().
placed_feature(Name) when is_binary(Name) ->
    ensure_initialized(),
    #{placed := Map} = persistent_term:get(?PT_KEY),
    case maps:find(Name, Map) of
        {ok, Val} -> Val;
        error -> error({unknown_placed_feature, Name})
    end.

-doc "Look up a configured feature map by identifier (e.g. `<<\"minecraft:oak\">>`).".
-spec configured_feature(binary()) -> map().
configured_feature(Name) when is_binary(Name) ->
    ensure_initialized(),
    #{configured := Map} = persistent_term:get(?PT_KEY),
    case maps:find(Name, Map) of
        {ok, Val} -> Val;
        error -> error({unknown_configured_feature, Name})
    end.

-doc "Return total number of loaded placed features.".
-spec placed_feature_count() -> non_neg_integer().
placed_feature_count() ->
    ensure_initialized(),
    #{placed := Map} = persistent_term:get(?PT_KEY),
    map_size(Map).

-doc "Return total number of loaded configured features.".
-spec configured_feature_count() -> non_neg_integer().
configured_feature_count() ->
    ensure_initialized(),
    #{configured := Map} = persistent_term:get(?PT_KEY),
    map_size(Map).

%%====================================================================
%% Stage Execution API
%%====================================================================

-doc "Run the `features` stage on a single `#proto_chunk{}` (1x1 fallback mode).".
-spec apply_features(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
apply_features(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = features};
apply_features(#worldgen_records:proto_chunk{x = CX, z = CZ} = ProtoChunk, SeedConfig) ->
    UpdatedMap = apply_features({CX, CZ}, #{{CX, CZ} => ProtoChunk}, SeedConfig),
    maps:get({CX, CZ}, UpdatedMap).

-doc """
Run the `features` stage over a 3x3 chunk neighborhood centered at `{CenterX, CenterZ}`.

Places intersecting structures first, then executes all 11 decoration steps
(`0..10`) across the biomes present in the center chunk, allowing trees, ores,
and patches to spill cleanly into neighbor chunks, and advances the center chunk
to `status = features`.
""".
-spec apply_features(
    {integer(), integer()},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}},
    #worldgen_records:wg_seed_config{}
) -> #{{integer(), integer()} => #worldgen_records:proto_chunk{}}.
apply_features(
    Center,
    ProtoMap,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    CenterProto = maps:get(Center, ProtoMap),
    ProtoMap#{Center => CenterProto#worldgen_records:proto_chunk{status = features}};
apply_features(
    {CenterX, CenterZ} = Center,
    ProtoMap,
    #worldgen_records:wg_seed_config{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        min_y = MinY,
        height = Height,
        sea_level = SeaLevel,
        noise_router = NoiseRouter
    } = SeedConfig
) ->
    ensure_initialized(),
    wg_blocks:ensure_initialized(),
    wg_biome_source:ensure_initialized(),
    wg_structures:ensure_initialized(),
    CenterProto0 = maps:get(Center, ProtoMap),
    Reg0 = wg_region:from_proto_chunks(Center, ProtoMap),
    Reg1 = wg_structures:place_chunk_structures(Center, Reg0, CenterProto0, SeedConfig),

    BaseX = CenterX * 16,
    BaseZ = CenterZ * 16,
    PopSeed = population_seed(Seed, BaseX, BaseZ, LegacyRandom),
    CenterBiomes = collect_center_biomes(CenterProto0),
    InfoNoise = case NoiseRouter of
        #worldgen_records:wg_noise_router{temperature = TempAst} -> TempAst;
        _ -> undefined
    end,
    #{placed := PlacedMap, configured := ConfiguredMap} = persistent_term:get(?PT_KEY),
    Ctx = #{
        seed => Seed,
        legacy => LegacyRandom,
        min_y => MinY,
        max_y => MinY + Height,
        height => Height,
        sea_level => SeaLevel,
        base_x => BaseX,
        base_z => BaseZ,
        info_noise => InfoNoise,
        placed_map => PlacedMap,
        configured_map => ConfiguredMap
    },
    RegFinal = run_decoration_steps(
        0, CenterBiomes, PopSeed, Ctx, Reg1
    ),
    OutMap = wg_region:to_proto_chunks(RegFinal),
    OutCenter = maps:get(Center, OutMap),
    OutMap#{Center => OutCenter#worldgen_records:proto_chunk{status = features}}.

-doc "Evaluate a list of placement modifiers starting from `OriginPos`.".
-spec eval_modifiers(
    [map()],
    [{integer(), integer(), integer()}],
    wg_random:rng(),
    wg_region:region(),
    map()
) -> {[{integer(), integer(), integer()}], wg_random:rng()}.
eval_modifiers([], Positions, Rng, _Reg, _Ctx) ->
    {Positions, Rng};
eval_modifiers([Mod | Rest], Positions, Rng0, Reg, Ctx) ->
    {NextPositions, Rng1} = apply_single_modifier(Mod, Positions, Rng0, Reg, Ctx),
    eval_modifiers(Rest, NextPositions, Rng1, Reg, Ctx).

%%====================================================================
%% Decoration Loop
%%====================================================================

collect_center_biomes(#worldgen_records:proto_chunk{biomes = RawBiomes}) ->
    BiomeMap = maps:fold(
        fun
            (_SecIdx, Id, Acc) when is_integer(Id) ->
                Acc#{Id => true};
            (_SecIdx, List, Acc) when is_list(List) ->
                lists:foldl(fun(Id, A) -> A#{Id => true} end, Acc, List)
        end,
        #{},
        RawBiomes
    ),
    lists:sort(maps:keys(BiomeMap)).

run_decoration_steps(Step, _Biomes, _PopSeed, _Ctx, Reg) when Step >= ?MAX_DECORATION_STEPS ->
    Reg;
run_decoration_steps(Step, Biomes, PopSeed, #{placed_map := PlacedMap} = Ctx, Reg0) ->
    FeatureNames = collect_step_features(Step, Biomes),
    {Reg1, _Idx} = lists:foldl(
        fun(FeatName, {RegAcc, FeatIdx}) ->
            case maps:find(FeatName, PlacedMap) of
                error ->
                    {RegAcc, FeatIdx + 1};
                {ok, PlacedDef} ->
                    FeatSeed = decorator_seed(PopSeed, FeatIdx, Step),
                    Rng0 = make_rng(FeatSeed, maps:get(legacy, Ctx, false)),
                    BaseX = maps:get(base_x, Ctx),
                    BaseZ = maps:get(base_z, Ctx),
                    InitY = case FeatName of
                        <<"minecraft:freeze_top_layer">> ->
                            max(maps:get(min_y, Ctx), wg_region:get_height(RegAcc, world_surface_wg, BaseX, BaseZ) - 1);
                        _ ->
                            maps:get(min_y, Ctx)
                    end,
                    BasePos = [{BaseX, InitY, BaseZ}],
                    Ctx1 = Ctx#{current_biome_set => biomes_with_feature(Step, FeatName, Biomes)},
                    {RegNext, _Rng1} = run_placed_def(PlacedDef, BasePos, Rng0, Ctx1, RegAcc),
                    {RegNext, FeatIdx + 1}
            end
        end,
        {Reg0, 0},
        FeatureNames
    ),
    run_decoration_steps(Step + 1, Biomes, PopSeed, Ctx, Reg1).

collect_step_features(Step, Biomes) ->
    {Ordered, _Seen} = lists:foldl(
        fun(BiomeId, {AccList, Seen}) ->
            List = wg_biome_source:biome_features(BiomeId, Step),
            lists:foldl(
                fun(Name, {AL, S}) ->
                    case maps:is_key(Name, S) of
                        true -> {AL, S};
                        false -> {[Name | AL], S#{Name => true}}
                    end
                end,
                {AccList, Seen},
                List
            )
        end,
        {[], #{}},
        Biomes
    ),
    lists:reverse(Ordered).

biomes_with_feature(Step, FeatName, Biomes) ->
    lists:foldl(
        fun(BiomeId, Acc) ->
            case lists:member(FeatName, wg_biome_source:biome_features(BiomeId, Step)) of
                true -> Acc#{BiomeId => true};
                false -> Acc
            end
        end,
        #{},
        Biomes
    ).

run_placed_def(#{<<"feature">> := FeatRef, <<"placement">> := Mods}, BasePositions, Rng0, Ctx, Reg0) ->
    {Positions, Rng1} = eval_modifiers(Mods, BasePositions, Rng0, Reg0, Ctx),
    place_feature_at_positions(FeatRef, Positions, Rng1, Ctx, Reg0);
run_placed_def(FeatRef, BasePositions, Rng0, Ctx, Reg0) when is_binary(FeatRef) ->
    case maps:find(FeatRef, maps:get(placed_map, Ctx, #{})) of
        {ok, PlacedDef} ->
            run_placed_def(PlacedDef, BasePositions, Rng0, Ctx, Reg0);
        error ->
            place_feature_at_positions(FeatRef, BasePositions, Rng0, Ctx, Reg0)
    end;
run_placed_def(_, _BasePositions, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

place_feature_at_positions(_FeatRef, [], Rng, _Ctx, Reg) ->
    {Reg, Rng};
place_feature_at_positions(FeatRef, [Pos | Rest], Rng0, Ctx, Reg0) ->
    {Reg1, Rng1} = place_feature_ref(FeatRef, Pos, Rng0, Ctx, Reg0),
    place_feature_at_positions(FeatRef, Rest, Rng1, Ctx, Reg1).

place_feature_ref(FeatName, Pos, Rng, #{configured_map := ConfMap} = Ctx, Reg) when is_binary(FeatName) ->
    case maps:find(FeatName, ConfMap) of
        {ok, ConfDef} ->
            place_configured(ConfDef, Pos, Rng, Ctx, Reg);
        error ->
            {Reg, Rng}
    end;
place_feature_ref(#{<<"feature">> := _} = InlinePlaced, Pos, Rng, Ctx, Reg) ->
    run_placed_def(InlinePlaced, [Pos], Rng, Ctx, Reg);
place_feature_ref(#{<<"type">> := _} = InlineConfigured, Pos, Rng, Ctx, Reg) ->
    place_configured(InlineConfigured, Pos, Rng, Ctx, Reg);
place_feature_ref(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

%%====================================================================
%% Placement Modifiers
%%====================================================================

apply_single_modifier(_, [], Rng, _Reg, _Ctx) ->
    {[], Rng};
apply_single_modifier(#{<<"type">> := <<"minecraft:count">>, <<"count">> := CountSpec}, Positions, Rng0, _Reg, _Ctx) ->
    lists:foldl(
        fun(Pos, {Acc, R0}) ->
            {Count, R1} = eval_int_provider(CountSpec, R0),
            C = max(0, Count),
            {lists:duplicate(C, Pos) ++ Acc, R1}
        end,
        {[], Rng0},
        lists:reverse(Positions)
    );
apply_single_modifier(#{<<"type">> := <<"minecraft:rarity_filter">>, <<"chance">> := Chance}, Positions, Rng0, _Reg, _Ctx) ->
    {Rev, Rng1} = lists:foldl(
        fun(Pos, {Acc, R0}) ->
            {Roll, R1} = wg_random:next_int(max(1, Chance), R0),
            case Roll of
                0 -> {[Pos | Acc], R1};
                _ -> {Acc, R1}
            end
        end,
        {[], Rng0},
        Positions
    ),
    {lists:reverse(Rev), Rng1};
apply_single_modifier(#{<<"type">> := <<"minecraft:in_square">>}, Positions, Rng0, _Reg, _Ctx) ->
    {Rev, Rng1} = lists:foldl(
        fun({X, Y, Z}, {Acc, R0}) ->
            {DX, R1} = wg_random:next_int(16, R0),
            {DZ, R2} = wg_random:next_int(16, R1),
            {[{X + DX, Y, Z + DZ} | Acc], R2}
        end,
        {[], Rng0},
        Positions
    ),
    {lists:reverse(Rev), Rng1};
apply_single_modifier(#{<<"type">> := <<"minecraft:height_range">>, <<"height">> := HeightProv}, Positions, Rng0, _Reg, Ctx) ->
    MinY = maps:get(min_y, Ctx),
    Height = maps:get(height, Ctx),
    {Rev, Rng1} = lists:foldl(
        fun({X, _Y, Z}, {Acc, R0}) ->
            {NewY, R1} = eval_height_provider(HeightProv, MinY, Height, R0),
            {[{X, NewY, Z} | Acc], R1}
        end,
        {[], Rng0},
        Positions
    ),
    {lists:reverse(Rev), Rng1};
apply_single_modifier(#{<<"type">> := <<"minecraft:heightmap">>, <<"heightmap">> := HmBin}, Positions, Rng0, Reg, _Ctx) ->
    HmType = parse_heightmap_type(HmBin),
    MinY = wg_region:min_y(Reg),
    MaxY = wg_region:max_y(Reg),
    Filtered = lists:filtermap(
        fun({X, _Y, Z}) ->
            HY = wg_region:get_height(Reg, HmType, X, Z),
            if
                HY > MinY andalso HY < MaxY -> {true, {X, HY, Z}};
                true -> false
            end
        end,
        Positions
    ),
    {Filtered, Rng0};
apply_single_modifier(#{<<"type">> := <<"minecraft:biome">>}, Positions, Rng0, Reg, Ctx) ->
    Allowed = maps:get(current_biome_set, Ctx, undefined),
    Filtered = case Allowed of
        undefined ->
            Positions;
        Set when map_size(Set) =:= 0 ->
            Positions;
        Set ->
            lists:filter(
                fun({X, Y, Z}) ->
                    BiomeId = wg_region:get_biome(Reg, X, Y, Z),
                    maps:is_key(BiomeId, Set)
                end,
                Positions
            )
    end,
    {Filtered, Rng0};
apply_single_modifier(#{<<"type">> := <<"minecraft:surface_water_depth_filter">>, <<"max_water_depth">> := MaxDepth}, Positions, Rng0, Reg, _Ctx) ->
    Filtered = lists:filter(
        fun({X, _Y, Z}) ->
            SurfaceY = wg_region:get_height(Reg, world_surface, X, Z),
            FloorY = wg_region:get_height(Reg, ocean_floor, X, Z),
            (SurfaceY - FloorY) =< MaxDepth
        end,
        Positions
    ),
    {Filtered, Rng0};
apply_single_modifier(#{<<"type">> := <<"minecraft:block_predicate_filter">>, <<"predicate">> := Pred}, Positions, Rng0, Reg, _Ctx) ->
    Filtered = lists:filter(
        fun(Pos) -> eval_block_predicate(Pred, Pos, Reg) end,
        Positions
    ),
    {Filtered, Rng0};
apply_single_modifier(
    #{
        <<"type">> := <<"minecraft:environment_scan">>,
        <<"direction_of_search">> := DirBin,
        <<"max_steps">> := MaxSteps,
        <<"target_condition">> := TargetCond
    } = Mod,
    Positions, Rng0, Reg, _Ctx
) ->
    StepY = case DirBin of <<"up">> -> 1; _ -> -1 end,
    AllowCond = maps:get(<<"allowed_search_condition">>, Mod, #{<<"type">> => <<"minecraft:true">>}),
    Filtered = lists:filtermap(
        fun(Pos) ->
            scan_environment(Pos, StepY, MaxSteps, TargetCond, AllowCond, Reg)
        end,
        Positions
    ),
    {Filtered, Rng0};
apply_single_modifier(
    #{
        <<"type">> := <<"minecraft:noise_threshold_count">>,
        <<"noise_level">> := Threshold,
        <<"below_noise">> := BelowCount,
        <<"above_noise">> := AboveCount
    },
    Positions, Rng0, _Reg, _Ctx
) ->
    Expanded = lists:flatmap(
        fun({X, _Y, Z} = Pos) ->
            N = biome_info_noise(X, Z, 0.005),
            Count = if N < Threshold -> BelowCount; true -> AboveCount end,
            lists:duplicate(max(0, Count), Pos)
        end,
        Positions
    ),
    {Expanded, Rng0};
apply_single_modifier(
    #{<<"type">> := <<"minecraft:noise_based_count">>, <<"noise_to_count_ratio">> := Ratio} = Mod,
    Positions, Rng0, _Reg, _Ctx
) ->
    Factor = max(1.0, float(maps:get(<<"noise_factor">>, Mod, 80.0))),
    Offset = float(maps:get(<<"noise_offset">>, Mod, 0.0)),
    Scale = 1.0 / Factor,
    Expanded = lists:flatmap(
        fun({X, _Y, Z} = Pos) ->
            N = biome_info_noise(X, Z, Scale),
            Count = max(0, trunc(math:ceil((N + Offset) * float(Ratio)))),
            lists:duplicate(Count, Pos)
        end,
        Positions
    ),
    {Expanded, Rng0};
apply_single_modifier(
    #{<<"type">> := <<"minecraft:random_offset">>, <<"xz_spread">> := XZSpec, <<"y_spread">> := YSpec},
    Positions, Rng0, _Reg, _Ctx
) ->
    {Rev, Rng1} = lists:foldl(
        fun({X, Y, Z}, {Acc, R0}) ->
            {DX, R1} = eval_int_provider(XZSpec, R0),
            {DY, R2} = eval_int_provider(YSpec, R1),
            {DZ, R3} = eval_int_provider(XZSpec, R2),
            {[{X + DX, Y + DY, Z + DZ} | Acc], R3}
        end,
        {[], Rng0},
        Positions
    ),
    {lists:reverse(Rev), Rng1};
apply_single_modifier(#{<<"type">> := <<"minecraft:count_on_every_layer">>, <<"count">> := CountSpec}, Positions, Rng0, Reg, _Ctx) ->
    MinY = wg_region:min_y(Reg),
    MaxY = wg_region:max_y(Reg),
    {Rev, Rng1} = lists:foldl(
        fun({X0, _Y0, Z0}, {Acc, R0}) ->
            {Count, R1} = eval_int_provider(CountSpec, R0),
            collect_layer_positions(0, max(0, Count), X0, Z0, MinY, MaxY, Reg, Acc, R1)
        end,
        {[], Rng0},
        Positions
    ),
    {lists:reverse(Rev), Rng1};
apply_single_modifier(
    #{<<"type">> := <<"minecraft:surface_relative_threshold_filter">>, <<"heightmap">> := HmBin} = Mod,
    Positions, Rng0, Reg, _Ctx
) ->
    HmType = parse_heightmap_type(HmBin),
    MinOff = maps:get(<<"min_inclusive">>, Mod, -1000000),
    MaxOff = maps:get(<<"max_inclusive">>, Mod, 1000000),
    Filtered = lists:filter(
        fun({X, Y, Z}) ->
            HY = wg_region:get_height(Reg, HmType, X, Z),
            Y >= HY + MinOff andalso Y =< HY + MaxOff
        end,
        Positions
    ),
    {Filtered, Rng0};
apply_single_modifier(#{<<"type">> := <<"minecraft:fixed_placement">>, <<"positions">> := FixedList}, _Positions, Rng0, _Reg, _Ctx) ->
    Out = [{X, Y, Z} || [X, Y, Z] <- FixedList],
    {Out, Rng0};
apply_single_modifier(_, Positions, Rng, _Reg, _Ctx) ->
    {Positions, Rng}.

collect_layer_positions(I, Count, _X0, _Z0, _MinY, _MaxY, _Reg, Acc, Rng) when I >= Count ->
    {Acc, Rng};
collect_layer_positions(I, Count, X0, Z0, MinY, MaxY, Reg, Acc, Rng0) ->
    {DX, R1} = wg_random:next_int(16, Rng0),
    {DZ, R2} = wg_random:next_int(16, R1),
    WX = (X0 band (bnot 15)) + DX,
    WZ = (Z0 band (bnot 15)) + DZ,
    Found = find_layer_y(MaxY - 2, MinY + 1, WX, WZ, 0, I, Reg),
    Acc1 = case Found of
        none -> Acc;
        Y -> [{WX, Y, WZ} | Acc]
    end,
    collect_layer_positions(I + 1, Count, X0, Z0, MinY, MaxY, Reg, Acc1, R2).

find_layer_y(Y, MinY, _WX, _WZ, _LayerIdx, _TargetLayer, _Reg) when Y < MinY ->
    none;
find_layer_y(Y, MinY, WX, WZ, LayerIdx, TargetLayer, Reg) ->
    Cur = wg_region:get_block(Reg, WX, Y, WZ),
    Below = wg_region:get_block(Reg, WX, Y - 1, WZ),
    case wg_blocks:is_air(Cur) andalso wg_blocks:is_solid(Below) of
        true when LayerIdx =:= TargetLayer ->
            Y;
        true ->
            find_layer_y(Y - 1, MinY, WX, WZ, LayerIdx + 1, TargetLayer, Reg);
        false ->
            find_layer_y(Y - 1, MinY, WX, WZ, LayerIdx, TargetLayer, Reg)
    end.

scan_environment({X, Y, Z}, StepY, MaxSteps, TargetCond, AllowCond, Reg) ->
    scan_env_loop(0, MaxSteps, X, Y, Z, StepY, TargetCond, AllowCond, Reg).

scan_env_loop(Step, MaxSteps, _X, _Y, _Z, _StepY, _TargetCond, _AllowCond, _Reg) when Step > MaxSteps ->
    false;
scan_env_loop(Step, MaxSteps, X, Y, Z, StepY, TargetCond, AllowCond, Reg) ->
    case wg_region:in_bounds(Reg, X, Y, Z) of
        false ->
            false;
        true ->
            case eval_block_predicate(TargetCond, {X, Y, Z}, Reg) of
                true ->
                    {true, {X, Y, Z}};
                false ->
                    case eval_block_predicate(AllowCond, {X, Y, Z}, Reg) of
                        true ->
                            scan_env_loop(Step + 1, MaxSteps, X, Y + StepY, Z, StepY, TargetCond, AllowCond, Reg);
                        false ->
                            false
                    end
            end
    end.

parse_heightmap_type(<<"WORLD_SURFACE_WG">>) -> world_surface_wg;
parse_heightmap_type(<<"WORLD_SURFACE">>) -> world_surface;
parse_heightmap_type(<<"OCEAN_FLOOR_WG">>) -> ocean_floor_wg;
parse_heightmap_type(<<"OCEAN_FLOOR">>) -> ocean_floor;
parse_heightmap_type(<<"MOTION_BLOCKING">>) -> motion_blocking;
parse_heightmap_type(<<"MOTION_BLOCKING_NO_LEAVES">>) -> motion_blocking_no_leaves;
parse_heightmap_type(_) -> world_surface_wg.

biome_info_noise(X, Z, Scale) ->
    case persistent_term:get(?PT_KEY, undefined) of
        #{biome_info_noise := Noise} ->
            wg_perlin:sample(Noise, float(X) * float(Scale), 0.0, float(Z) * float(Scale));
        _ ->
            H = ((X * 73856093) bxor (Z * 19349663)) band 16#FFFF,
            (float(H) / 32768.0) - 1.0
    end.

%%====================================================================
%% Block Predicates & Rule Tests
%%====================================================================

eval_block_predicate(Pred, {X, Y, Z}, Reg) ->
    Pos = case maps:get(<<"offset">>, Pred, undefined) of
        [OX, OY, OZ] -> {X + OX, Y + OY, Z + OZ};
        _ -> {X, Y, Z}
    end,
    eval_pred_at(Pred, Pos, Reg).

eval_pred_at(#{<<"type">> := <<"minecraft:true">>}, _Pos, _Reg) ->
    true;
eval_pred_at(#{<<"type">> := <<"minecraft:not">>, <<"predicate">> := Sub}, Pos, Reg) ->
    not eval_block_predicate(Sub, Pos, Reg);
eval_pred_at(#{<<"type">> := <<"minecraft:all_of">>, <<"predicates">> := List}, Pos, Reg) ->
    lists:all(fun(P) -> eval_block_predicate(P, Pos, Reg) end, List);
eval_pred_at(#{<<"type">> := <<"minecraft:any_of">>, <<"predicates">> := List}, Pos, Reg) ->
    lists:any(fun(P) -> eval_block_predicate(P, Pos, Reg) end, List);
eval_pred_at(#{<<"type">> := <<"minecraft:matching_blocks">>, <<"blocks">> := Blocks}, {X, Y, Z}, Reg) ->
    Id = wg_region:get_block(Reg, X, Y, Z),
    NameBin = atom_to_binary(wg_blocks:block_name(Id), utf8),
    case Blocks of
        B when is_binary(B) -> NameBin =:= B;
        L when is_list(L) -> lists:member(NameBin, L);
        _ -> false
    end;
eval_pred_at(#{<<"type">> := <<"minecraft:matching_block_tag">>, <<"tag">> := Tag}, {X, Y, Z}, Reg) ->
    Id = wg_region:get_block(Reg, X, Y, Z),
    wg_blocks:is_in_tag(Id, Tag);
eval_pred_at(#{<<"type">> := <<"minecraft:matching_fluids">>, <<"fluids">> := Fluids}, {X, Y, Z}, Reg) ->
    Id = wg_region:get_block(Reg, X, Y, Z),
    NameBin = atom_to_binary(wg_blocks:block_name(Id), utf8),
    Match = case Fluids of
        F when is_binary(F) -> NameBin =:= F;
        L when is_list(L) -> lists:member(NameBin, L);
        _ -> false
    end,
    Match orelse (wg_blocks:is_water(Id) andalso (Fluids =:= <<"minecraft:water">> orelse (is_list(Fluids) andalso lists:member(<<"minecraft:water">>, Fluids))));
eval_pred_at(#{<<"type">> := <<"minecraft:solid">>}, {X, Y, Z}, Reg) ->
    wg_blocks:is_solid(wg_region:get_block(Reg, X, Y, Z));
eval_pred_at(#{<<"type">> := <<"minecraft:replaceable">>}, {X, Y, Z}, Reg) ->
    wg_blocks:is_replaceable(wg_region:get_block(Reg, X, Y, Z));
eval_pred_at(#{<<"type">> := <<"minecraft:has_sturdy_face">>}, {X, Y, Z}, Reg) ->
    wg_blocks:is_solid(wg_region:get_block(Reg, X, Y, Z));
eval_pred_at(#{<<"type">> := <<"minecraft:inside_world_bounds">>}, {X, Y, Z}, Reg) ->
    wg_region:in_bounds(Reg, X, Y, Z);
eval_pred_at(#{<<"type">> := <<"minecraft:would_survive">>, <<"state">> := StateMap}, {X, Y, Z}, Reg) ->
    BlockId = resolve_state(StateMap),
    Cur = wg_region:get_block(Reg, X, Y, Z),
    Name = wg_blocks:block_name(BlockId),
    MediumOk = case is_aquatic_plant(Name) of
        true -> wg_blocks:is_water(Cur);
        false ->
            (Name =:= 'minecraft:mangrove_propagule' orelse Name =:= 'minecraft:small_dripleaf' orelse Name =:= 'minecraft:big_dripleaf')
            orelse (not wg_blocks:is_fluid(Cur))
    end,
    MediumOk andalso can_survive(BlockId, X, Y, Z, Reg);
eval_pred_at(#{<<"type">> := <<"minecraft:unobstructed">>}, {X, Y, Z}, Reg) ->
    wg_blocks:is_air(wg_region:get_block(Reg, X, Y, Z));
eval_pred_at(_, _Pos, _Reg) ->
    true.

eval_rule_test(#{<<"predicate_type">> := <<"minecraft:always_true">>}, _BlockId, Rng) ->
    {true, Rng};
eval_rule_test(#{<<"predicate_type">> := <<"minecraft:block_match">>, <<"block">> := BlockName}, BlockId, Rng) ->
    {atom_to_binary(wg_blocks:block_name(BlockId), utf8) =:= BlockName, Rng};
eval_rule_test(#{<<"predicate_type">> := <<"minecraft:blockstate_match">>, <<"block_state">> := StateMap}, BlockId, Rng) ->
    {resolve_state(StateMap) =:= BlockId, Rng};
eval_rule_test(#{<<"predicate_type">> := <<"minecraft:tag_match">>, <<"tag">> := Tag}, BlockId, Rng) ->
    {wg_blocks:is_in_tag(BlockId, Tag), Rng};
eval_rule_test(#{<<"predicate_type">> := <<"minecraft:random_block_match">>, <<"block">> := BlockName, <<"probability">> := Prob}, BlockId, Rng0) ->
    case atom_to_binary(wg_blocks:block_name(BlockId), utf8) =:= BlockName of
        false -> {false, Rng0};
        true ->
            {F, Rng1} = wg_random:next_float(Rng0),
            {F < Prob, Rng1}
    end;
eval_rule_test(#{<<"predicate_type">> := <<"minecraft:random_blockstate_match">>, <<"block_state">> := StateMap, <<"probability">> := Prob}, BlockId, Rng0) ->
    case resolve_state(StateMap) =:= BlockId of
        false -> {false, Rng0};
        true ->
            {F, Rng1} = wg_random:next_float(Rng0),
            {F < Prob, Rng1}
    end;
eval_rule_test(_, _BlockId, Rng) ->
    {false, Rng}.

%%====================================================================
%% Providers (Int, Height, BlockState)
%%====================================================================

eval_int_provider(N, Rng) when is_integer(N) ->
    {N, Rng};
eval_int_provider(#{<<"type">> := <<"minecraft:constant">>, <<"value">> := V}, Rng) ->
    {V, Rng};
eval_int_provider(#{<<"type">> := <<"minecraft:uniform">>, <<"min_inclusive">> := Min, <<"max_inclusive">> := Max}, Rng0) ->
    Span = max(1, Max - Min + 1),
    {Off, Rng1} = wg_random:next_int(Span, Rng0),
    {Min + Off, Rng1};
eval_int_provider(#{<<"type">> := <<"minecraft:biased_to_bottom">>, <<"min_inclusive">> := Min, <<"max_inclusive">> := Max}, Rng0) ->
    Span = max(1, Max - Min + 1),
    {A, Rng1} = wg_random:next_int(Span, Rng0),
    {B, Rng2} = wg_random:next_int(max(1, A + 1), Rng1),
    {Min + B, Rng2};
eval_int_provider(#{<<"type">> := <<"minecraft:clamped">>, <<"min_inclusive">> := Min, <<"max_inclusive">> := Max, <<"source">> := Src}, Rng0) ->
    {V, Rng1} = eval_int_provider(Src, Rng0),
    {max(Min, min(Max, V)), Rng1};
eval_int_provider(#{<<"type">> := <<"minecraft:clamped_normal">>, <<"mean">> := Mean, <<"deviation">> := Dev, <<"min_inclusive">> := Min, <<"max_inclusive">> := Max}, Rng0) ->
    {U1, Rng1} = wg_random:next_double(Rng0),
    {U2, Rng2} = wg_random:next_double(Rng1),
    Z = math:sqrt(-2.0 * math:log(max(1.0e-12, U1))) * math:cos(6.283185307179586 * U2),
    Val = round(float(Mean) + Z * float(Dev)),
    {max(Min, min(Max, Val)), Rng2};
eval_int_provider(#{<<"type">> := <<"minecraft:trapezoid">>, <<"min">> := Min, <<"max">> := Max, <<"plateau">> := Plateau}, Rng0) ->
    Range = max(0, Max - Min),
    Half = max(0, (Range - Plateau) div 2),
    A = max(1, Range - Half + 1),
    B = max(1, Half + 1),
    {V1, Rng1} = wg_random:next_int(A, Rng0),
    {V2, Rng2} = wg_random:next_int(B, Rng1),
    {Min + V1 + V2, Rng2};
eval_int_provider(#{<<"type">> := <<"minecraft:weighted_list">>, <<"distribution">> := Dist}, Rng0) ->
    Total = lists:sum([maps:get(<<"weight">>, E, 1) || E <- Dist]),
    if
        Total =< 0 -> {0, Rng0};
        true ->
            {Pick, Rng1} = wg_random:next_int(Total, Rng0),
            Spec = pick_weighted(Dist, Pick),
            eval_int_provider(Spec, Rng1)
    end;
eval_int_provider(#{<<"value">> := V}, Rng) ->
    eval_int_provider(V, Rng);
eval_int_provider(_, Rng) ->
    {0, Rng}.

pick_weighted([#{<<"data">> := Data, <<"weight">> := W} | Rest], Rem) ->
    if
        Rem < W orelse Rest =:= [] -> Data;
        true -> pick_weighted(Rest, Rem - W)
    end;
pick_weighted([#{<<"data">> := Data} | _], _Rem) ->
    Data;
pick_weighted([], _) ->
    0.

eval_height_provider(#{<<"type">> := <<"minecraft:constant">>, <<"value">> := Anchor}, MinY, Height, Rng) ->
    {resolve_anchor(Anchor, MinY, Height), Rng};
eval_height_provider(#{<<"type">> := <<"minecraft:uniform">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA}, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Span = max(1, MaxVal - MinVal + 1),
    {Off, Rng1} = wg_random:next_int(Span, Rng0),
    {MinVal + Off, Rng1};
eval_height_provider(#{<<"type">> := <<"minecraft:trapezoid">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA} = Spec, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Plateau = maps:get(<<"plateau">>, Spec, 0),
    if
        MaxVal =< MinVal ->
            {MinVal, Rng0};
        true ->
            Range = MaxVal - MinVal,
            PlateauClamped = min(Range, Plateau),
            Span = (Range - PlateauClamped) div 2,
            {A, Rng1} = wg_random:next_int(max(1, Range - Span + 1), Rng0),
            {B, Rng2} = wg_random:next_int(max(1, Span + 1), Rng1),
            {MinVal + A + B, Rng2}
    end;
eval_height_provider(#{<<"type">> := <<"minecraft:biased_to_bottom">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA} = Spec, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Inner = maps:get(<<"inner">>, Spec, 1),
    Span = max(1, (MaxVal - MinVal - Inner + 1)),
    {A, Rng1} = wg_random:next_int(Span, Rng0),
    {B, Rng2} = wg_random:next_int(max(1, A + 1), Rng1),
    {MinVal + B, Rng2};
eval_height_provider(#{<<"type">> := <<"minecraft:very_biased_to_bottom">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA} = Spec, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Inner = maps:get(<<"inner">>, Spec, 1),
    Span = max(1, (MaxVal - MinVal - Inner + 1)),
    {A, Rng1} = wg_random:next_int(Span, Rng0),
    {B, Rng2} = wg_random:next_int(max(1, A + 1), Rng1),
    {C, Rng3} = wg_random:next_int(max(1, B + 1), Rng2),
    {MinVal + C, Rng3};
eval_height_provider(#{<<"type">> := <<"minecraft:weighted_list">>, <<"distribution">> := Dist}, MinY, Height, Rng0) ->
    Total = lists:sum([maps:get(<<"weight">>, E, 1) || E <- Dist]),
    if
        Total =< 0 -> {MinY, Rng0};
        true ->
            {Pick, Rng1} = wg_random:next_int(Total, Rng0),
            Spec = pick_weighted(Dist, Pick),
            eval_height_provider(Spec, MinY, Height, Rng1)
    end;
eval_height_provider(Anchor, MinY, Height, Rng) when is_map(Anchor) ->
    {resolve_anchor(Anchor, MinY, Height), Rng};
eval_height_provider(_, MinY, _Height, Rng) ->
    {MinY, Rng}.

resolve_anchor(#{<<"absolute">> := Y}, _MinY, _Height) -> Y;
resolve_anchor(#{<<"above_bottom">> := Off}, MinY, _Height) -> MinY + Off;
resolve_anchor(#{<<"below_top">> := Off}, MinY, Height) -> MinY + Height - 1 - Off;
resolve_anchor(Y, _MinY, _Height) when is_integer(Y) -> Y;
resolve_anchor(_, MinY, _Height) -> MinY.

eval_state_provider(#{<<"type">> := <<"minecraft:simple_state_provider">>, <<"state">> := StateMap}, _Pos, Rng, _Reg) ->
    {resolve_state(StateMap), Rng};
eval_state_provider(#{<<"type">> := <<"minecraft:weighted_state_provider">>, <<"entries">> := Entries}, _Pos, Rng0, _Reg) ->
    Total = lists:sum([maps:get(<<"weight">>, E, 1) || E <- Entries]),
    if
        Total =< 0 -> {wg_blocks:air(), Rng0};
        true ->
            {Pick, Rng1} = wg_random:next_int(Total, Rng0),
            StateMap = pick_weighted(Entries, Pick),
            {resolve_state(StateMap), Rng1}
    end;
eval_state_provider(#{<<"type">> := <<"minecraft:noise_threshold_provider">>, <<"threshold">> := Threshold, <<"high_chance">> := HighChance, <<"default_state">> := Def, <<"low_states">> := LowStates, <<"high_states">> := HighStates} = Prov, {X, _Y, Z}, Rng0, _Reg) ->
    Scale = float(maps:get(<<"scale">>, Prov, 0.005)),
    N = biome_info_noise(X, Z, Scale),
    if
        N < Threshold andalso LowStates =/= [] ->
            {Idx, Rng1} = wg_random:next_int(length(LowStates), Rng0),
            {resolve_state(lists:nth(Idx + 1, LowStates)), Rng1};
        true ->
            {F, Rng1} = wg_random:next_float(Rng0),
            if
                F < HighChance andalso HighStates =/= [] ->
                    {Idx, Rng2} = wg_random:next_int(length(HighStates), Rng1),
                    {resolve_state(lists:nth(Idx + 1, HighStates)), Rng2};
                true ->
                    {resolve_state(Def), Rng1}
            end
    end;
eval_state_provider(#{<<"type">> := <<"minecraft:noise_provider">>, <<"states">> := States} = Prov, {X, _Y, Z}, Rng, _Reg) when States =/= [] ->
    Scale = float(maps:get(<<"scale">>, Prov, 0.005)),
    N = max(0.0, min(0.999999, (biome_info_noise(X, Z, Scale) + 1.0) * 0.5)),
    Idx = trunc(N * float(length(States))),
    {resolve_state(lists:nth(Idx + 1, States)), Rng};
eval_state_provider(#{<<"type">> := <<"minecraft:dual_noise_provider">>, <<"states">> := States} = Prov, {X, _Y, Z}, Rng, _Reg) when States =/= [] ->
    Scale = float(maps:get(<<"scale">>, Prov, 0.005)),
    N = max(0.0, min(0.999999, (biome_info_noise(X, Z, Scale) + 1.0) * 0.5)),
    Idx = trunc(N * float(length(States))),
    {resolve_state(lists:nth(Idx + 1, States)), Rng};
eval_state_provider(#{<<"type">> := <<"minecraft:rotated_block_provider">>, <<"state">> := StateMap}, _Pos, Rng, _Reg) ->
    {resolve_state(StateMap), Rng};
eval_state_provider(#{<<"type">> := <<"minecraft:randomized_int_state_provider">>, <<"source">> := Src, <<"property">> := Prop, <<"values">> := IntProv}, Pos, Rng0, Reg) ->
    {BaseId, Rng1} = eval_state_provider(Src, Pos, Rng0, Reg),
    {Val, Rng2} = eval_int_provider(IntProv, Rng1),
    Name = wg_blocks:block_name(BaseId),
    Props = (wg_blocks:properties(BaseId))#{Prop => integer_to_binary(Val)},
    case wg_blocks:resolve_state_id(Name, Props) of
        {ok, NewId} -> {NewId, Rng2};
        _ -> {BaseId, Rng2}
    end;
eval_state_provider(#{<<"type">> := <<"minecraft:rule_based_state_provider">>, <<"rules">> := Rules} = Prov, Pos, Rng0, Reg) ->
    case eval_state_rules(Rules, Pos, Rng0, Reg) of
        {ok, StateId, Rng1} ->
            {StateId, Rng1};
        none ->
            case maps:find(<<"fallback">>, Prov) of
                {ok, Fallback} -> eval_state_provider(Fallback, Pos, Rng0, Reg);
                error -> {undefined, Rng0}
            end
    end;
eval_state_provider(#{<<"Name">> := _} = StateMap, _Pos, Rng, _Reg) ->
    {resolve_state(StateMap), Rng};
eval_state_provider(_, _Pos, Rng, _Reg) ->
    {wg_blocks:air(), Rng}.

eval_state_rules([], _Pos, _Rng, _Reg) ->
    none;
eval_state_rules([#{<<"if_true">> := Pred, <<"then">> := ThenProv} | Rest], Pos, Rng0, Reg) ->
    case eval_block_predicate(Pred, Pos, Reg) of
        true ->
            {Id, Rng1} = eval_state_provider(ThenProv, Pos, Rng0, Reg),
            {ok, Id, Rng1};
        false ->
            eval_state_rules(Rest, Pos, Rng0, Reg)
    end;
eval_state_rules([_ | Rest], Pos, Rng, Reg) ->
    eval_state_rules(Rest, Pos, Rng, Reg).

resolve_state(#{<<"Name">> := Name} = StateMap) ->
    Props = maps:get(<<"Properties">>, StateMap, #{}),
    case wg_blocks:resolve_state_id(Name, Props) of
        {ok, Id} -> Id;
        {error, _} ->
            case wg_blocks:resolve_state_id(Name, #{}) of
                {ok, Id2} -> Id2;
                {error, _} -> wg_blocks:air()
            end
    end;
resolve_state(_) ->
    wg_blocks:air().

%%====================================================================
%% Configured Feature Placement
%%====================================================================

place_configured(#{<<"type">> := <<"minecraft:ore">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_ore(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:scattered_ore">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_scattered_ore(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:tree">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_tree(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:simple_block">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_simple_block(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:random_selector">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_random_selector(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:simple_random_selector">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_simple_random_selector(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:random_boolean_selector">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_random_boolean_selector(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:weighted_random_selector">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_weighted_random_selector(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:sequence">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_sequence(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:spring_feature">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_spring(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:lake">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_lake(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:disk">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_disk(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:speleothem_cluster">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_speleothem_cluster(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:dripstone_cluster">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_speleothem_cluster(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:large_dripstone">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_large_dripstone(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:freeze_top_layer">>}, Pos, Rng, Ctx, Reg) ->
    place_freeze_top_layer(Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:seagrass">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_seagrass(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:kelp">>}, Pos, Rng, _Ctx, Reg) ->
    place_kelp(Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:vegetation_patch">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_vegetation_patch(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:waterlogged_vegetation_patch">>, <<"config">> := Cfg}, Pos, Rng, Ctx, Reg) ->
    place_vegetation_patch(Cfg, Pos, Rng, Ctx, Reg);
place_configured(#{<<"type">> := <<"minecraft:block_column">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_block_column(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:block_pile">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_block_pile(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:block_blob">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_block_blob(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:huge_brown_mushroom">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_huge_mushroom(Cfg, brown, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:huge_red_mushroom">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_huge_mushroom(Cfg, red, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:vines">>}, Pos, Rng, _Ctx, Reg) ->
    place_vines(Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:multiface_growth">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_multiface_growth(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:underwater_magma">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_underwater_magma(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:desert_well">>}, Pos, Rng, _Ctx, Reg) ->
    place_desert_well(Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:fallen_tree">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_fallen_tree(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:bamboo">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_bamboo(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:sea_pickle">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_sea_pickle(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:iceberg">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_iceberg(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:blue_ice">>}, Pos, Rng, _Ctx, Reg) ->
    place_blue_ice(Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:geode">>, <<"config">> := Cfg}, Pos, Rng, _Ctx, Reg) ->
    place_geode(Cfg, Pos, Rng, Reg);
place_configured(#{<<"type">> := <<"minecraft:monster_room">>}, Pos, Rng, _Ctx, Reg) ->
    place_monster_room(Pos, Rng, Reg);
place_configured(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

%%--------------------------------------------------------------------
%% Ore & Scattered Ore
%%--------------------------------------------------------------------

place_ore(#{<<"size">> := Size, <<"targets">> := Targets} = Cfg, {X, Y, Z}, Rng0, Reg0) ->
    DiscardChance = float(maps:get(<<"discard_chance_on_air_exposure">>, Cfg, 0.0)),
    {AngleF, Rng1} = wg_random:next_float(Rng0),
    Angle = AngleF * math:pi(),
    Horiz = float(Size) / 8.0,
    Cos = math:cos(Angle),
    Sin = math:sin(Angle),
    X0 = float(X) + Sin * Horiz,
    X1 = float(X) - Sin * Horiz,
    Z0 = float(Z) + Cos * Horiz,
    Z1 = float(Z) - Cos * Horiz,
    {DY0, Rng2} = wg_random:next_int(3, Rng1),
    {DY1, Rng3} = wg_random:next_int(3, Rng2),
    Y0 = float(Y + DY0 - 2),
    Y1 = float(Y + DY1 - 2),
    ore_vein_steps(0, Size, X0, X1, Y0, Y1, Z0, Z1, Size, Targets, DiscardChance, Rng3, Reg0);
place_ore(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

ore_vein_steps(Step, Size, _X0, _X1, _Y0, _Y1, _Z0, _Z1, _Size, _Targets, _Discard, Rng, Reg) when Step >= Size ->
    {Reg, Rng};
ore_vein_steps(Step, Size, X0, X1, Y0, Y1, Z0, Z1, TotalSize, Targets, Discard, Rng0, Reg0) ->
    T = float(Step) / float(max(1, TotalSize)),
    CX = X0 + (X1 - X0) * T,
    CY = Y0 + (Y1 - Y0) * T,
    CZ = Z0 + (Z1 - Z0) * T,
    {RSample, Rng1} = wg_random:next_double(Rng0),
    RadiusBase = RSample * float(TotalSize) / 16.0,
    Radius = ((math:sin(math:pi() * T) + 1.0) * RadiusBase + 1.0) * 0.5,
    MinX = trunc(math:floor(CX - Radius)),
    MaxX = trunc(math:floor(CX + Radius)),
    MinY = max(wg_region:min_y(Reg0) + 1, trunc(math:floor(CY - Radius))),
    MaxY = min(wg_region:max_y(Reg0) - 1, trunc(math:floor(CY + Radius))),
    MinZ = trunc(math:floor(CZ - Radius)),
    MaxZ = trunc(math:floor(CZ + Radius)),
    {Reg1, Rng2} = ore_sphere(MinX, MaxX, MinY, MaxY, MinZ, MaxZ, CX, CY, CZ, max(0.5, Radius), Targets, Discard, Rng1, Reg0),
    ore_vein_steps(Step + 1, Size, X0, X1, Y0, Y1, Z0, Z1, TotalSize, Targets, Discard, Rng2, Reg1).

ore_sphere(WX, MaxX, _MinY, _MaxY, _MinZ, _MaxZ, _CX, _CY, _CZ, _R, _Targets, _Discard, Rng, Reg) when WX > MaxX ->
    {Reg, Rng};
ore_sphere(WX, MaxX, MinY, MaxY, MinZ, MaxZ, CX, CY, CZ, R, Targets, Discard, Rng0, Reg0) ->
    DX = (float(WX) + 0.5 - CX) / R,
    {Reg1, Rng1} = if
        DX * DX >= 1.0 ->
            {Reg0, Rng0};
        true ->
            ore_sphere_y(MinY, MaxY, MinZ, MaxZ, WX, DX * DX, CY, CZ, R, Targets, Discard, Rng0, Reg0)
    end,
    ore_sphere(WX + 1, MaxX, MinY, MaxY, MinZ, MaxZ, CX, CY, CZ, R, Targets, Discard, Rng1, Reg1).

ore_sphere_y(WY, MaxY, _MinZ, _MaxZ, _WX, _DX2, _CY, _CZ, _R, _Targets, _Discard, Rng, Reg) when WY > MaxY ->
    {Reg, Rng};
ore_sphere_y(WY, MaxY, MinZ, MaxZ, WX, DX2, CY, CZ, R, Targets, Discard, Rng0, Reg0) ->
    DY = (float(WY) + 0.5 - CY) / R,
    DXY2 = DX2 + DY * DY,
    {Reg1, Rng1} = if
        DXY2 >= 1.0 ->
            {Reg0, Rng0};
        true ->
            ore_sphere_z(MinZ, MaxZ, WX, WY, DXY2, CZ, R, Targets, Discard, Rng0, Reg0)
    end,
    ore_sphere_y(WY + 1, MaxY, MinZ, MaxZ, WX, DX2, CY, CZ, R, Targets, Discard, Rng1, Reg1).

ore_sphere_z(WZ, MaxZ, _WX, _WY, _DXY2, _CZ, _R, _Targets, _Discard, Rng, Reg) when WZ > MaxZ ->
    {Reg, Rng};
ore_sphere_z(WZ, MaxZ, WX, WY, DXY2, CZ, R, Targets, Discard, Rng0, Reg0) ->
    DZ = (float(WZ) + 0.5 - CZ) / R,
    {Reg1, Rng1} = if
        DXY2 + DZ * DZ < 1.0 ->
            try_place_ore_target(WX, WY, WZ, Targets, Discard, Rng0, Reg0);
        true ->
            {Reg0, Rng0}
    end,
    ore_sphere_z(WZ + 1, MaxZ, WX, WY, DXY2, CZ, R, Targets, Discard, Rng1, Reg1).

place_scattered_ore(#{<<"size">> := Size, <<"targets">> := Targets} = Cfg, {X, Y, Z}, Rng0, Reg0) ->
    Discard = float(maps:get(<<"discard_chance_on_air_exposure">>, Cfg, 0.0)),
    {Count, Rng1} = wg_random:next_int(max(1, Size + 1), Rng0),
    lists:foldl(
        fun(I, {RegAcc, R0}) ->
            Reach = min(I, 7),
            {DX, R1} = offset_triangular(Reach, R0),
            {DY, R2} = offset_triangular(Reach, R1),
            {DZ, R3} = offset_triangular(Reach, R2),
            try_place_ore_target(X + DX, Y + DY, Z + DZ, Targets, Discard, R3, RegAcc)
        end,
        {Reg0, Rng1},
        lists:seq(0, Count - 1)
    );
place_scattered_ore(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

offset_triangular(0, Rng) -> {0, Rng};
offset_triangular(Reach, Rng0) ->
    {F1, R1} = wg_random:next_float(Rng0),
    {F2, R2} = wg_random:next_float(R1),
    {round((F1 - F2) * float(Reach)), R2}.

try_place_ore_target(WX, WY, WZ, Targets, Discard, Rng0, Reg0) ->
    case wg_region:in_bounds(Reg0, WX, WY, WZ) of
        false ->
            {Reg0, Rng0};
        true ->
            OldId = wg_region:get_block(Reg0, WX, WY, WZ),
            match_ore_targets(Targets, WX, WY, WZ, OldId, Discard, Rng0, Reg0)
    end.

match_ore_targets([], _WX, _WY, _WZ, _OldId, _Discard, Rng, Reg) ->
    {Reg, Rng};
match_ore_targets([#{<<"target">> := RuleTest, <<"state">> := StateMap} | Rest], WX, WY, WZ, OldId, Discard, Rng0, Reg0) ->
    {Matched, Rng1} = eval_rule_test(RuleTest, OldId, Rng0),
    case Matched of
        false ->
            match_ore_targets(Rest, WX, WY, WZ, OldId, Discard, Rng1, Reg0);
        true ->
            {ShouldSkip, Rng2} = case Discard > 0.0 andalso is_air_exposed(WX, WY, WZ, Reg0) of
                true when Discard >= 1.0 ->
                    {true, Rng1};
                true ->
                    {F, R2} = wg_random:next_float(Rng1),
                    {F < Discard, R2};
                false ->
                    {false, Rng1}
            end,
            case ShouldSkip of
                true -> {Reg0, Rng2};
                false -> {wg_region:set_block(Reg0, WX, WY, WZ, resolve_state(StateMap)), Rng2}
            end
    end.

is_air_exposed(X, Y, Z, Reg) ->
    wg_blocks:is_air(wg_region:get_block(Reg, X + 1, Y, Z)) orelse
    wg_blocks:is_air(wg_region:get_block(Reg, X - 1, Y, Z)) orelse
    wg_blocks:is_air(wg_region:get_block(Reg, X, Y + 1, Z)) orelse
    wg_blocks:is_air(wg_region:get_block(Reg, X, Y - 1, Z)) orelse
    wg_blocks:is_air(wg_region:get_block(Reg, X, Y, Z + 1)) orelse
    wg_blocks:is_air(wg_region:get_block(Reg, X, Y, Z - 1)).

%%--------------------------------------------------------------------
%% Trees (All Overworld Trunk & Foliage Placers)
%%--------------------------------------------------------------------

place_tree(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    TrunkPlacer = maps:get(<<"trunk_placer">>, Cfg, #{}),
    FoliagePlacer = maps:get(<<"foliage_placer">>, Cfg, #{}),
    TrunkProv = maps:get(<<"trunk_provider">>, Cfg, #{}),
    FoliageProv = maps:get(<<"foliage_provider">>, Cfg, #{}),
    BaseH = maps:get(<<"base_height">>, TrunkPlacer, 4),
    RandA = maps:get(<<"height_rand_a">>, TrunkPlacer, 2),
    RandB = maps:get(<<"height_rand_b">>, TrunkPlacer, 0),
    {HA, Rng1} = if RandA > 0 -> wg_random:next_int(RandA + 1, Rng0); true -> {0, Rng0} end,
    {HB, Rng2} = if RandB > 0 -> wg_random:next_int(RandB + 1, Rng1); true -> {0, Rng1} end,
    TreeHeight = max(2, BaseH + HA + HB),
    case check_tree_clearance(X, Y, Z, TreeHeight, Reg0) of
        false ->
            {Reg0, Rng2};
        true ->
            Reg1 = case maps:find(<<"below_trunk_provider">>, Cfg) of
                {ok, BelowProv} ->
                    case eval_state_provider(BelowProv, {X, Y - 1, Z}, Rng2, Reg0) of
                        {undefined, _} -> Reg0;
                        {BelowId, _} -> wg_region:set_block(Reg0, X, Y - 1, Z, BelowId)
                    end;
                error ->
                    Reg0
            end,
            TrunkType = maps:get(<<"type">>, TrunkPlacer, <<"minecraft:straight_trunk_placer">>),
            {TopTips, PlacedLogs, Reg2, Rng3} = place_trunk(TrunkType, TrunkPlacer, TrunkProv, X, Y, Z, TreeHeight, Rng2, Reg1),
            FoliageType = maps:get(<<"type">>, FoliagePlacer, <<"minecraft:blob_foliage_placer">>),
            {PlacedLeaves, Reg3, Rng4} = place_foliage(FoliageType, FoliagePlacer, FoliageProv, TopTips, TreeHeight, Rng3, Reg2),
            Reg4 = update_tree_leaf_distances(PlacedLogs, PlacedLeaves, Reg3),
            Decorators = maps:get(<<"decorators">>, Cfg, []),
            apply_tree_decorators(Decorators, X, Y, Z, Rng4, Reg4)
    end.

check_tree_clearance(X, Y, Z, TreeHeight, Reg) ->
    Below = wg_region:get_block(Reg, X, Y - 1, Z),
    ValidSoil =
        wg_blocks:is_in_tag(Below, <<"#minecraft:supports_vegetation">>) orelse
        wg_blocks:is_in_tag(Below, <<"#minecraft:supports_azalea">>) orelse
        Below =:= wg_blocks:mud(),
    Y + TreeHeight + 2 < wg_region:max_y(Reg) andalso
    Y > wg_region:min_y(Reg) andalso
    ValidSoil andalso
    can_tree_replace(wg_region:get_block(Reg, X, Y, Z)) andalso
    can_tree_replace(wg_region:get_block(Reg, X, Y + 1, Z)).

can_tree_replace(Id) ->
    wg_blocks:is_air(Id) orelse wg_blocks:is_leaves(Id) orelse (wg_blocks:is_replaceable(Id) andalso (not wg_blocks:is_fluid(Id))).

set_trunk_block(Reg, X, Y, Z, TrunkProv, Rng0, LogsAcc) ->
    Old = wg_region:get_block(Reg, X, Y, Z),
    case can_tree_replace(Old) of
        true ->
            {LogId, Rng1} = eval_state_provider(TrunkProv, {X, Y, Z}, Rng0, Reg),
            {wg_region:set_block(Reg, X, Y, Z, LogId), Rng1, [{X, Y, Z} | LogsAcc]};
        false ->
            {Reg, Rng0, LogsAcc}
    end.

set_leaf_block(Reg, X, Y, Z, FoliageProv, Rng0, LeavesAcc) ->
    Old = wg_region:get_block(Reg, X, Y, Z),
    case wg_blocks:is_air(Old) orelse (wg_blocks:is_replaceable(Old) andalso (not wg_blocks:is_fluid(Old))) of
        true ->
            {LeafId, Rng1} = eval_state_provider(FoliageProv, {X, Y, Z}, Rng0, Reg),
            {wg_region:set_block(Reg, X, Y, Z, LeafId), Rng1, [{X, Y, Z, LeafId} | LeavesAcc]};
        false ->
            {Reg, Rng0, LeavesAcc}
    end.

place_trunk(<<"minecraft:forking_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {BendY, Rng1} = wg_random:next_int(max(1, TreeH - 2), Rng0),
    {DirIdx, Rng2} = wg_random:next_int(4, Rng1),
    {DX, DZ} = cardinal_dir(DirIdx),
    {Reg1, Rng3, Logs, TipX, TipZ} = lists:foldl(
        fun(DY, {RAcc, RIn, LAcc, CX, CZ}) ->
            {CX1, CZ1} = if DY >= BendY -> {CX + DX, CZ + DZ}; true -> {CX, CZ} end,
            {RNext, ROut, LNext} = set_trunk_block(RAcc, CX1, Y + DY, CZ1, TrunkProv, RIn, LAcc),
            {RNext, ROut, LNext, CX1, CZ1}
        end,
        {Reg0, Rng2, [], X, Z},
        lists:seq(0, TreeH - 1)
    ),
    {[{TipX, Y + TreeH, TipZ}], Logs, Reg1, Rng3};
place_trunk(<<"minecraft:giant_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    place_2x2_trunk(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0);
place_trunk(<<"minecraft:mega_jungle_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    place_2x2_trunk(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0);
place_trunk(<<"minecraft:dark_oak_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {Tips, Logs0, Reg1, Rng1} = place_2x2_trunk(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0),
    %% Small canopy branches at top
    {DX, Rng2} = wg_random:next_int(3, Rng1),
    {DZ, Rng3} = wg_random:next_int(3, Rng2),
    {Reg2, Rng4, Logs1} = set_trunk_block(Reg1, X + DX - 1, Y + TreeH - 1, Z + DZ - 1, TrunkProv, Rng3, Logs0),
    {[{X + DX - 1, Y + TreeH, Z + DZ - 1} | Tips], Logs1, Reg2, Rng4};
place_trunk(<<"minecraft:cherry_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {Reg1, Rng1, Logs0} = place_straight_column(TrunkProv, X, Y, Z, TreeH - 1, Rng0, Reg0),
    {Dir1, Rng2} = wg_random:next_int(4, Rng1),
    {DX1, DZ1} = cardinal_dir(Dir1),
    {Reg2, Rng3, Logs1} = set_trunk_block(Reg1, X + DX1, Y + TreeH - 2, Z + DZ1, TrunkProv, Rng2, Logs0),
    {Reg3, Rng4, Logs2} = set_trunk_block(Reg2, X + DX1 * 2, Y + TreeH - 1, Z + DZ1 * 2, TrunkProv, Rng3, Logs1),
    {Reg4, Rng5, Logs3} = set_trunk_block(Reg3, X - DX1, Y + TreeH - 2, Z - DZ1, TrunkProv, Rng4, Logs2),
    Tips = [{X + DX1 * 2, Y + TreeH, Z + DZ1 * 2}, {X - DX1, Y + TreeH - 1, Z - DZ1}],
    {Tips, Logs3, Reg4, Rng5};
place_trunk(<<"minecraft:fancy_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {Reg1, Rng1, Logs} = place_straight_column(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0),
    {[{X, Y + TreeH, Z}, {X + 2, Y + TreeH - 2, Z}, {X - 2, Y + TreeH - 2, Z + 1}], Logs, Reg1, Rng1};
place_trunk(<<"minecraft:bending_trunk_placer">>, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {DirIdx, Rng1} = wg_random:next_int(4, Rng0),
    {DX, DZ} = cardinal_dir(DirIdx),
    {Reg1, Rng2, Logs0} = place_straight_column(TrunkProv, X, Y, Z, TreeH - 1, Rng1, Reg0),
    {Reg2, Rng3, Logs1} = set_trunk_block(Reg1, X + DX, Y + TreeH - 1, Z + DZ, TrunkProv, Rng2, Logs0),
    {[{X + DX, Y + TreeH, Z + DZ}], Logs1, Reg2, Rng3};
place_trunk(_Other, _Cfg, TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {Reg1, Rng1, Logs} = place_straight_column(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0),
    {[{X, Y + TreeH, Z}], Logs, Reg1, Rng1}.

place_straight_column(TrunkProv, X, Y, Z, H, Rng0, Reg0) ->
    lists:foldl(
        fun(DY, {RAcc, RIn, LAcc}) ->
            set_trunk_block(RAcc, X, Y + DY, Z, TrunkProv, RIn, LAcc)
        end,
        {Reg0, Rng0, []},
        lists:seq(0, max(0, H - 1))
    ).

place_2x2_trunk(TrunkProv, X, Y, Z, TreeH, Rng0, Reg0) ->
    {Reg1, Rng1, Logs} = lists:foldl(
        fun({DX, DY, DZ}, {RAcc, RIn, LAcc}) ->
            set_trunk_block(RAcc, X + DX, Y + DY, Z + DZ, TrunkProv, RIn, LAcc)
        end,
        {Reg0, Rng0, []},
        [{DX, DY, DZ} || DY <- lists:seq(0, TreeH - 1), DX <- [0, 1], DZ <- [0, 1]]
    ),
    {[{X, Y + TreeH, Z}], Logs, Reg1, Rng1}.

cardinal_dir(0) -> {1, 0};
cardinal_dir(1) -> {-1, 0};
cardinal_dir(2) -> {0, 1};
cardinal_dir(3) -> {0, -1}.

place_foliage(FoliageType, Cfg, FoliageProv, Tips, TreeH, Rng0, Reg0) ->
    {Radius, Rng1} = eval_int_provider(maps:get(<<"radius">>, Cfg, 2), Rng0),
    {Offset, Rng2} = eval_int_provider(maps:get(<<"offset">>, Cfg, 0), Rng1),
    FoliageH = maps:get(<<"height">>, Cfg, 3),
    {RegFinal, RngFinal, LeavesRev} = lists:foldl(
        fun({TX, TY, TZ}, {RegAcc, RIn, LeavesAcc}) ->
            CY = TY + Offset,
            case FoliageType of
                <<"minecraft:spruce_foliage_placer">> ->
                    place_conifer_canopy(TX, CY, TZ, max(2, Radius), min(TreeH - 1, 5), FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:pine_foliage_placer">> ->
                    place_conifer_canopy(TX, CY, TZ, max(1, Radius), 3, FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:mega_pine_foliage_placer">> ->
                    place_conifer_canopy(TX, CY, TZ, max(2, Radius), 6, FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:acacia_foliage_placer">> ->
                    place_disk_canopy(TX, CY, TZ, 3, 2, FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:dark_oak_foliage_placer">> ->
                    place_disk_canopy(TX, CY, TZ, 3, 3, FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:cherry_foliage_placer">> ->
                    place_blob_canopy(TX, CY, TZ, max(3, Radius), max(3, FoliageH), FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:bush_foliage_placer">> ->
                    place_blob_canopy(TX, CY, TZ, max(1, Radius), 2, FoliageProv, RIn, RegAcc, LeavesAcc);
                <<"minecraft:random_spread_foliage_placer">> ->
                    place_blob_canopy(TX, CY, TZ, max(2, Radius), 3, FoliageProv, RIn, RegAcc, LeavesAcc);
                _ ->
                    place_blob_canopy(TX, CY, TZ, max(1, Radius), max(2, FoliageH), FoliageProv, RIn, RegAcc, LeavesAcc)
            end
        end,
        {Reg0, Rng2, []},
        Tips
    ),
    {LeavesRev, RegFinal, RngFinal}.

place_blob_canopy(TX, TopY, TZ, Radius, Height, FoliageProv, Rng0, Reg0, LeavesAcc) ->
    lists:foldl(
        fun(DY, {RAcc, RIn, LAcc}) ->
            LocalR = max(1, Radius - ((DY + 1) bsr 1)),
            place_leaf_square(TX, TopY + DY - Height + 1, TZ, LocalR, true, FoliageProv, RIn, RAcc, LAcc)
        end,
        {Reg0, Rng0, LeavesAcc},
        lists:seq(0, Height - 1)
    ).

place_conifer_canopy(TX, TopY, TZ, MaxR, Layers, FoliageProv, Rng0, Reg0, LeavesAcc) ->
    lists:foldl(
        fun(I, {RAcc, RIn, LAcc}) ->
            LocalR = case I of
                0 -> 0;
                _ when (I band 1) =:= 1 -> min(MaxR, 1 + (I bsr 1));
                _ -> max(1, min(MaxR, (I bsr 1)))
            end,
            place_leaf_square(TX, TopY - I, TZ, LocalR, true, FoliageProv, RIn, RAcc, LAcc)
        end,
        {Reg0, Rng0, LeavesAcc},
        lists:seq(0, Layers)
    ).

place_disk_canopy(TX, TopY, TZ, Radius, Layers, FoliageProv, Rng0, Reg0, LeavesAcc) ->
    lists:foldl(
        fun(DY, {RAcc, RIn, LAcc}) ->
            LocalR = if DY =:= 0 -> max(1, Radius - 1); true -> Radius end,
            place_leaf_square(TX, TopY - DY, TZ, LocalR, true, FoliageProv, RIn, RAcc, LAcc)
        end,
        {Reg0, Rng0, LeavesAcc},
        lists:seq(0, Layers - 1)
    ).

place_leaf_square(CX, Y, CZ, R, SkipCorners, FoliageProv, Rng0, Reg0, LeavesAcc) ->
    lists:foldl(
        fun({DX, DZ}, {RAcc, RIn, LAcc}) ->
            Skip = SkipCorners andalso R > 0 andalso abs(DX) =:= R andalso abs(DZ) =:= R,
            case Skip of
                true ->
                    {RAcc, RIn, LAcc};
                false ->
                    set_leaf_block(RAcc, CX + DX, Y, CZ + DZ, FoliageProv, RIn, LAcc)
            end
        end,
        {Reg0, Rng0, LeavesAcc},
        [{DX, DZ} || DX <- lists:seq(-R, R), DZ <- lists:seq(-R, R)]
    ).

update_tree_leaf_distances([], _Leaves, Reg) ->
    Reg;
update_tree_leaf_distances(_Logs, [], Reg) ->
    Reg;
update_tree_leaf_distances(Logs, Leaves, Reg0) ->
    LeafMap = maps:from_list([{{X, Y, Z}, LeafId} || {X, Y, Z, LeafId} <- Leaves]),
    Q0 = queue:from_list([{Pos, 0} || Pos <- Logs]),
    Visited0 = maps:from_list([{Pos, true} || Pos <- Logs]),
    {RegFinal, _Cache} = leaf_dist_bfs(Q0, Visited0, LeafMap, #{}, Reg0),
    RegFinal.

leaf_dist_bfs(Q, Visited, LeafMap, StateCache, Reg) ->
    case queue:out(Q) of
        {empty, _} ->
            {Reg, StateCache};
        {{value, {_Pos, 6}}, Q1} ->
            leaf_dist_bfs(Q1, Visited, LeafMap, StateCache, Reg);
        {{value, {{X, Y, Z}, Dist}}, Q1} ->
            NextDist = Dist + 1,
            Neighbors = [
                {X + 1, Y, Z}, {X - 1, Y, Z},
                {X, Y + 1, Z}, {X, Y - 1, Z},
                {X, Y, Z + 1}, {X, Y, Z - 1}
            ],
            {Q2, Visited1, Cache1, Reg1} = lists:foldl(
                fun(NPos, {QAcc, VAcc, CAcc, RAcc}) ->
                    case maps:is_key(NPos, VAcc) of
                        true ->
                            {QAcc, VAcc, CAcc, RAcc};
                        false ->
                            case maps:find(NPos, LeafMap) of
                                error ->
                                    {QAcc, VAcc, CAcc, RAcc};
                                {ok, LeafId} ->
                                    {DistLeafId, CAcc1} = resolve_leaf_dist_state(LeafId, NextDist, CAcc),
                                    {NX, NY, NZ} = NPos,
                                    RAcc1 = wg_region:set_block(RAcc, NX, NY, NZ, DistLeafId),
                                    {queue:in({NPos, NextDist}, QAcc), VAcc#{NPos => true}, CAcc1, RAcc1}
                            end
                    end
                end,
                {Q1, Visited, StateCache, Reg},
                Neighbors
            ),
            leaf_dist_bfs(Q2, Visited1, LeafMap, Cache1, Reg1)
    end.

resolve_leaf_dist_state(LeafId, Dist, Cache) ->
    Key = {LeafId, Dist},
    case maps:find(Key, Cache) of
        {ok, Id} ->
            {Id, Cache};
        error ->
            Name = wg_blocks:block_name(LeafId),
            Props = (wg_blocks:properties(LeafId))#{<<"distance">> => integer_to_binary(Dist)},
            NewId = case wg_blocks:resolve_state_id(Name, Props) of
                {ok, Resolved} -> Resolved;
                {error, _} -> LeafId
            end,
            {NewId, Cache#{Key => NewId}}
    end.

apply_tree_decorators([], _X, _Y, _Z, Rng, Reg) ->
    {Reg, Rng};
apply_tree_decorators([#{<<"type">> := <<"minecraft:place_on_ground">>, <<"block_state_provider">> := Prov} = Dec | Rest], X, Y, Z, Rng0, Reg0) ->
    Tries = maps:get(<<"tries">>, Dec, 128),
    Rad = maps:get(<<"radius">>, Dec, 2) + 2,
    Height = maps:get(<<"height">>, Dec, 2),
    XZSpan = max(1, Rad * 2 + 1),
    YSpan = max(1, Height * 2 + 1),
    {Reg1, Rng1} = lists:foldl(
        fun(_I, {RAcc, RIn}) ->
            {DX, R1} = wg_random:next_int(XZSpan, RIn),
            {DY, R2} = wg_random:next_int(YSpan, R1),
            {DZ, R3} = wg_random:next_int(XZSpan, R2),
            WX = X + DX - Rad,
            WY = Y + DY - Height,
            WZ = Z + DZ - Rad,
            {StateId, R4} = eval_state_provider(Prov, {WX, WY, WZ}, R3, RAcc),
            case can_place_simple_block(StateId, WX, WY, WZ, RAcc) of
                true -> {wg_region:set_block(RAcc, WX, WY, WZ, StateId), R4};
                false -> {RAcc, R4}
            end
        end,
        {Reg0, Rng0},
        lists:seq(1, max(0, Tries))
    ),
    apply_tree_decorators(Rest, X, Y, Z, Rng1, Reg1);
apply_tree_decorators([_ | Rest], X, Y, Z, Rng, Reg) ->
    apply_tree_decorators(Rest, X, Y, Z, Rng, Reg).

%%--------------------------------------------------------------------
%% Simple Block & Selectors
%%--------------------------------------------------------------------

place_simple_block(#{<<"to_place">> := Prov}, {X, Y, Z}, Rng0, Reg0) ->
    {BlockId, Rng1} = eval_state_provider(Prov, {X, Y, Z}, Rng0, Reg0),
    Name = wg_blocks:block_name(BlockId),
    case is_double_plant(Name) of
        true ->
            Above = wg_region:get_block(Reg0, X, Y + 1, Z),
            case wg_blocks:is_air(Above) andalso can_place_simple_block(BlockId, X, Y, Z, Reg0) of
                true ->
                    case {wg_blocks:resolve_state_id(Name, #{<<"half">> => <<"lower">>}),
                          wg_blocks:resolve_state_id(Name, #{<<"half">> => <<"upper">>})} of
                        {{ok, LowerId}, {ok, UpperId}} ->
                            Reg1 = wg_region:set_block(Reg0, X, Y, Z, LowerId),
                            Reg2 = wg_region:set_block(Reg1, X, Y + 1, Z, UpperId),
                            {Reg2, Rng1};
                        _ ->
                            {wg_region:set_block(Reg0, X, Y, Z, BlockId), Rng1}
                    end;
                false ->
                    {Reg0, Rng1}
            end;
        false ->
            case can_place_simple_block(BlockId, X, Y, Z, Reg0) of
                true -> {wg_region:set_block(Reg0, X, Y, Z, BlockId), Rng1};
                false -> {Reg0, Rng1}
            end
    end;
place_simple_block(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

is_double_plant('minecraft:tall_grass') -> true;
is_double_plant('minecraft:large_fern') -> true;
is_double_plant('minecraft:sunflower') -> true;
is_double_plant('minecraft:lilac') -> true;
is_double_plant('minecraft:rose_bush') -> true;
is_double_plant('minecraft:peony') -> true;
is_double_plant(_) -> false.

is_aquatic_plant('minecraft:seagrass') -> true;
is_aquatic_plant('minecraft:tall_seagrass') -> true;
is_aquatic_plant('minecraft:kelp') -> true;
is_aquatic_plant('minecraft:kelp_plant') -> true;
is_aquatic_plant('minecraft:sea_pickle') -> true;
is_aquatic_plant(_) -> false.

can_place_simple_block(BlockId, X, Y, Z, Reg) ->
    case wg_region:in_bounds(Reg, X, Y, Z) andalso Y > wg_region:min_y(Reg) of
        false ->
            false;
        true ->
            Cur = wg_region:get_block(Reg, X, Y, Z),
            Name = wg_blocks:block_name(BlockId),
            MediumOk = case is_aquatic_plant(Name) of
                true -> wg_blocks:is_water(Cur);
                false -> wg_blocks:is_air(Cur)
            end,
            MediumOk andalso can_survive(BlockId, X, Y, Z, Reg)
    end.

can_survive(BlockId, X, Y, Z, Reg) ->
    case wg_region:in_bounds(Reg, X, Y, Z) andalso Y > wg_region:min_y(Reg) of
        false ->
            false;
        true ->
            Name = wg_blocks:block_name(BlockId),
            Below = wg_region:get_block(Reg, X, Y - 1, Z),
            can_survive_by_name(Name, BlockId, Below, X, Y, Z, Reg)
    end.

can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:seagrass'; Name =:= 'minecraft:tall_seagrass' ->
    wg_blocks:is_solid(Below) andalso (not wg_blocks:is_in_tag(Below, <<"#minecraft:cannot_support_seagrass">>));
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:kelp'; Name =:= 'minecraft:kelp_plant' ->
    wg_blocks:is_solid(Below) andalso (not wg_blocks:is_in_tag(Below, <<"#minecraft:cannot_support_kelp">>));
can_survive_by_name('minecraft:sea_pickle', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_solid(Below);
can_survive_by_name('minecraft:lily_pad', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_water(Below) orelse wg_blocks:is_in_tag(Below, <<"#minecraft:supports_lily_pad">>);
can_survive_by_name('minecraft:sugar_cane', _BlockId, Below, X, Y, Z, Reg) ->
    wg_blocks:block_name(Below) =:= 'minecraft:sugar_cane' orelse
    (wg_blocks:is_in_tag(Below, <<"#minecraft:supports_sugar_cane">>) andalso
     has_adjacent_water_or_frost(X, Y - 1, Z, Reg));
can_survive_by_name('minecraft:cactus', _BlockId, Below, X, Y, Z, Reg) ->
    (wg_blocks:block_name(Below) =:= 'minecraft:cactus' orelse
     wg_blocks:is_in_tag(Below, <<"#minecraft:supports_cactus">>)) andalso
    cactus_sides_clear(X, Y, Z, Reg);
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:dead_bush'; Name =:= 'minecraft:short_dry_grass'; Name =:= 'minecraft:tall_dry_grass' ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_dry_vegetation">>);
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:azalea'; Name =:= 'minecraft:flowering_azalea' ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_azalea">>);
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:bamboo'; Name =:= 'minecraft:bamboo_sapling' ->
    wg_blocks:block_name(Below) =:= 'minecraft:bamboo' orelse
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_bamboo">>);
can_survive_by_name('minecraft:small_dripleaf', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_small_dripleaf">>);
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:big_dripleaf'; Name =:= 'minecraft:big_dripleaf_stem' ->
    wg_blocks:block_name(Below) =:= 'minecraft:big_dripleaf_stem' orelse
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_big_dripleaf">>);
can_survive_by_name('minecraft:mangrove_propagule', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_mangrove_propagule">>);
can_survive_by_name('minecraft:crimson_roots', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_crimson_roots">>);
can_survive_by_name('minecraft:warped_roots', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_warped_roots">>);
can_survive_by_name('minecraft:nether_sprouts', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:supports_nether_sprouts">>);
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:brown_mushroom'; Name =:= 'minecraft:red_mushroom' ->
    wg_blocks:is_opaque(Below);
can_survive_by_name('minecraft:snow', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_in_tag(Below, <<"#minecraft:support_override_snow_layer">>) orelse
    (wg_blocks:is_opaque(Below) andalso (not wg_blocks:is_in_tag(Below, <<"#minecraft:cannot_support_snow_layer">>)));
can_survive_by_name('minecraft:spore_blossom', _BlockId, _Below, X, Y, Z, Reg) ->
    Above = wg_region:get_block(Reg, X, Y + 1, Z),
    wg_blocks:is_solid(Above) andalso (not wg_blocks:is_leaves(Above));
can_survive_by_name('minecraft:hanging_roots', _BlockId, _Below, X, Y, Z, Reg) ->
    Above = wg_region:get_block(Reg, X, Y + 1, Z),
    wg_blocks:is_solid(Above) andalso (not wg_blocks:is_leaves(Above));
can_survive_by_name('minecraft:glow_lichen', _BlockId, _Below, X, Y, Z, Reg) ->
    has_opaque_neighbor(X, Y, Z, Reg);
can_survive_by_name('minecraft:vine', _BlockId, _Below, X, Y, Z, Reg) ->
    has_opaque_neighbor(X, Y, Z, Reg);
can_survive_by_name('minecraft:leaf_litter', _BlockId, Below, _X, _Y, _Z, _Reg) ->
    wg_blocks:is_opaque(Below) andalso (not wg_blocks:is_leaves(Below));
can_survive_by_name(Name, _BlockId, Below, _X, _Y, _Z, _Reg)
  when Name =:= 'minecraft:moss_carpet'; Name =:= 'minecraft:pale_moss_carpet';
       Name =:= 'minecraft:pumpkin'; Name =:= 'minecraft:melon';
       Name =:= 'minecraft:carved_pumpkin'; Name =:= 'minecraft:fire';
       Name =:= 'minecraft:soul_fire'; Name =:= 'minecraft:potent_sulfur' ->
    wg_blocks:is_opaque(Below) andalso (not wg_blocks:is_leaves(Below));
can_survive_by_name(Name, BlockId, Below, _X, _Y, _Z, _Reg) ->
    case is_vegetation_plant(Name, BlockId) of
        true -> wg_blocks:is_in_tag(Below, <<"#minecraft:supports_vegetation">>);
        false -> true
    end.

is_vegetation_plant(Name, BlockId) ->
    wg_blocks:is_in_tag(BlockId, <<"#minecraft:flowers">>) orelse
    wg_blocks:is_in_tag(BlockId, <<"#minecraft:small_flowers">>) orelse
    wg_blocks:is_in_tag(BlockId, <<"#minecraft:saplings">>) orelse
    lists:member(Name, [
        'minecraft:short_grass',
        'minecraft:tall_grass',
        'minecraft:fern',
        'minecraft:large_fern',
        'minecraft:bush',
        'minecraft:firefly_bush',
        'minecraft:sweet_berry_bush',
        'minecraft:wildflowers',
        'minecraft:pink_petals',
        'minecraft:closed_eyeblossom',
        'minecraft:open_eyeblossom',
        'minecraft:sunflower',
        'minecraft:lilac',
        'minecraft:rose_bush',
        'minecraft:peony',
        'minecraft:pitcher_plant',
        'minecraft:torchflower'
    ]).

has_adjacent_water_or_frost(X, Y, Z, Reg) ->
    Neighbors = [
        wg_region:get_block(Reg, X + 1, Y, Z),
        wg_region:get_block(Reg, X - 1, Y, Z),
        wg_region:get_block(Reg, X, Y, Z + 1),
        wg_region:get_block(Reg, X, Y, Z - 1)
    ],
    lists:any(
        fun(Id) ->
            wg_blocks:is_water(Id) orelse wg_blocks:is_in_tag(Id, <<"#minecraft:supports_sugar_cane_adjacently">>)
        end,
        Neighbors
    ).

cactus_sides_clear(X, Y, Z, Reg) ->
    Neighbors = [
        wg_region:get_block(Reg, X + 1, Y, Z),
        wg_region:get_block(Reg, X - 1, Y, Z),
        wg_region:get_block(Reg, X, Y, Z + 1),
        wg_region:get_block(Reg, X, Y, Z - 1)
    ],
    lists:all(
        fun(Id) -> (not wg_blocks:is_solid(Id)) andalso (not wg_blocks:is_lava(Id)) end,
        Neighbors
    ).

has_opaque_neighbor(X, Y, Z, Reg) ->
    Neighbors = [
        wg_region:get_block(Reg, X + 1, Y, Z),
        wg_region:get_block(Reg, X - 1, Y, Z),
        wg_region:get_block(Reg, X, Y + 1, Z),
        wg_region:get_block(Reg, X, Y - 1, Z),
        wg_region:get_block(Reg, X, Y, Z + 1),
        wg_region:get_block(Reg, X, Y, Z - 1)
    ],
    lists:any(fun(Id) -> wg_blocks:is_opaque(Id) end, Neighbors).

place_random_selector(#{<<"features">> := Entries, <<"default">> := DefaultFeat}, Pos, Rng0, Ctx, Reg0) ->
    select_by_chance(Entries, DefaultFeat, Pos, Rng0, Ctx, Reg0);
place_random_selector(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

select_by_chance([], DefaultFeat, Pos, Rng, Ctx, Reg) ->
    place_feature_ref(DefaultFeat, Pos, Rng, Ctx, Reg);
select_by_chance([#{<<"chance">> := Chance, <<"feature">> := Feat} | Rest], DefaultFeat, Pos, Rng0, Ctx, Reg0) ->
    {F, Rng1} = wg_random:next_float(Rng0),
    if
        F < Chance -> place_feature_ref(Feat, Pos, Rng1, Ctx, Reg0);
        true -> select_by_chance(Rest, DefaultFeat, Pos, Rng1, Ctx, Reg0)
    end.

place_simple_random_selector(#{<<"features">> := Feats}, Pos, Rng0, Ctx, Reg0) when Feats =/= [] ->
    {Idx, Rng1} = wg_random:next_int(length(Feats), Rng0),
    place_feature_ref(lists:nth(Idx + 1, Feats), Pos, Rng1, Ctx, Reg0);
place_simple_random_selector(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

place_random_boolean_selector(#{<<"feature_true">> := FT, <<"feature_false">> := FF}, Pos, Rng0, Ctx, Reg0) ->
    {B, Rng1} = wg_random:next_boolean(Rng0),
    Feat = case B of true -> FT; false -> FF end,
    place_feature_ref(Feat, Pos, Rng1, Ctx, Reg0);
place_random_boolean_selector(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

place_weighted_random_selector(#{<<"entries">> := Entries}, Pos, Rng0, Ctx, Reg0) when Entries =/= [] ->
    Total = lists:sum([maps:get(<<"weight">>, E, 1) || E <- Entries]),
    if
        Total =< 0 -> {Reg0, Rng0};
        true ->
            {Pick, Rng1} = wg_random:next_int(Total, Rng0),
            Feat = pick_weighted_feature(Entries, Pick),
            place_feature_ref(Feat, Pos, Rng1, Ctx, Reg0)
    end;
place_weighted_random_selector(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

pick_weighted_feature([#{<<"feature">> := Feat, <<"weight">> := W} | Rest], Rem) ->
    if
        Rem < W orelse Rest =:= [] -> Feat;
        true -> pick_weighted_feature(Rest, Rem - W)
    end;
pick_weighted_feature([#{<<"feature">> := Feat} | _], _Rem) ->
    Feat.

place_sequence(#{<<"features">> := Feats}, Pos, Rng0, Ctx, Reg0) ->
    lists:foldl(
        fun(Feat, {RegAcc, RIn}) ->
            place_feature_ref(Feat, Pos, RIn, Ctx, RegAcc)
        end,
        {Reg0, Rng0},
        Feats
    );
place_sequence(_, _Pos, Rng, _Ctx, Reg) ->
    {Reg, Rng}.

%%--------------------------------------------------------------------
%% Springs, Lakes, Disks, Dripstone, Freeze Top Layer
%%--------------------------------------------------------------------

place_spring(#{<<"state">> := StateMap} = Cfg, {X, Y, Z}, Rng, Reg0) ->
    ValidBlocks = maps:get(<<"valid_blocks">>, Cfg, []),
    Above = wg_region:get_block(Reg0, X, Y + 1, Z),
    Below = wg_region:get_block(Reg0, X, Y - 1, Z),
    Cur = wg_region:get_block(Reg0, X, Y, Z),
    ValidCur = is_valid_spring_block(Cur, ValidBlocks) orelse wg_blocks:is_air(Cur),
    ValidAbove = is_valid_spring_block(Above, ValidBlocks),
    case ValidCur andalso ValidAbove of
        false ->
            {Reg0, Rng};
        true ->
            Neighbors = [
                wg_region:get_block(Reg0, X + 1, Y, Z),
                wg_region:get_block(Reg0, X - 1, Y, Z),
                wg_region:get_block(Reg0, X, Y, Z + 1),
                wg_region:get_block(Reg0, X, Y, Z - 1)
            ],
            StoneCount = length([N || N <- Neighbors, is_valid_spring_block(N, ValidBlocks)]),
            AirCount = length([N || N <- Neighbors, wg_blocks:is_air(N)]),
            ReqRocks = maps:get(<<"rock_count">>, Cfg, 4),
            ReqHoles = maps:get(<<"hole_count">>, Cfg, 1),
            BelowOk = (not maps:get(<<"requires_block_below">>, Cfg, true)) orelse is_valid_spring_block(Below, ValidBlocks),
            if
                StoneCount =:= ReqRocks andalso AirCount =:= ReqHoles andalso BelowOk ->
                    {wg_region:set_block(Reg0, X, Y, Z, resolve_state(StateMap)), Rng};
                true ->
                    {Reg0, Rng}
            end
    end;
place_spring(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

is_valid_spring_block(BlockId, ValidList) when is_list(ValidList) ->
    Name = atom_to_binary(wg_blocks:block_name(BlockId), utf8),
    lists:member(Name, ValidList);
is_valid_spring_block(BlockId, Tag) when is_binary(Tag) ->
    wg_blocks:is_in_tag(BlockId, Tag);
is_valid_spring_block(_, _) ->
    false.

place_lake(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    FluidProv = maps:get(<<"fluid">>, Cfg, #{}),
    BarrierProv = maps:get(<<"barrier">>, Cfg, #{}),
    {FluidId, Rng1} = eval_state_provider(FluidProv, {X, Y, Z}, Rng0, Reg0),
    {BarrierId, Rng2} = eval_state_provider(BarrierProv, {X, Y, Z}, Rng1, Reg0),
    Air = wg_blocks:air(),
    %% Compact ellipsoid basin (radius 4..5, depth 3, cleared dome above)
    {RX, Rng3} = wg_random:next_int(3, Rng2),
    {RZ, Rng4} = wg_random:next_int(3, Rng3),
    RadX = 3.0 + float(RX) * 0.6,
    RadZ = 3.0 + float(RZ) * 0.6,
    BaseY = Y - 2,
    RegMinY = wg_region:min_y(Reg0),
    SurfaceY = wg_region:get_height(Reg0, world_surface_wg, X, Z),
    BaseSolid = wg_blocks:is_solid(wg_region:get_block(Reg0, X, BaseY, Z)),
    if
        BaseY =< RegMinY + 4; Y > SurfaceY; not BaseSolid ->
            {Reg0, Rng4};
        true ->
            Reg1 = lists:foldl(
                fun({DX, DY, DZ}, RegAcc) ->
                    NX = float(DX) / RadX,
                    NZ = float(DZ) / RadZ,
                    NY = (float(DY) - 1.5) / 2.2,
                    Dist = NX * NX + NY * NY + NZ * NZ,
                    WX = X + DX,
                    WY = BaseY + DY,
                    WZ = Z + DZ,
                    Cur = wg_region:get_block(RegAcc, WX, WY, WZ),
                    IsBedrock = wg_blocks:is_bedrock(Cur),
                    IsAirCur = wg_blocks:is_air(Cur),
                    if
                        IsBedrock ->
                            RegAcc;
                        Dist < 0.85 ->
                            if
                                DY =< 1 -> wg_region:set_block(RegAcc, WX, WY, WZ, FluidId);
                                true -> wg_region:set_block(RegAcc, WX, WY, WZ, Air)
                            end;
                        Dist < 1.15 andalso DY =< 1 andalso BarrierId =/= Air andalso (not IsAirCur) ->
                            wg_region:set_block(RegAcc, WX, WY, WZ, BarrierId);
                        true ->
                            RegAcc
                    end
                end,
                Reg0,
                [
                    {DX, DY, DZ}
                    || DX <- lists:seq(-5, 5),
                       DZ <- lists:seq(-5, 5),
                       DY <- lists:seq(0, 4)
                ]
            ),
            {Reg1, Rng4}
    end.

place_disk(#{<<"radius">> := RadProv, <<"half_height">> := HalfH, <<"state_provider">> := Prov, <<"target">> := TargetPred}, {X, Y, Z}, Rng0, Reg0) ->
    {Radius, Rng1} = eval_int_provider(RadProv, Rng0),
    R2 = Radius * Radius,
    lists:foldl(
        fun({DX, DZ}, {RAcc, RIn}) ->
            if
                DX * DX + DZ * DZ > R2 ->
                    {RAcc, RIn};
                true ->
                    lists:foldl(
                        fun(WY, {RInner, RStep}) ->
                            WX = X + DX,
                            WZ = Z + DZ,
                            case eval_block_predicate(TargetPred, {WX, WY, WZ}, RInner) of
                                true ->
                                    {NewId, RNext} = eval_state_provider(Prov, {WX, WY, WZ}, RStep, RInner),
                                    case NewId of
                                        undefined -> {RInner, RNext};
                                        _ -> {wg_region:set_block(RInner, WX, WY, WZ, NewId), RNext}
                                    end;
                                false ->
                                    {RInner, RStep}
                            end
                        end,
                        {RAcc, RIn},
                        lists:seq(Y - HalfH, Y + HalfH)
                    )
            end
        end,
        {Reg0, Rng1},
        [{DX, DZ} || DX <- lists:seq(-Radius, Radius), DZ <- lists:seq(-Radius, Radius)]
    );
place_disk(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

place_speleothem_cluster(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    BaseState = resolve_state(maps:get(<<"base_block">>, Cfg, #{<<"Name">> => <<"minecraft:dripstone_block">>})),
    PointedBase = maps:get(<<"pointed_block">>, Cfg, #{<<"Name">> => <<"minecraft:pointed_dripstone">>}),
    PointedName = maps:get(<<"Name">>, PointedBase, <<"minecraft:pointed_dripstone">>),
    PointedDown = resolve_state(#{<<"Name">> => PointedName, <<"Properties">> => #{<<"thickness">> => <<"tip">>, <<"vertical_direction">> => <<"down">>}}),
    PointedUp = resolve_state(#{<<"Name">> => PointedName, <<"Properties">> => #{<<"thickness">> => <<"tip">>, <<"vertical_direction">> => <<"up">>}}),
    RepTag = maps:get(<<"replaceable_blocks">>, Cfg, <<"#minecraft:dripstone_replaceable_blocks">>),
    {Radius, Rng1} = eval_int_provider(maps:get(<<"radius">>, Cfg, 4), Rng0),
    SearchRange = maps:get(<<"floor_to_ceiling_search_range">>, Cfg, 12),
    lists:foldl(
        fun({DX, DZ}, {RAcc, RIn}) ->
            if
                DX * DX + DZ * DZ > Radius * Radius ->
                    {RAcc, RIn};
                true ->
                    WX = X + DX,
                    WZ = Z + DZ,
                    {Roll, R1} = wg_random:next_float(RIn),
                    if
                        Roll > 0.45 ->
                            {RAcc, R1};
                        true ->
                            place_speleothem_col(WX, Y, WZ, SearchRange, BaseState, PointedDown, PointedUp, RepTag, RAcc, R1)
                    end
            end
        end,
        {Reg0, Rng1},
        [{DX, DZ} || DX <- lists:seq(-Radius, Radius), DZ <- lists:seq(-Radius, Radius)]
    ).

place_speleothem_col(WX, Y, WZ, SearchRange, BaseState, PointedDown, PointedUp, RepTag, Reg0, Rng0) ->
    CeilY = find_solid_dir(WX, Y, WZ, 1, SearchRange, Reg0),
    FloorY = find_solid_dir(WX, Y, WZ, -1, SearchRange, Reg0),
    Reg1 = case CeilY of
        none -> Reg0;
        CY ->
            CeilBlock = wg_region:get_block(Reg0, WX, CY, WZ),
            case wg_blocks:is_in_tag(CeilBlock, RepTag) of
                true ->
                    R1 = wg_region:set_block(Reg0, WX, CY, WZ, BaseState),
                    case wg_blocks:is_air(wg_region:get_block(R1, WX, CY - 1, WZ)) of
                        true -> wg_region:set_block(R1, WX, CY - 1, WZ, PointedDown);
                        false -> R1
                    end;
                false -> Reg0
            end
    end,
    Reg2 = case FloorY of
        none -> Reg1;
        FY ->
            FloorBlock = wg_region:get_block(Reg1, WX, FY, WZ),
            case wg_blocks:is_in_tag(FloorBlock, RepTag) of
                true ->
                    R2 = wg_region:set_block(Reg1, WX, FY, WZ, BaseState),
                    case wg_blocks:is_air(wg_region:get_block(R2, WX, FY + 1, WZ)) of
                        true -> wg_region:set_block(R2, WX, FY + 1, WZ, PointedUp);
                        false -> R2
                    end;
                false -> Reg1
            end
    end,
    {Reg2, Rng0}.

find_solid_dir(_WX, _Y, _WZ, _Step, 0, _Reg) ->
    none;
find_solid_dir(WX, Y, WZ, Step, Rem, Reg) ->
    NY = Y + Step,
    case wg_region:in_bounds(Reg, WX, NY, WZ) of
        false -> none;
        true ->
            Id = wg_region:get_block(Reg, WX, NY, WZ),
            case wg_blocks:is_solid(Id) of
                true -> NY;
                false -> find_solid_dir(WX, NY, WZ, Step, Rem - 1, Reg)
            end
    end.

place_large_dripstone(_Cfg, {X, Y, Z}, Rng0, Reg0) ->
    Drip = wg_blocks:dripstone_block(),
    Pointed = resolve_state(#{<<"Name">> => <<"minecraft:pointed_dripstone">>, <<"Properties">> => #{<<"thickness">> => <<"tip">>, <<"vertical_direction">> => <<"up">>}}),
    case wg_blocks:is_air(wg_region:get_block(Reg0, X, Y, Z)) andalso wg_blocks:is_solid(wg_region:get_block(Reg0, X, Y - 1, Z)) of
        true ->
            R1 = wg_region:set_block(Reg0, X, Y, Z, Drip),
            R2 = wg_region:set_block(R1, X, Y + 1, Z, Pointed),
            {R2, Rng0};
        false ->
            {Reg0, Rng0}
    end.

place_freeze_top_layer({BaseX, _Y, BaseZ}, Rng, _Ctx, Reg0) ->
    Ice = wg_blocks:ice(),
    Snow = wg_blocks:snow(),
    Water = wg_blocks:water(),
    GrassSnowy = resolve_state(#{<<"Name">> => <<"minecraft:grass_block">>, <<"Properties">> => #{<<"snowy">> => <<"true">>}}),
    GrassId = wg_blocks:grass_block(),
    PodzolId = wg_blocks:podzol(),
    PodzolSnowy = resolve_state(#{<<"Name">> => <<"minecraft:podzol">>, <<"Properties">> => #{<<"snowy">> => <<"true">>}}),
    MyceliumId = wg_blocks:mycelium(),
    MyceliumSnowy = resolve_state(#{<<"Name">> => <<"minecraft:mycelium">>, <<"Properties">> => #{<<"snowy">> => <<"true">>}}),
    RegFinal = lists:foldl(
        fun({LX, LZ}, RegAcc) ->
            WX = BaseX + LX,
            WZ = BaseZ + LZ,
            TopOpenY = wg_region:get_height(RegAcc, motion_blocking, WX, WZ),
            TopY = TopOpenY - 1,
            BiomeId = wg_region:get_biome(RegAcc, WX, TopY, WZ),
            Cold = wg_biome_source:cold_enough_to_snow(BiomeId, WX, TopY, WZ),
            HasPrecip = wg_biome_source:biome_has_precipitation(BiomeId),
            if
                not Cold ->
                    RegAcc;
                true ->
                    TopBlock = wg_region:get_block(RegAcc, WX, TopY, WZ),
                    AboveOpen = wg_region:get_block(RegAcc, WX, TopOpenY, WZ),
                    CanSnow = HasPrecip andalso wg_blocks:is_solid(TopBlock) andalso wg_blocks:is_air(AboveOpen),
                    if
                        TopBlock =:= Water ->
                            wg_region:set_block(RegAcc, WX, TopY, WZ, Ice);
                        CanSnow ->
                            R1 = wg_region:set_block(RegAcc, WX, TopOpenY, WZ, Snow),
                            if
                                TopBlock =:= GrassId -> wg_region:set_block(R1, WX, TopY, WZ, GrassSnowy);
                                TopBlock =:= PodzolId -> wg_region:set_block(R1, WX, TopY, WZ, PodzolSnowy);
                                TopBlock =:= MyceliumId -> wg_region:set_block(R1, WX, TopY, WZ, MyceliumSnowy);
                                true -> R1
                            end;
                        true ->
                            RegAcc
                    end
            end
        end,
        Reg0,
        [{LX, LZ} || LX <- lists:seq(0, 15), LZ <- lists:seq(0, 15)]
    ),
    {RegFinal, Rng}.

%%--------------------------------------------------------------------
%% Aquatic, Vegetation & Cave Extras
%%--------------------------------------------------------------------

place_seagrass(#{<<"probability">> := Prob}, {X, _Y, Z}, Rng0, Reg0) ->
    {DX, Rng1} = wg_random:next_int(8, Rng0),
    {DZ, Rng2} = wg_random:next_int(8, Rng1),
    {DX2, Rng3} = wg_random:next_int(8, Rng2),
    {DZ2, Rng4} = wg_random:next_int(8, Rng3),
    WX = X + DX - DX2,
    WZ = Z + DZ - DZ2,
    WY = wg_region:get_height(Reg0, ocean_floor, WX, WZ),
    Water = wg_blocks:water(),
    Cur = wg_region:get_block(Reg0, WX, WY, WZ),
    Below = wg_region:get_block(Reg0, WX, WY - 1, WZ),
    case Cur =:= Water andalso wg_blocks:is_solid(Below) of
        false ->
            {Reg0, Rng4};
        true ->
            {TallRoll, Rng5} = wg_random:next_float(Rng4),
            case TallRoll < Prob andalso wg_region:get_block(Reg0, WX, WY + 1, WZ) =:= Water of
                true ->
                    Low = resolve_state(#{<<"Name">> => <<"minecraft:tall_seagrass">>, <<"Properties">> => #{<<"half">> => <<"lower">>}}),
                    Up = resolve_state(#{<<"Name">> => <<"minecraft:tall_seagrass">>, <<"Properties">> => #{<<"half">> => <<"upper">>}}),
                    R1 = wg_region:set_block(Reg0, WX, WY, WZ, Low),
                    {wg_region:set_block(R1, WX, WY + 1, WZ, Up), Rng5};
                false ->
                    Short = resolve_state(#{<<"Name">> => <<"minecraft:seagrass">>}),
                    {wg_region:set_block(Reg0, WX, WY, WZ, Short), Rng5}
            end
    end;
place_seagrass(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

place_kelp({X, _Y, Z}, Rng0, Reg0) ->
    WY = wg_region:get_height(Reg0, ocean_floor, X, Z),
    Water = wg_blocks:water(),
    case wg_region:get_block(Reg0, X, WY, Z) =:= Water andalso wg_blocks:is_solid(wg_region:get_block(Reg0, X, WY - 1, Z)) of
        false ->
            {Reg0, Rng0};
        true ->
            {MaxH, Rng1} = wg_random:next_int(10, Rng0),
            KelpPlant = resolve_state(#{<<"Name">> => <<"minecraft:kelp_plant">>}),
            KelpTop = resolve_state(#{<<"Name">> => <<"minecraft:kelp">>}),
            place_kelp_col(0, MaxH + 1, X, WY, Z, Water, KelpPlant, KelpTop, Reg0, Rng1)
    end.

place_kelp_col(I, H, _X, _Y, _Z, _Water, _Plant, _Top, Reg, Rng) when I >= H ->
    {Reg, Rng};
place_kelp_col(I, H, X, Y, Z, Water, Plant, Top, Reg0, Rng0) ->
    Cur = wg_region:get_block(Reg0, X, Y + I, Z),
    Above = wg_region:get_block(Reg0, X, Y + I + 1, Z),
    case Cur =:= Water andalso Above =:= Water of
        true when I =:= H - 1 ->
            {wg_region:set_block(Reg0, X, Y + I, Z, Top), Rng0};
        true ->
            Reg1 = wg_region:set_block(Reg0, X, Y + I, Z, Plant),
            place_kelp_col(I + 1, H, X, Y, Z, Water, Plant, Top, Reg1, Rng0);
        false when I > 0 ->
            {wg_region:set_block(Reg0, X, Y + I - 1, Z, Top), Rng0};
        false ->
            {Reg0, Rng0}
    end.

place_vegetation_patch(Cfg, {X, Y, Z}, Rng0, Ctx, Reg0) ->
    {RadX, Rng1} = eval_int_provider(maps:get(<<"xz_radius">>, Cfg, 3), Rng0),
    {VegChance, Rng2} = {float(maps:get(<<"vegetation_chance">>, Cfg, 0.2)), Rng1},
    GroundProv = maps:get(<<"ground_state">>, Cfg, #{}),
    VegFeat = maps:get(<<"vegetation_feature">>, Cfg, undefined),
    lists:foldl(
        fun({DX, DZ}, {RAcc, RIn}) ->
            WX = X + DX,
            WZ = Z + DZ,
            GroundBlock = wg_region:get_block(RAcc, WX, Y - 1, WZ),
            IsSolidGround = wg_blocks:is_solid(GroundBlock),
            if
                abs(DX) =:= RadX andalso abs(DZ) =:= RadX ->
                    {RAcc, RIn};
                not IsSolidGround ->
                    {RAcc, RIn};
                true ->
                    {GId, R1} = eval_state_provider(GroundProv, {WX, Y - 1, WZ}, RIn, RAcc),
                    R2Reg = wg_region:set_block(RAcc, WX, Y - 1, WZ, GId),
                    {Roll, R2} = wg_random:next_float(R1),
                    case Roll < VegChance andalso VegFeat =/= undefined of
                        true -> place_feature_ref(VegFeat, {WX, Y, WZ}, R2, Ctx, R2Reg);
                        false -> {R2Reg, R2}
                    end
            end
        end,
        {Reg0, Rng2},
        [{DX, DZ} || DX <- lists:seq(-RadX, RadX), DZ <- lists:seq(-RadX, RadX)]
    ).

place_block_column(#{<<"layers">> := Layers} = Cfg, {X, Y, Z}, Rng0, Reg0) ->
    StepY = case maps:get(<<"direction">>, Cfg, <<"up">>) of <<"down">> -> -1; _ -> 1 end,
    AllowPred = maps:get(<<"allowed_placement">>, Cfg, #{<<"type">> => <<"minecraft:matching_block_tag">>, <<"tag">> => <<"#minecraft:air">>}),
    {_EndY, Reg1, Rng1} = lists:foldl(
        fun(#{<<"height">> := HProv, <<"provider">> := SProv}, {CurY, RAcc, RIn}) ->
            {H, R1} = eval_int_provider(HProv, RIn),
            place_col_layer(0, max(0, H), X, CurY, Z, StepY, SProv, AllowPred, RAcc, R1)
        end,
        {Y, Reg0, Rng0},
        Layers
    ),
    {Reg1, Rng1};
place_block_column(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

place_col_layer(I, H, _X, CurY, _Z, _StepY, _SProv, _AllowPred, Reg, Rng) when I >= H ->
    {CurY, Reg, Rng};
place_col_layer(I, H, X, CurY, Z, StepY, SProv, AllowPred, Reg0, Rng0) ->
    case eval_block_predicate(AllowPred, {X, CurY, Z}, Reg0) of
        false ->
            {CurY, Reg0, Rng0};
        true ->
            {Id, Rng1} = eval_state_provider(SProv, {X, CurY, Z}, Rng0, Reg0),
            Reg1 = wg_region:set_block(Reg0, X, CurY, Z, Id),
            place_col_layer(I + 1, H, X, CurY + StepY, Z, StepY, SProv, AllowPred, Reg1, Rng1)
    end.

place_block_pile(#{<<"state_provider">> := Prov}, {X, Y, Z}, Rng0, Reg0) ->
    lists:foldl(
        fun({DX, DY, DZ}, {RAcc, RIn}) ->
            {Roll, R1} = wg_random:next_float(RIn),
            if
                Roll > 0.5 -> {RAcc, R1};
                true ->
                    WX = X + DX, WY = Y + DY, WZ = Z + DZ,
                    Cur = wg_region:get_block(RAcc, WX, WY, WZ),
                    Below = wg_region:get_block(RAcc, WX, WY - 1, WZ),
                    case wg_blocks:is_air(Cur) andalso wg_blocks:is_solid(Below) of
                        true ->
                            {Id, R2} = eval_state_provider(Prov, {WX, WY, WZ}, R1, RAcc),
                            {wg_region:set_block(RAcc, WX, WY, WZ, Id), R2};
                        false ->
                            {RAcc, R1}
                    end
            end
        end,
        {Reg0, Rng0},
        [{DX, DY, DZ} || DY <- [0, 1], DX <- [-1, 0, 1], DZ <- [-1, 0, 1]]
    );
place_block_pile(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

place_block_blob(#{<<"state">> := StateMap}, {X, Y, Z}, Rng0, Reg0) ->
    Below = wg_region:get_block(Reg0, X, Y - 1, Z),
    case wg_blocks:is_solid(Below) of
        false ->
            {Reg0, Rng0};
        true ->
            Id = resolve_state(StateMap),
            Reg1 = lists:foldl(
                fun({DX, DY, DZ}, RAcc) ->
                    if
                        DX * DX + DY * DY + DZ * DZ =< 2 ->
                            wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Id);
                        true ->
                            RAcc
                    end
                end,
                Reg0,
                [{DX, DY, DZ} || DX <- [-1, 0, 1], DY <- [0, 1], DZ <- [-1, 0, 1]]
            ),
            {Reg1, Rng0}
    end;
place_block_blob(_, _Pos, Rng, Reg) ->
    {Reg, Rng}.

place_huge_mushroom(Cfg, Kind, {X, Y, Z}, Rng0, Reg0) ->
    CapId = resolve_state(maps:get(<<"cap_provider">>, Cfg, #{<<"Name">> => case Kind of red -> <<"minecraft:red_mushroom_block">>; brown -> <<"minecraft:brown_mushroom_block">> end})),
    StemId = resolve_state(maps:get(<<"stem_provider">>, Cfg, #{<<"Name">> => <<"minecraft:mushroom_stem">>})),
    FoliageR = maps:get(<<"foliage_radius">>, Cfg, 2),
    {H, Rng1} = wg_random:next_int(3, Rng0),
    StemH = H + 4,
    case check_tree_clearance(X, Y, Z, StemH, Reg0) of
        false -> {Reg0, Rng1};
        true ->
            Reg1 = lists:foldl(
                fun(DY, RAcc) -> wg_region:set_block(RAcc, X, Y + DY, Z, StemId) end,
                Reg0,
                lists:seq(0, StemH - 1)
            ),
            Reg2 = lists:foldl(
                fun({DX, DZ}, RAcc) ->
                    wg_region:set_block(RAcc, X + DX, Y + StemH, Z + DZ, CapId)
                end,
                Reg1,
                [{DX, DZ} || DX <- lists:seq(-FoliageR, FoliageR), DZ <- lists:seq(-FoliageR, FoliageR)]
            ),
            {Reg2, Rng1}
    end.

place_vines({X, Y, Z}, Rng, Reg0) ->
    Vine = resolve_state(#{<<"Name">> => <<"minecraft:vine">>, <<"Properties">> => #{<<"north">> => <<"true">>}}),
    case wg_blocks:is_air(wg_region:get_block(Reg0, X, Y, Z)) andalso wg_blocks:is_solid(wg_region:get_block(Reg0, X, Y, Z - 1)) of
        true -> {wg_region:set_block(Reg0, X, Y, Z, Vine), Rng};
        false -> {Reg0, Rng}
    end.

place_multiface_growth(Cfg, {X, Y, Z}, Rng, Reg0) ->
    BlockName = maps:get(<<"block">>, Cfg, <<"minecraft:glow_lichen">>),
    Lichen = resolve_state(#{<<"Name">> => BlockName, <<"Properties">> => #{<<"down">> => <<"true">>}}),
    case wg_blocks:is_air(wg_region:get_block(Reg0, X, Y, Z)) andalso wg_blocks:is_solid(wg_region:get_block(Reg0, X, Y - 1, Z)) of
        true -> {wg_region:set_block(Reg0, X, Y, Z, Lichen), Rng};
        false -> {Reg0, Rng}
    end.

place_underwater_magma(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    Rad = maps:get(<<"placement_radius_around_floor">>, Cfg, 1),
    Magma = resolve_state(#{<<"Name">> => <<"minecraft:magma_block">>}),
    Reg1 = lists:foldl(
        fun({DX, DZ}, RAcc) ->
            WX = X + DX, WZ = Z + DZ,
            Cur = wg_region:get_block(RAcc, WX, Y, WZ),
            Above = wg_region:get_block(RAcc, WX, Y + 1, WZ),
            case wg_blocks:is_solid(Cur) andalso wg_blocks:is_water(Above) of
                true -> wg_region:set_block(RAcc, WX, Y, WZ, Magma);
                false -> RAcc
            end
        end,
        Reg0,
        [{DX, DZ} || DX <- lists:seq(-Rad, Rad), DZ <- lists:seq(-Rad, Rad)]
    ),
    {Reg1, Rng0}.

place_desert_well({X, Y, Z}, Rng, Reg0) ->
    Sandstone = wg_blocks:sandstone(),
    Water = wg_blocks:water(),
    Slab = resolve_state(#{<<"Name">> => <<"minecraft:sandstone_slab">>}),
    R1 = lists:foldl(
        fun({DX, DZ}, RAcc) ->
            B = if DX =:= 0 andalso DZ =:= 0 -> Water; true -> Sandstone end,
            wg_region:set_block(RAcc, X + DX, Y, Z + DZ, B)
        end,
        Reg0,
        [{DX, DZ} || DX <- [-1, 0, 1], DZ <- [-1, 0, 1]]
    ),
    R2 = lists:foldl(
        fun({DX, DZ}, RAcc) ->
            R0 = wg_region:set_block(RAcc, X + DX, Y + 1, Z + DZ, Sandstone),
            wg_region:set_block(R0, X + DX, Y + 2, Z + DZ, Sandstone)
        end,
        R1,
        [{-1, -1}, {-1, 1}, {1, -1}, {1, 1}]
    ),
    R3 = lists:foldl(
        fun({DX, DZ}, RAcc) -> wg_region:set_block(RAcc, X + DX, Y + 3, Z + DZ, Slab) end,
        R2,
        [{DX, DZ} || DX <- [-1, 0, 1], DZ <- [-1, 0, 1]]
    ),
    {R3, Rng}.

place_fallen_tree(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    Cur = wg_region:get_block(Reg0, X, Y, Z),
    Below = wg_region:get_block(Reg0, X, Y - 1, Z),
    case wg_blocks:is_air(Cur) andalso wg_blocks:is_in_tag(Below, <<"#minecraft:supports_vegetation">>) of
        false ->
            {Reg0, Rng0};
        true ->
            TrunkProv = maps:get(<<"trunk_provider">>, Cfg, #{<<"type">> => <<"minecraft:simple_state_provider">>, <<"state">> => #{<<"Name">> => <<"minecraft:oak_log">>}}),
            {Len, Rng1} = eval_int_provider(maps:get(<<"log_length">>, Cfg, 4), Rng0),
            {DirIdx, Rng2} = wg_random:next_int(4, Rng1),
            {DX, DZ} = cardinal_dir(DirIdx),
            {LogId, Rng3} = eval_state_provider(TrunkProv, {X, Y, Z}, Rng2, Reg0),
            Reg1 = wg_region:set_block(Reg0, X, Y, Z, LogId),
            Reg2 = lists:foldl(
                fun(I, RAcc) ->
                    WX = X + DX * (I + 1),
                    WZ = Z + DZ * (I + 1),
                    case wg_blocks:is_air(wg_region:get_block(RAcc, WX, Y, WZ)) andalso wg_blocks:is_solid(wg_region:get_block(RAcc, WX, Y - 1, WZ)) of
                        true -> wg_region:set_block(RAcc, WX, Y, WZ, LogId);
                        false -> RAcc
                    end
                end,
                Reg1,
                lists:seq(1, max(1, Len))
            ),
            {Reg2, Rng3}
    end.

place_bamboo(Cfg, {X, Y, Z}, Rng0, Reg0) ->
    _ = Cfg,
    Below = wg_region:get_block(Reg0, X, Y - 1, Z),
    case wg_blocks:is_air(wg_region:get_block(Reg0, X, Y, Z)) andalso wg_blocks:is_in_tag(Below, <<"#minecraft:supports_bamboo">>) of
        false ->
            {Reg0, Rng0};
        true ->
            {H, Rng1} = wg_random:next_int(8, Rng0),
            Bamboo = resolve_state(#{<<"Name">> => <<"minecraft:bamboo">>}),
            Reg1 = lists:foldl(
                fun(DY, RAcc) ->
                    case wg_blocks:is_air(wg_region:get_block(RAcc, X, Y + DY, Z)) of
                        true -> wg_region:set_block(RAcc, X, Y + DY, Z, Bamboo);
                        false -> RAcc
                    end
                end,
                Reg0,
                lists:seq(0, H + 3)
            ),
            {Reg1, Rng1}
    end.

place_sea_pickle(Cfg, {X, _Y, Z}, Rng0, Reg0) ->
    {Count, Rng1} = eval_int_provider(maps:get(<<"count">>, Cfg, 1), Rng0),
    Water = wg_blocks:water(),
    lists:foldl(
        fun(_I, {RAcc, RIn}) ->
            {DX, R1} = wg_random:next_int(8, RIn),
            {DZ, R2} = wg_random:next_int(8, R1),
            {DX2, R3} = wg_random:next_int(8, R2),
            {DZ2, R4} = wg_random:next_int(8, R3),
            WX = X + DX - DX2, WZ = Z + DZ - DZ2,
            WY = wg_region:get_height(RAcc, ocean_floor, WX, WZ),
            case wg_region:get_block(RAcc, WX, WY, WZ) =:= Water of
                true ->
                    {Pickles, R5} = wg_random:next_int(4, R4),
                    PickleId = resolve_state(#{<<"Name">> => <<"minecraft:sea_pickle">>, <<"Properties">> => #{<<"pickles">> => integer_to_binary(Pickles + 1), <<"waterlogged">> => <<"true">>}}),
                    {wg_region:set_block(RAcc, WX, WY, WZ, PickleId), R5};
                false ->
                    {RAcc, R4}
            end
        end,
        {Reg0, Rng1},
        lists:seq(1, max(1, Count))
    ).

place_iceberg(Cfg, {X, Y, Z}, Rng, Reg0) ->
    Main = resolve_state(maps:get(<<"state">>, Cfg, #{<<"Name">> => <<"minecraft:packed_ice">>})),
    Reg1 = lists:foldl(
        fun({DX, DY, DZ}, RAcc) ->
            if
                DX * DX + DZ * DZ =< 6 -> wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Main);
                true -> RAcc
            end
        end,
        Reg0,
        [{DX, DY, DZ} || DY <- [-2, -1, 0, 1, 2], DX <- [-2, -1, 0, 1, 2], DZ <- [-2, -1, 0, 1, 2]]
    ),
    {Reg1, Rng}.

place_blue_ice({X, Y, Z}, Rng, Reg0) ->
    BlueIce = wg_blocks:blue_ice(),
    {wg_region:set_block(Reg0, X, Y, Z, BlueIce), Rng}.

place_geode(Cfg, {X, Y, Z}, Rng, Reg0) ->
    SurfaceY = wg_region:get_height(Reg0, world_surface_wg, X, Z),
    CenterSolid = wg_blocks:is_solid(wg_region:get_block(Reg0, X, Y, Z)),
    case CenterSolid andalso Y < SurfaceY - 5 of
        false ->
            {Reg0, Rng};
        true ->
            Blocks = maps:get(<<"blocks">>, Cfg, #{}),
            Outer = resolve_state(maps:get(<<"outer_layer_provider">>, Blocks, #{<<"Name">> => <<"minecraft:smooth_basalt">>})),
            Middle = resolve_state(maps:get(<<"middle_layer_provider">>, Blocks, #{<<"Name">> => <<"minecraft:calcite">>})),
            Inner = resolve_state(maps:get(<<"inner_layer_provider">>, Blocks, #{<<"Name">> => <<"minecraft:amethyst_block">>})),
            Air = wg_blocks:cave_air(),
            Reg1 = lists:foldl(
                fun({DX, DY, DZ}, RAcc) ->
                    D2 = DX * DX + DY * DY + DZ * DZ,
                    if
                        D2 =< 4 -> wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Air);
                        D2 =< 9 -> wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Inner);
                        D2 =< 16 -> wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Middle);
                        D2 =< 25 -> wg_region:set_block(RAcc, X + DX, Y + DY, Z + DZ, Outer);
                        true -> RAcc
                    end
                end,
                Reg0,
                [{DX, DY, DZ} || DX <- lists:seq(-5, 5), DY <- lists:seq(-5, 5), DZ <- lists:seq(-5, 5)]
            ),
            {Reg1, Rng}
    end.

place_monster_room({X, Y, Z}, Rng0, Reg0) ->
    SurfaceY = wg_region:get_height(Reg0, world_surface_wg, X, Z),
    MinY = wg_region:min_y(Reg0),
    {RXIdx, Rng1} = wg_random:next_int(2, Rng0),
    {RZIdx, Rng2} = wg_random:next_int(2, Rng1),
    RX = RXIdx + 2,
    RZ = RZIdx + 2,
    MinX = -RX - 1,
    MaxX = RX + 1,
    MinZ = -RZ - 1,
    MaxZ = RZ + 1,
    case Y > MinY + 6 andalso Y < SurfaceY - 6 andalso monster_room_valid(X, Y, Z, MinX, MaxX, MinZ, MaxZ, Reg0) of
        false ->
            {Reg0, Rng2};
        true ->
            Cobble = resolve_state(#{<<"Name">> => <<"minecraft:cobblestone">>}),
            Mossy = resolve_state(#{<<"Name">> => <<"minecraft:mossy_cobblestone">>}),
            Spawner = resolve_state(#{<<"Name">> => <<"minecraft:spawner">>}),
            Air = wg_blocks:cave_air(),
            {Reg1, Rng3} = lists:foldl(
                fun({DX, DY, DZ}, {RAcc, RIn}) ->
                    WX = X + DX, WY = Y + DY, WZ = Z + DZ,
                    Cur = wg_region:get_block(RAcc, WX, WY, WZ),
                    Wall = (DX =:= MinX) orelse (DX =:= MaxX) orelse (DY =:= -1) orelse (DZ =:= MinZ) orelse (DZ =:= MaxZ),
                    if
                        DY =:= 4 ->
                            {RAcc, RIn};
                        Wall ->
                            case wg_blocks:is_solid(Cur) of
                                false -> {RAcc, RIn};
                                true ->
                                    {Roll, RNext} = wg_random:next_int(4, RIn),
                                    B = if DY =:= -1 andalso Roll =/= 0 -> Mossy; true -> Cobble end,
                                    {wg_region:set_block(RAcc, WX, WY, WZ, B), RNext}
                            end;
                        true ->
                            case wg_blocks:is_bedrock(Cur) of
                                true -> {RAcc, RIn};
                                false -> {wg_region:set_block(RAcc, WX, WY, WZ, Air), RIn}
                            end
                    end
                end,
                {Reg0, Rng2},
                [{DX, DY, DZ}
                 || DX <- lists:seq(MinX, MaxX),
                    DY <- lists:seq(4, -1, -1),
                    DZ <- lists:seq(MinZ, MaxZ)]
            ),
            {wg_region:set_block(Reg1, X, Y, Z, Spawner), Rng3}
    end.

monster_room_valid(X, Y, Z, MinX, MaxX, MinZ, MaxZ, Reg) ->
    monster_room_scan(MinX, MaxX, -1, 4, MinZ, MaxZ, X, Y, Z, MinX, MaxX, MinZ, MaxZ, Reg, 0).

monster_room_scan(DX, MaxX, _DY, _MaxY, _MinZ, _MaxZ, _X, _Y, _Z, _MnX, _MxX, _MnZ, _MxZ, _Reg, Openings)
  when DX > MaxX ->
    Openings >= 1 andalso Openings =< 5;
monster_room_scan(DX, MaxX, DY, MaxY, MinZ, MaxZ, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings) ->
    case monster_room_scan_y(DY, MaxY, MinZ, MaxZ, DX, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings) of
        invalid -> false;
        Openings1 -> monster_room_scan(DX + 1, MaxX, DY, MaxY, MinZ, MaxZ, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings1)
    end.

monster_room_scan_y(DY, MaxY, _MinZ, _MaxZ, _DX, _X, _Y, _Z, _MnX, _MxX, _MnZ, _MxZ, _Reg, Openings)
  when DY > MaxY ->
    Openings;
monster_room_scan_y(DY, MaxY, MinZ, MaxZ, DX, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings) ->
    case monster_room_scan_z(MinZ, MaxZ, DX, DY, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings) of
        invalid -> invalid;
        Openings1 -> monster_room_scan_y(DY + 1, MaxY, MinZ, MaxZ, DX, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings1)
    end.

monster_room_scan_z(DZ, MaxZ, _DX, _DY, _X, _Y, _Z, _MnX, _MxX, _MnZ, _MxZ, _Reg, Openings)
  when DZ > MaxZ ->
    Openings;
monster_room_scan_z(DZ, MaxZ, DX, DY, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings) ->
    Cur = wg_region:get_block(Reg, X + DX, Y + DY, Z + DZ),
    Solid = wg_blocks:is_solid(Cur),
    IsWall = (DX =:= MnX) orelse (DX =:= MxX) orelse (DZ =:= MnZ) orelse (DZ =:= MxZ),
    IsDoorway = IsWall andalso DY =:= 0 andalso
        wg_blocks:is_air(Cur) andalso
        wg_blocks:is_air(wg_region:get_block(Reg, X + DX, Y + 1, Z + DZ)),
    if
        (DY =:= -1 orelse DY =:= 4) andalso (not Solid) ->
            invalid;
        IsDoorway ->
            if
                Openings >= 5 -> invalid;
                true -> monster_room_scan_z(DZ + 1, MaxZ, DX, DY, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings + 1)
            end;
        true ->
            monster_room_scan_z(DZ + 1, MaxZ, DX, DY, X, Y, Z, MnX, MxX, MnZ, MxZ, Reg, Openings)
    end.

%%====================================================================
%% Seeding & Asset Loading
%%====================================================================

population_seed(WorldSeed, BaseX, BaseZ, true) ->
    Rng0 = wg_random:legacy_from_seed(WorldSeed),
    {A0, Rng1} = wg_random:next_long(Rng0),
    {B0, _} = wg_random:next_long(Rng1),
    ((BaseX * (A0 bor 1)) + (BaseZ * (B0 bor 1))) bxor WorldSeed;
population_seed(WorldSeed, BaseX, BaseZ, false) ->
    Rng0 = wg_random:from_seed(WorldSeed),
    {A0, Rng1} = wg_random:next_long(Rng0),
    {B0, _} = wg_random:next_long(Rng1),
    ((BaseX * (A0 bor 1)) + (BaseZ * (B0 bor 1))) bxor WorldSeed.

decorator_seed(PopSeed, Index, Step) ->
    PopSeed + Index + 10000 * Step.

make_rng(Seed, true) -> wg_random:legacy_from_seed(Seed);
make_rng(Seed, false) -> wg_random:from_seed(Seed).

resolve_dir(Key, Default, Opts) ->
    case maps:find(Key, Opts) of
        {ok, D} when is_list(D); is_binary(D) -> D;
        _ -> Default
    end.

load_json_dir(Dir, Kind) ->
    case filelib:is_dir(Dir) of
        false ->
            throw({invalid_feature_config, {read_feature_dir_failed, Kind, Dir, enoent}});
        true ->
            Files = find_json_files(Dir),
            lists:foldl(
                fun(FilePath, Acc) ->
                    Rel = rel_path(FilePath, Dir),
                    Root = filename:rootname(Rel),
                    Norm = [case C of $\\ -> $/; _ -> C end || C <- Root],
                    Name = binary:copy(unicode:characters_to_binary("minecraft:" ++ Norm)),
                    Json = decode_json_file(FilePath),
                    Acc#{Name => Json}
                end,
                #{},
                Files
            )
    end.

find_json_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:flatmap(
                fun(Entry) ->
                    Path = filename:join(Dir, Entry),
                    case filelib:is_dir(Path) of
                        true -> find_json_files(Path);
                        false ->
                            case filename:extension(Entry) of
                                ".json" -> [Path];
                                _ -> []
                            end
                    end
                end,
                lists:sort(Entries)
            );
        {error, Reason} ->
            throw({invalid_feature_config, {read_feature_dir_failed, Dir, Reason}})
    end.

decode_json_file(FilePath) ->
    case file:read_file(FilePath) of
        {ok, Bin} ->
            try json:decode(Bin) of
                Map when is_map(Map) -> Map;
                Other -> throw({invalid_feature_config, {invalid_feature_json, FilePath, Other}})
            catch
                throw:{invalid_feature_config, _} = Err -> throw(Err);
                Class:Reason -> throw({invalid_feature_config, {feature_json_decode_failed, FilePath, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_feature_config, {read_feature_file_failed, FilePath, Reason}})
    end.

rel_path(Path, BaseDir) ->
    strip_prefix(filename:split(BaseDir), filename:split(Path)).

strip_prefix([H | T1], [H | T2]) -> strip_prefix(T1, T2);
strip_prefix(_, Rest) -> filename:join(Rest).
