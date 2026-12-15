-module(wg_surface).
-moduledoc """
Minecraft 26.2 data-driven surface rule compiler and `surface` stage evaluator.

Compiles `surface_rule` JSON from `registry/worldgen/noise_settings/overworld.json`
into a fast AST supporting all 15 Overworld rule and condition types (including
26.2 `is_3d` noise thresholds for `minecraft:sulfur_caves` and deterministic
`minecraft:bandlands` terracotta strata), then executes a top-down column scan
over `#proto_chunk.sections`.
""".

-export_type([
    surface_system/0,
    rule_ast/0,
    cond_ast/0,
    eval_ctx/0
]).

-export([
    compile/2,
    apply_surface/2,
    eval_rule/2,
    eval_cond/2,
    new_eval_ctx/1,
    rule_ast/1,
    generate_clay_bands/1
]).

-define(MIN_INT, -1000000000).
-define(CLAY_BANDS_SIZE, 192).

-type rule_ast() ::
    {sequence, [rule_ast()]}
    | {condition, cond_ast(), rule_ast()}
    | {block, non_neg_integer()}
    | bandlands.

-type cond_ast() ::
    {not_cond, cond_ast()}
    | {biome_eq, non_neg_integer()}
    | {biome_in, #{non_neg_integer() => true}}
    | {y_above, integer(), integer(), boolean()}
    | {water, integer(), integer(), boolean()}
    | {stone_depth, integer(), boolean(), non_neg_integer(), floor | ceiling}
    | {vertical_gradient, integer(), integer(), wg_random:positional_factory()}
    | {noise_threshold, binary(), wg_normal_noise:normal_noise(), float(), float(), boolean()}
    | above_preliminary_surface
    | steep
    | hole
    | temperature.

-record #wg_surface_system{
    rule :: rule_ast(),
    min_y :: integer(),
    height :: pos_integer(),
    surface_noise :: wg_normal_noise:normal_noise(),
    surface_secondary_noise :: wg_normal_noise:normal_noise(),
    clay_bands_offset_noise :: wg_normal_noise:normal_noise(),
    surface_pos_factory :: wg_random:positional_factory(),
    clay_bands :: tuple()
}.

-record #surface_eval_ctx{
    world_x = 0 :: integer(),
    world_y = 0 :: integer(),
    world_z = 0 :: integer(),
    biome_id = 0 :: non_neg_integer(),
    stone_depth_above = 0 :: non_neg_integer(),
    stone_depth_below = 0 :: non_neg_integer(),
    water_height = ?MIN_INT :: integer(),
    surface_depth = 0 :: integer(),
    surface_secondary = 0.0 :: float(),
    min_surface_level = 0 :: integer(),
    is_steep = false :: boolean(),
    col_noise_cache = #{} :: #{binary() => float()},
    clay_bands_offset_noise :: undefined | wg_normal_noise:normal_noise(),
    clay_bands = {} :: tuple()
}.

-type surface_system() :: #wg_surface_system{}.
-type eval_ctx() :: #surface_eval_ctx{}.

%%====================================================================
%% Compilation API
%%====================================================================

-doc """
Compile a `surface_rule` JSON tree into a `#wg_surface_system{}`.

`Opts` must include `noises`, `pos_factory`, `min_y`, and `height`.
""".
-spec compile(map(), map()) -> surface_system().
compile(SurfaceRuleJson, Opts) when is_map(SurfaceRuleJson), is_map(Opts) ->
    wg_blocks:ensure_initialized(),
    wg_biome_source:ensure_initialized(),
    #{
        noises := Noises,
        pos_factory := PosFactory,
        min_y := MinY,
        height := Height
    } = Opts,
    BiomeResolver = maps:get(biome_resolver, Opts, fun wg_biome_source:biome_id/1),
    RuleAst = compile_rule(SurfaceRuleJson, Noises, PosFactory, MinY, Height, BiomeResolver),
    SurfaceNoise = fetch_noise(<<"minecraft:surface">>, Noises),
    SurfaceSecondaryNoise = fetch_noise(<<"minecraft:surface_secondary">>, Noises),
    ClayBandsOffsetNoise = fetch_noise(<<"minecraft:clay_bands_offset">>, Noises),
    SurfaceRng = wg_random:from_hash_of(PosFactory, <<"minecraft:surface">>),
    {SurfacePosFactory, _} = wg_random:fork_positional(SurfaceRng),
    ClayBandsRng = wg_random:from_hash_of(PosFactory, <<"minecraft:clay_bands">>),
    ClayBands = generate_clay_bands(ClayBandsRng),
    #wg_surface_system{
        rule = RuleAst,
        min_y = MinY,
        height = Height,
        surface_noise = SurfaceNoise,
        surface_secondary_noise = SurfaceSecondaryNoise,
        clay_bands_offset_noise = ClayBandsOffsetNoise,
        surface_pos_factory = SurfacePosFactory,
        clay_bands = ClayBands
    }.

-doc "Generate the 192-entry terracotta strata tuple deterministically from `Rng`.".
-spec generate_clay_bands(wg_random:rng()) -> tuple().
generate_clay_bands(Rng0) ->
    wg_blocks:ensure_initialized(),
    Terracotta = wg_blocks:terracotta(),
    Orange = wg_blocks:state_id(<<"minecraft:orange_terracotta">>, #{}),
    Yellow = wg_blocks:state_id(<<"minecraft:yellow_terracotta">>, #{}),
    Brown = wg_blocks:state_id(<<"minecraft:brown_terracotta">>, #{}),
    Red = wg_blocks:state_id(<<"minecraft:red_terracotta">>, #{}),
    White = wg_blocks:state_id(<<"minecraft:white_terracotta">>, #{}),
    LightGray = wg_blocks:state_id(<<"minecraft:light_gray_terracotta">>, #{}),

    Bands0 = array:new(?CLAY_BANDS_SIZE, [{default, Terracotta}]),
    {Bands1, Rng1} = fill_orange_bands(0, Bands0, Orange, Rng0),
    {Bands2, Rng2} = make_bands(Bands1, 1, Yellow, Rng1),
    {Bands3, Rng3} = make_bands(Bands2, 2, Brown, Rng2),
    {Bands4, Rng4} = make_bands(Bands3, 1, Red, Rng3),
    {WhiteCount, Rng5} = wg_random:next_int(7, Rng4),
    {Bands5, _Rng6} = fill_white_bands(WhiteCount + 9, 0, Bands4, White, LightGray, Rng5),
    list_to_tuple(array:to_list(Bands5)).

%%====================================================================
%% ProtoChunk Surface Application
%%====================================================================

-doc """
Run the `surface` stage over a `#proto_chunk{}`, replacing `DefaultBlock`
(and bedrock floor) according to `#wg_seed_config.surface_rule` while
preserving ore vein blocks placed during the `noise` stage.
""".
-spec apply_surface(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
apply_surface(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{surface_rule = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = surface};
apply_surface(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = surface};
apply_surface(
    #worldgen_records:proto_chunk{
        x = ChunkX,
        z = ChunkZ,
        min_y = MinY,
        max_y = MaxY,
        sections = RawSections,
        biomes = RawBiomes,
        density_grid = DensityGrid
    } = ProtoChunk,
    #worldgen_records:wg_seed_config{
        default_block = DefaultBlock,
        sea_level = SeaLevel,
        surface_rule = #wg_surface_system{
            rule = RuleAst,
            surface_noise = SurfaceNoise,
            surface_secondary_noise = SurfaceSecondaryNoise,
            clay_bands_offset_noise = ClayBandsOffsetNoise,
            clay_bands = ClayBands,
            surface_pos_factory = SurfacePosFactory
        }
    }
) ->
    wg_blocks:ensure_initialized(),
    wg_biome_source:ensure_initialized(),
    Air = wg_blocks:air(),
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    TopNonAirSec = find_top_non_air_sec(MaxSec, MinSec, RawSections),
    case TopNonAirSec < MinSec of
        true ->
            ProtoChunk#worldgen_records:proto_chunk{status = surface};
        false ->
            SurfaceHeights = wg_heightmaps:compute_world_surface_wg_heights(ProtoChunk),
            BiomeLookup = wg_biome_source:build_section_biome_lookup(RawBiomes),
            SecArray = build_section_tuples(MinSec, TopNonAirSec, RawSections, Air),
            BaseX = ChunkX * 16,
            BaseZ = ChunkZ * 16,
            BedrockTopY = MinY + 5,
            BaseCtx = #surface_eval_ctx{
                clay_bands_offset_noise = ClayBandsOffsetNoise,
                clay_bands = ClayBands
            },
            EmptyColsMap = init_sec_col_maps(MinSec, TopNonAirSec, #{}),
            UpdatedSecCols = process_columns(
                0, BaseX, BaseZ, MinY, MinSec, TopNonAirSec,
                DefaultBlock, BedrockTopY, SeaLevel,
                SurfaceNoise, SurfaceSecondaryNoise, SurfacePosFactory,
                DensityGrid, SurfaceHeights, BiomeLookup, SecArray,
                RuleAst, BaseCtx, EmptyColsMap
            ),
            NewSections = rebuild_sections(
                MinSec, TopNonAirSec, MaxSec, UpdatedSecCols, RawSections, Air
            ),
            ProtoChunk#worldgen_records:proto_chunk{
                status = surface,
                sections = NewSections
            }
    end.

%%====================================================================
%% Direct Rule & Condition Evaluation API
%%====================================================================

-doc "Extract the compiled `rule_ast()` from a `#wg_surface_system{}`.".
-spec rule_ast(surface_system()) -> rule_ast().
rule_ast(#wg_surface_system{rule = Rule}) ->
    Rule.

-doc "Build a `#surface_eval_ctx{}` from a map of options (primarily for unit testing).".
-spec new_eval_ctx(map()) -> eval_ctx().
new_eval_ctx(Opts) when is_map(Opts) ->
    #surface_eval_ctx{
        world_x = maps:get(world_x, Opts, 0),
        world_y = maps:get(world_y, Opts, 64),
        world_z = maps:get(world_z, Opts, 0),
        biome_id = maps:get(biome_id, Opts, 0),
        stone_depth_above = maps:get(stone_depth_above, Opts, 1),
        stone_depth_below = maps:get(stone_depth_below, Opts, 1),
        water_height = maps:get(water_height, Opts, ?MIN_INT),
        surface_depth = maps:get(surface_depth, Opts, 3),
        surface_secondary = maps:get(surface_secondary, Opts, 0.0),
        min_surface_level = maps:get(min_surface_level, Opts, 60),
        is_steep = maps:get(is_steep, Opts, false),
        col_noise_cache = maps:get(col_noise_cache, Opts, #{}),
        clay_bands_offset_noise = maps:get(clay_bands_offset_noise, Opts, undefined),
        clay_bands = maps:get(clay_bands, Opts, {})
    }.

-doc "Evaluate a compiled `rule_ast()` against an `eval_ctx()`, returning `{ok, BlockId, Ctx1}` or `{none, Ctx1}`.".
-spec eval_rule(rule_ast(), eval_ctx()) -> {ok, non_neg_integer(), eval_ctx()} | {none, eval_ctx()}.
eval_rule({block, StateId}, Ctx) ->
    {ok, StateId, Ctx};
eval_rule(bandlands, #surface_eval_ctx{
    world_x = WX,
    world_y = WY,
    world_z = WZ,
    clay_bands_offset_noise = OffsetNoise,
    clay_bands = ClayBands
} = Ctx) ->
    Offset = case OffsetNoise of
        undefined -> 0;
        _ -> round(wg_normal_noise:sample(OffsetNoise, float(WX), 0.0, float(WZ)) * 4.0)
    end,
    Size = tuple_size(ClayBands),
    Idx = (((WY + Offset) rem Size) + Size) rem Size,
    {ok, element(Idx + 1, ClayBands), Ctx};
eval_rule({condition, CondAst, ThenRule}, Ctx0) ->
    case eval_cond(CondAst, Ctx0) of
        {true, Ctx1} -> eval_rule(ThenRule, Ctx1);
        {false, Ctx1} -> {none, Ctx1}
    end;
eval_rule({sequence, Rules}, Ctx0) ->
    eval_sequence(Rules, Ctx0).

eval_sequence([], Ctx) ->
    {none, Ctx};
eval_sequence([Rule | Rest], Ctx0) ->
    case eval_rule(Rule, Ctx0) of
        {ok, BlockId, Ctx1} -> {ok, BlockId, Ctx1};
        {none, Ctx1} -> eval_sequence(Rest, Ctx1)
    end.

-doc "Evaluate a compiled `cond_ast()` against an `eval_ctx()`, returning `{boolean(), eval_ctx()}`.".
-spec eval_cond(cond_ast(), eval_ctx()) -> {boolean(), eval_ctx()}.
eval_cond({not_cond, Inner}, Ctx0) ->
    {Res, Ctx1} = eval_cond(Inner, Ctx0),
    {not Res, Ctx1};
eval_cond({biome_eq, TargetId}, #surface_eval_ctx{biome_id = BiomeId} = Ctx) ->
    {BiomeId =:= TargetId, Ctx};
eval_cond({biome_in, TargetSet}, #surface_eval_ctx{biome_id = BiomeId} = Ctx) ->
    {maps:is_key(BiomeId, TargetSet), Ctx};
eval_cond({y_above, AnchorY, SurfaceDepthMult, AddStoneDepth}, #surface_eval_ctx{
    world_y = WY,
    stone_depth_above = DepthAbove,
    surface_depth = SurfDepth
} = Ctx) ->
    Y = WY + (case AddStoneDepth of true -> DepthAbove; false -> 0 end),
    {Y >= AnchorY + SurfDepth * SurfaceDepthMult, Ctx};
eval_cond({water, Offset, SurfaceDepthMult, AddStoneDepth}, #surface_eval_ctx{
    world_y = WY,
    stone_depth_above = DepthAbove,
    water_height = WaterHeight,
    surface_depth = SurfDepth
} = Ctx) ->
    Res = if
        WaterHeight =:= ?MIN_INT ->
            true;
        true ->
            Y = WY + (case AddStoneDepth of true -> DepthAbove; false -> 0 end),
            Y >= WaterHeight + Offset + SurfDepth * SurfaceDepthMult
    end,
    {Res, Ctx};
eval_cond({stone_depth, Offset, AddSurfDepth, SecondaryRange, SurfaceType}, #surface_eval_ctx{
    stone_depth_above = DepthAbove,
    stone_depth_below = DepthBelow,
    surface_depth = SurfDepth,
    surface_secondary = SurfSec
} = Ctx) ->
    Depth = case SurfaceType of
        floor -> DepthAbove;
        ceiling -> DepthBelow
    end,
    SurfAdd = case AddSurfDepth of
        true -> SurfDepth;
        false -> 0
    end,
    SecAdd = case SecondaryRange of
        0 -> 0;
        _ -> trunc(clamped_map(SurfSec, -0.5, 0.5, 0.0, float(SecondaryRange)))
    end,
    {Depth =< 1 + Offset + SurfAdd + SecAdd, Ctx};
eval_cond({vertical_gradient, TrueY, FalseY, GradPF}, #surface_eval_ctx{
    world_x = WX,
    world_y = WY,
    world_z = WZ
} = Ctx) ->
    Res = if
        WY =< TrueY ->
            true;
        WY >= FalseY ->
            false;
        true ->
            Prob = float(FalseY - WY) / float(FalseY - TrueY),
            Rng = wg_random:at(GradPF, WX, WY, WZ),
            {F, _} = wg_random:next_float(Rng),
            F < Prob
    end,
    {Res, Ctx};
eval_cond({noise_threshold, NoiseName, Noise, MinT, MaxT, false}, #surface_eval_ctx{
    world_x = WX,
    world_z = WZ,
    col_noise_cache = Cache
} = Ctx) ->
    {Val, Cache1} = case maps:find(NoiseName, Cache) of
        {ok, Cached} ->
            {Cached, Cache};
        error ->
            V = wg_normal_noise:sample(Noise, float(WX), 0.0, float(WZ)),
            {V, Cache#{NoiseName => V}}
    end,
    {Val >= MinT andalso Val =< MaxT, Ctx#surface_eval_ctx{col_noise_cache = Cache1}};
eval_cond({noise_threshold, _NoiseName, Noise, MinT, MaxT, true}, #surface_eval_ctx{
    world_x = WX,
    world_y = WY,
    world_z = WZ
} = Ctx) ->
    Val = wg_normal_noise:sample(Noise, float(WX), float(WY), float(WZ)),
    {Val >= MinT andalso Val =< MaxT, Ctx};
eval_cond(above_preliminary_surface, #surface_eval_ctx{
    world_y = WY,
    min_surface_level = MinSurfaceLevel
} = Ctx) ->
    {WY >= MinSurfaceLevel, Ctx};
eval_cond(steep, #surface_eval_ctx{is_steep = IsSteep} = Ctx) ->
    {IsSteep, Ctx};
eval_cond(hole, #surface_eval_ctx{surface_depth = SurfDepth} = Ctx) ->
    {SurfDepth =< 0, Ctx};
eval_cond(temperature, #surface_eval_ctx{
    biome_id = BiomeId,
    world_x = WX,
    world_y = WY,
    world_z = WZ
} = Ctx) ->
    {wg_biome_source:cold_enough_to_snow(BiomeId, WX, WY, WZ), Ctx}.

%%====================================================================
%% Column Scan Helpers
%%====================================================================

process_columns(
    256, _BaseX, _BaseZ, _MinY, _MinSec, _TopSec,
    _DefaultBlock, _BedrockTopY, _SeaLevel,
    _SurfNoise, _SurfSecNoise, _SurfPF,
    _Grid, _SurfHeights, _BiomeLookup, _SecArray,
    _RuleAst, _BaseCtx, SecColsAcc
) ->
    SecColsAcc;
process_columns(
    ColIdx, BaseX, BaseZ, MinY, MinSec, TopSec,
    DefaultBlock, BedrockTopY, SeaLevel,
    SurfNoise, SurfSecNoise, SurfPF,
    Grid, SurfHeights, BiomeLookup, SecArray,
    RuleAst, BaseCtx, SecColsAcc0
) ->
    LX = ColIdx band 15,
    LZ = ColIdx bsr 4,
    WX = BaseX + LX,
    WZ = BaseZ + LZ,
    {RandD, _} = wg_random:next_double(wg_random:at(SurfPF, WX, 0, WZ)),
    SurfDepth = trunc(wg_normal_noise:sample(SurfNoise, float(WX), 0.0, float(WZ)) * 2.75 + 3.0 + RandD * 0.25),
    SurfSec = wg_normal_noise:sample(SurfSecNoise, float(WX), 0.0, float(WZ)),
    PrelimY = sample_prelim_surface(Grid, LX, LZ, SeaLevel),
    MinSurfaceLevel = trunc(PrelimY) + SurfDepth - 8,
    IsSteep = is_column_steep(LX, LZ, SurfHeights),
    ColCtx = BaseCtx#surface_eval_ctx{
        world_x = WX,
        world_z = WZ,
        surface_depth = SurfDepth,
        surface_secondary = SurfSec,
        min_surface_level = MinSurfaceLevel,
        is_steep = IsSteep,
        col_noise_cache = #{}
    },
    SecColsAcc1 = scan_column_sections(
        TopSec, MinSec, ColIdx, LX, LZ, MinY,
        DefaultBlock, BedrockTopY,
        BiomeLookup, SecArray, RuleAst,
        0, ?MIN_INT, undefined, ColCtx, SecColsAcc0
    ),
    process_columns(
        ColIdx + 1, BaseX, BaseZ, MinY, MinSec, TopSec,
        DefaultBlock, BedrockTopY, SeaLevel,
        SurfNoise, SurfSecNoise, SurfPF,
        Grid, SurfHeights, BiomeLookup, SecArray,
        RuleAst, BaseCtx, SecColsAcc1
    ).

scan_column_sections(
    SecIdx, MinSec, _ColIdx, _LX, _LZ, _MinY,
    _DefaultBlock, _BedrockTopY,
    _BiomeLookup, _SecArray, _RuleAst,
    _StoneAbove, _WaterH, _RunBottomY, _Ctx, SecColsAcc
) when SecIdx < MinSec ->
    SecColsAcc;
scan_column_sections(
    SecIdx, MinSec, ColIdx, LX, LZ, MinY,
    DefaultBlock, BedrockTopY,
    BiomeLookup, SecArray, RuleAst,
    StoneAbove0, WaterH0, RunBottomY0, Ctx0, SecColsAcc0
) ->
    SecEntry = element(SecIdx - MinSec + 1, SecArray),
    SecMinY = SecIdx bsl 4,
    {ColTuple, StoneAbove1, WaterH1, RunBottomY1, Ctx1} = case SecEntry of
        {uniform, BlockId} when BlockId =/= DefaultBlock, SecMinY >= BedrockTopY ->
            Flags = wg_blocks:flags(BlockId),
            IsAir = (Flags band 16#01) =/= 0,
            IsFluid = (Flags band 16#08) =/= 0,
            if
                IsAir ->
                    {{uniform, BlockId}, 0, ?MIN_INT, undefined, Ctx0};
                IsFluid ->
                    NewWaterH = case WaterH0 of
                        ?MIN_INT -> SecMinY + 16;
                        _ -> WaterH0
                    end,
                    {{uniform, BlockId}, 0, NewWaterH, undefined, Ctx0};
                true ->
                    %% Uniform non-default solid block (rare)
                    {{uniform, BlockId}, StoneAbove0 + 16, WaterH0, RunBottomY0, Ctx0}
            end;
        _ ->
            {Blocks16, SA1, WH1, RBY1, C1} = scan_section_y(
                15, SecIdx, SecMinY, SecEntry, ColIdx, LX, LZ, MinY, MinSec,
                DefaultBlock, BedrockTopY, BiomeLookup, SecArray, RuleAst,
                StoneAbove0, WaterH0, RunBottomY0, Ctx0, []
            ),
            {list_to_tuple(Blocks16), SA1, WH1, RBY1, C1}
    end,
    SecCols = maps:get(SecIdx, SecColsAcc0),
    SecColsAcc1 = SecColsAcc0#{SecIdx => [ColTuple | SecCols]},
    scan_column_sections(
        SecIdx - 1, MinSec, ColIdx, LX, LZ, MinY,
        DefaultBlock, BedrockTopY,
        BiomeLookup, SecArray, RuleAst,
        StoneAbove1, WaterH1, RunBottomY1, Ctx1, SecColsAcc1
    ).

scan_section_y(
    -1, _SecIdx, _SecMinY, _SecEntry, _ColIdx, _LX, _LZ, _MinY, _MinSec,
    _DefaultBlock, _BedrockTopY, _BiomeLookup, _SecArray, _RuleAst,
    StoneAbove, WaterH, RunBottomY, Ctx, Acc
) ->
    {Acc, StoneAbove, WaterH, RunBottomY, Ctx};
scan_section_y(
    LocalY, SecIdx, SecMinY, SecEntry, ColIdx, LX, LZ, MinY, MinSec,
    DefaultBlock, BedrockTopY, BiomeLookup, SecArray, RuleAst,
    StoneAbove0, WaterH0, RunBottomY0, Ctx0, Acc
) ->
    WorldY = SecMinY + LocalY,
    OldBlock = get_block_in_sec_entry(SecEntry, ColIdx, LocalY),
    Flags = wg_blocks:flags(OldBlock),
    IsAir = (Flags band 16#01) =/= 0,
    if
        IsAir ->
            scan_section_y(
                LocalY - 1, SecIdx, SecMinY, SecEntry, ColIdx, LX, LZ, MinY, MinSec,
                DefaultBlock, BedrockTopY, BiomeLookup, SecArray, RuleAst,
                0, ?MIN_INT, undefined, Ctx0, [OldBlock | Acc]
            );
        (Flags band 16#08) =/= 0 ->
            WaterH1 = case WaterH0 of
                ?MIN_INT -> WorldY + 1;
                _ -> WaterH0
            end,
            scan_section_y(
                LocalY - 1, SecIdx, SecMinY, SecEntry, ColIdx, LX, LZ, MinY, MinSec,
                DefaultBlock, BedrockTopY, BiomeLookup, SecArray, RuleAst,
                0, WaterH1, undefined, Ctx0, [OldBlock | Acc]
            );
        true ->
            StoneAbove1 = StoneAbove0 + 1,
            RunBottomY1 = case RunBottomY0 of
                undefined -> find_run_bottom_y(WorldY - 1, ColIdx, MinY, MinSec, SecArray);
                Existing -> Existing
            end,
            StoneBelow = WorldY - RunBottomY1 + 1,
            {NewBlock, Ctx1} = case OldBlock =:= DefaultBlock orelse WorldY < BedrockTopY of
                true ->
                    BiomeId = wg_biome_source:get_biome_at_block(BiomeLookup, LX, WorldY, LZ),
                    EvalCtx = Ctx0#surface_eval_ctx{
                        world_y = WorldY,
                        biome_id = BiomeId,
                        stone_depth_above = StoneAbove1,
                        stone_depth_below = StoneBelow,
                        water_height = WaterH0
                    },
                    case eval_rule(RuleAst, EvalCtx) of
                        {ok, Replaced, NextCtx} -> {Replaced, NextCtx};
                        {none, NextCtx} -> {OldBlock, NextCtx}
                    end;
                false ->
                    {OldBlock, Ctx0}
            end,
            scan_section_y(
                LocalY - 1, SecIdx, SecMinY, SecEntry, ColIdx, LX, LZ, MinY, MinSec,
                DefaultBlock, BedrockTopY, BiomeLookup, SecArray, RuleAst,
                StoneAbove1, WaterH0, RunBottomY1, Ctx1, [NewBlock | Acc]
            )
    end.

find_run_bottom_y(WorldY, _ColIdx, MinY, _MinSec, _SecArray) when WorldY < MinY ->
    MinY;
find_run_bottom_y(WorldY, ColIdx, MinY, MinSec, SecArray) ->
    SecIdx = WorldY bsr 4,
    SecEntry = element(SecIdx - MinSec + 1, SecArray),
    case SecEntry of
        {uniform, BlockId} ->
            case is_non_solid_surface_break(BlockId) of
                true -> WorldY + 1;
                false -> find_run_bottom_y((SecIdx bsl 4) - 1, ColIdx, MinY, MinSec, SecArray)
            end;
        Tuple ->
            LocalY = WorldY band 15,
            BlockId = element(ColIdx + (LocalY bsl 8) + 1, Tuple),
            case is_non_solid_surface_break(BlockId) of
                true -> WorldY + 1;
                false -> find_run_bottom_y(WorldY - 1, ColIdx, MinY, MinSec, SecArray)
            end
    end.

-compile({inline, [is_non_solid_surface_break/1, get_block_in_sec_entry/3]}).

is_non_solid_surface_break(BlockId) ->
    (wg_blocks:flags(BlockId) band (16#01 bor 16#08)) =/= 0.

get_block_in_sec_entry({uniform, BlockId}, _ColIdx, _LocalY) ->
    BlockId;
get_block_in_sec_entry(Tuple, ColIdx, LocalY) ->
    element(ColIdx + (LocalY bsl 8) + 1, Tuple).

is_column_steep(LX, LZ, SurfHeights) ->
    XN = max(0, LX - 1),
    XP = min(15, LX + 1),
    ZN = max(0, LZ - 1),
    ZP = min(15, LZ + 1),
    HN = element(LX + (ZN bsl 4) + 1, SurfHeights),
    HS = element(LX + (ZP bsl 4) + 1, SurfHeights),
    HW = element(XN + (LZ bsl 4) + 1, SurfHeights),
    HE = element(XP + (LZ bsl 4) + 1, SurfHeights),
    abs(HS - HN) >= 4 orelse abs(HE - HW) >= 4.

sample_prelim_surface(undefined, _LX, _LZ, SeaLevel) ->
    float(SeaLevel);
sample_prelim_surface(
    #worldgen_records:wg_density_grid{cell_width = CellW} = Grid,
    LX,
    LZ,
    _SeaLevel
) ->
    CX = LX div CellW,
    CZ = LZ div CellW,
    FX = (LX rem CellW) / CellW,
    FZ = (LZ rem CellW) / CellW,
    P00 = wg_noise_chunk:get_preliminary_surface(Grid, CX, CZ),
    P10 = wg_noise_chunk:get_preliminary_surface(Grid, CX + 1, CZ),
    P01 = wg_noise_chunk:get_preliminary_surface(Grid, CX, CZ + 1),
    P11 = wg_noise_chunk:get_preliminary_surface(Grid, CX + 1, CZ + 1),
    X0 = P00 + FX * (P10 - P00),
    X1 = P01 + FX * (P11 - P01),
    X0 + FZ * (X1 - X0).

find_top_non_air_sec(SecIdx, MinSec, _RawSections) when SecIdx < MinSec ->
    MinSec - 1;
find_top_non_air_sec(SecIdx, MinSec, RawSections) ->
    case maps:find(SecIdx, RawSections) of
        error ->
            find_top_non_air_sec(SecIdx - 1, MinSec, RawSections);
        {ok, {uniform, Id}} ->
            case wg_blocks:is_air(Id) of
                true -> find_top_non_air_sec(SecIdx - 1, MinSec, RawSections);
                false -> SecIdx
            end;
        {ok, List} when is_list(List) ->
            SecIdx
    end.

build_section_tuples(MinSec, TopSec, RawSections, Air) ->
    Entries = [
        case maps:find(SecIdx, RawSections) of
            error -> {uniform, Air};
            {ok, {uniform, Id}} -> {uniform, Id};
            {ok, List} when is_list(List) -> list_to_tuple(List)
        end
        || SecIdx <- lists:seq(MinSec, TopSec)
    ],
    list_to_tuple(Entries).

init_sec_col_maps(SecIdx, TopSec, Acc) when SecIdx > TopSec ->
    Acc;
init_sec_col_maps(SecIdx, TopSec, Acc) ->
    init_sec_col_maps(SecIdx + 1, TopSec, Acc#{SecIdx => []}).

rebuild_sections(MinSec, TopSec, MaxSec, UpdatedSecCols, RawSections, Air) ->
    ActiveMap = lists:foldl(
        fun(SecIdx, Acc) ->
            ColsRev = maps:get(SecIdx, UpdatedSecCols),
            ColsTuple = list_to_tuple(lists:reverse(ColsRev)),
            SectionBlocks = transpose_section(ColsTuple),
            Acc#{SecIdx => SectionBlocks}
        end,
        #{},
        lists:seq(MinSec, TopSec)
    ),
    lists:foldl(
        fun(SecIdx, Acc) ->
            Existing = maps:get(SecIdx, RawSections, {uniform, Air}),
            Acc#{SecIdx => Existing}
        end,
        ActiveMap,
        lists:seq(TopSec + 1, MaxSec)
    ).

transpose_section(ColsTuple) ->
    case check_all_uniform_cols(1, ColsTuple, undefined) of
        {uniform, BlockId} ->
            {uniform, BlockId};
        mixed ->
            %% Emit in Y -> Z -> X order matching index = X + (Z bsl 4) + (Y bsl 8).
            List = [
                case element(ColIdx, ColsTuple) of
                    {uniform, B} -> B;
                    ColTuple -> element(Y + 1, ColTuple)
                end
                || Y <- lists:seq(0, 15),
                   ColIdx <- lists:seq(1, 256)
            ],
            collapse_if_uniform(List)
    end.

check_all_uniform_cols(257, _ColsTuple, BlockId) ->
    {uniform, BlockId};
check_all_uniform_cols(ColIdx, ColsTuple, Acc) ->
    case element(ColIdx, ColsTuple) of
        {uniform, B} when Acc =:= undefined; Acc =:= B ->
            check_all_uniform_cols(ColIdx + 1, ColsTuple, B);
        _ ->
            mixed
    end.

collapse_if_uniform([First | Rest] = List) ->
    case all_equal(Rest, First) of
        true -> {uniform, First};
        false -> List
    end.

all_equal([], _V) -> true;
all_equal([V | Rest], V) -> all_equal(Rest, V);
all_equal(_, _) -> false.

%%====================================================================
%% Compiler & Clay Band Helpers
%%====================================================================

compile_rule(#{<<"type">> := <<"minecraft:sequence">>, <<"sequence">> := Seq}, Noises, PF, MinY, H, BR)
  when is_list(Seq) ->
    {sequence, [compile_rule(R, Noises, PF, MinY, H, BR) || R <- Seq]};
compile_rule(#{<<"type">> := <<"minecraft:condition">>, <<"if_true">> := Cond, <<"then_run">> := Then}, Noises, PF, MinY, H, BR) ->
    {condition, compile_cond(Cond, Noises, PF, MinY, H, BR), compile_rule(Then, Noises, PF, MinY, H, BR)};
compile_rule(#{<<"type">> := <<"minecraft:block">>, <<"result_state">> := #{<<"Name">> := Name} = RS}, _Noises, _PF, _MinY, _H, _BR) ->
    Props = maps:get(<<"Properties">>, RS, #{}),
    {block, wg_blocks:state_id(Name, Props)};
compile_rule(#{<<"type">> := <<"minecraft:bandlands">>}, _Noises, _PF, _MinY, _H, _BR) ->
    bandlands;
compile_rule(Other, _Noises, _PF, _MinY, _H, _BR) ->
    error({unsupported_surface_rule, Other}).

compile_cond(#{<<"type">> := <<"minecraft:not">>, <<"invert">> := Inner}, Noises, PF, MinY, H, BR) ->
    {not_cond, compile_cond(Inner, Noises, PF, MinY, H, BR)};
compile_cond(#{<<"type">> := <<"minecraft:biome">>, <<"biome_is">> := Biome}, _Noises, _PF, _MinY, _H, BR)
  when is_binary(Biome) ->
    {biome_eq, BR(Biome)};
compile_cond(#{<<"type">> := <<"minecraft:biome">>, <<"biome_is">> := [Biome]}, _Noises, _PF, _MinY, _H, BR)
  when is_binary(Biome) ->
    {biome_eq, BR(Biome)};
compile_cond(#{<<"type">> := <<"minecraft:biome">>, <<"biome_is">> := Biomes}, _Noises, _PF, _MinY, _H, BR)
  when is_list(Biomes) ->
    Set = lists:foldl(fun(B, Acc) -> Acc#{BR(B) => true} end, #{}, Biomes),
    {biome_in, Set};
compile_cond(#{
    <<"type">> := <<"minecraft:y_above">>,
    <<"anchor">> := Anchor,
    <<"surface_depth_multiplier">> := Mult,
    <<"add_stone_depth">> := AddStoneDepth
}, _Noises, _PF, MinY, H, _BR) ->
    {y_above, resolve_anchor(Anchor, MinY, H), Mult, AddStoneDepth};
compile_cond(#{
    <<"type">> := <<"minecraft:water">>,
    <<"offset">> := Offset,
    <<"surface_depth_multiplier">> := Mult,
    <<"add_stone_depth">> := AddStoneDepth
}, _Noises, _PF, _MinY, _H, _BR) ->
    {water, Offset, Mult, AddStoneDepth};
compile_cond(#{
    <<"type">> := <<"minecraft:stone_depth">>,
    <<"offset">> := Offset,
    <<"add_surface_depth">> := AddSurfDepth,
    <<"secondary_depth_range">> := SecRange,
    <<"surface_type">> := SurfTypeBin
}, _Noises, _PF, _MinY, _H, _BR) ->
    SurfType = case SurfTypeBin of
        <<"floor">> -> floor;
        <<"ceiling">> -> ceiling;
        Other -> error({invalid_stone_depth_surface_type, Other})
    end,
    {stone_depth, Offset, AddSurfDepth, SecRange, SurfType};
compile_cond(#{
    <<"type">> := <<"minecraft:vertical_gradient">>,
    <<"random_name">> := RandName,
    <<"true_at_and_below">> := TrueAnchor,
    <<"false_at_and_above">> := FalseAnchor
}, _Noises, PF, MinY, H, _BR) ->
    TrueY = resolve_anchor(TrueAnchor, MinY, H),
    FalseY = resolve_anchor(FalseAnchor, MinY, H),
    GradRng = wg_random:from_hash_of(PF, RandName),
    {GradPF, _} = wg_random:fork_positional(GradRng),
    {vertical_gradient, TrueY, FalseY, GradPF};
compile_cond(#{
    <<"type">> := <<"minecraft:noise_threshold">>,
    <<"noise">> := NoiseName,
    <<"min_threshold">> := MinT,
    <<"max_threshold">> := MaxT
} = Node, Noises, _PF, _MinY, _H, _BR) ->
    Noise = fetch_noise(NoiseName, Noises),
    Is3D = maps:get(<<"is_3d">>, Node, false),
    {noise_threshold, NoiseName, Noise, float(MinT), float(MaxT), Is3D};
compile_cond(#{<<"type">> := <<"minecraft:above_preliminary_surface">>}, _Noises, _PF, _MinY, _H, _BR) ->
    above_preliminary_surface;
compile_cond(#{<<"type">> := <<"minecraft:steep">>}, _Noises, _PF, _MinY, _H, _BR) ->
    steep;
compile_cond(#{<<"type">> := <<"minecraft:hole">>}, _Noises, _PF, _MinY, _H, _BR) ->
    hole;
compile_cond(#{<<"type">> := <<"minecraft:temperature">>}, _Noises, _PF, _MinY, _H, _BR) ->
    temperature;
compile_cond(Other, _Noises, _PF, _MinY, _H, _BR) ->
    error({unsupported_surface_condition, Other}).

resolve_anchor(#{<<"absolute">> := Y}, _MinY, _H) when is_integer(Y) ->
    Y;
resolve_anchor(#{<<"above_bottom">> := Off}, MinY, _H) when is_integer(Off) ->
    MinY + Off;
resolve_anchor(#{<<"below_top">> := Off}, MinY, H) when is_integer(Off) ->
    MinY + H - 1 - Off;
resolve_anchor(Other, _MinY, _H) ->
    error({invalid_vertical_anchor, Other}).

fetch_noise(Name, Noises) ->
    case maps:find(Name, Noises) of
        {ok, Noise} -> Noise;
        error -> error({missing_surface_noise, Name})
    end.

fill_orange_bands(Idx, Bands, _Orange, Rng) when Idx >= ?CLAY_BANDS_SIZE ->
    {Bands, Rng};
fill_orange_bands(Idx, Bands0, Orange, Rng0) ->
    {Step, Rng1} = wg_random:next_int(5, Rng0),
    Idx1 = Idx + Step + 1,
    Bands1 = if
        Idx1 < ?CLAY_BANDS_SIZE -> array:set(Idx1, Orange, Bands0);
        true -> Bands0
    end,
    fill_orange_bands(Idx1 + 1, Bands1, Orange, Rng1).

make_bands(Bands0, BaseWidth, Color, Rng0) ->
    {Count0, Rng1} = wg_random:next_int(3, Rng0),
    make_bands_loop(Count0 + 4, Bands0, BaseWidth, Color, Rng1).

make_bands_loop(0, Bands, _BaseWidth, _Color, Rng) ->
    {Bands, Rng};
make_bands_loop(Rem, Bands0, BaseWidth, Color, Rng0) ->
    {WidthOff, Rng1} = wg_random:next_int(2, Rng0),
    Width = BaseWidth + WidthOff,
    {Start, Rng2} = wg_random:next_int(?CLAY_BANDS_SIZE, Rng1),
    Bands1 = paint_band(Start, Start + Width, Bands0, Color),
    make_bands_loop(Rem - 1, Bands1, BaseWidth, Color, Rng2).

paint_band(Idx, EndIdx, Bands, _Color) when Idx >= EndIdx; Idx >= ?CLAY_BANDS_SIZE ->
    Bands;
paint_band(Idx, EndIdx, Bands0, Color) ->
    paint_band(Idx + 1, EndIdx, array:set(Idx, Color, Bands0), Color).

fill_white_bands(0, _Idx, Bands, _White, _LightGray, Rng) ->
    {Bands, Rng};
fill_white_bands(Rem, Idx0, Bands0, White, LightGray, Rng0) ->
    {Step, Rng1} = wg_random:next_int(16, Rng0),
    Idx1 = Idx0 + Step + 4,
    case Idx1 < ?CLAY_BANDS_SIZE of
        false ->
            {Bands0, Rng1};
        true ->
            Bands1 = array:set(Idx1, White, Bands0),
            {Extra, Rng2} = wg_random:next_boolean(Rng1),
            Bands2 = case Extra andalso Idx1 - 1 >= 0 of
                true -> array:set(Idx1 - 1, LightGray, Bands1);
                false -> Bands1
            end,
            {Extra2, Rng3} = wg_random:next_boolean(Rng2),
            Bands3 = case Extra2 andalso Idx1 + 1 < ?CLAY_BANDS_SIZE of
                true -> array:set(Idx1 + 1, LightGray, Bands2);
                false -> Bands2
            end,
            fill_white_bands(Rem - 1, Idx1 + 1, Bands3, White, LightGray, Rng3)
    end.

-compile({inline, [clamped_map/5]}).

clamped_map(Val, InMin, InMax, OutMin, OutMax) ->
    if
        Val =< InMin -> OutMin;
        Val >= InMax -> OutMax;
        true -> OutMin + ((Val - InMin) / (InMax - InMin)) * (OutMax - OutMin)
    end.
