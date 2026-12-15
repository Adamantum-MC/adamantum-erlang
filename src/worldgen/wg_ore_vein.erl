-module(wg_ore_vein).
-moduledoc """
Minecraft 26.2 large ore vein generator (`OreVeinifier`).

Evaluates `vein_toggle`, `vein_ridged`, and `vein_gap` noise channels to
place copper veins (`Y` in `0..50`, `granite` + `copper_ore` /
`raw_copper_block`) and deep iron veins (`Y` in `-60..-8`, `tuff` +
`deepslate_iron_ore` / `raw_iron_block`) within solid terrain.
""".

-export_type([vein_state/0]).

-export([
    new/3,
    section_has_veins/2,
    sample_block/5
]).

-define(VEININESS_THRESHOLD, 0.4).
-define(EDGE_ROUNDOFF_BEGIN, 20.0).
-define(MAX_EDGE_ROUNDOFF, 0.2).
-define(VEIN_SOLIDNESS, 0.7).
-define(MIN_RICHNESS, 0.1).
-define(MAX_RICHNESS, 0.3).
-define(MAX_RICHNESS_THRESHOLD, 0.6).
-define(CHANCE_OF_RAW_ORE_BLOCK, 0.02).
-define(SKIP_ORE_IF_GAP_NOISE_IS_BELOW, -0.3).

-define(COPPER_MIN_Y, 0).
-define(COPPER_MAX_Y, 50).
-define(IRON_MIN_Y, -60).
-define(IRON_MAX_Y, -8).

-record #vein_state{
    base_x :: integer(),
    base_z :: integer(),
    grid :: #worldgen_records:wg_density_grid{},
    toggle_bin :: binary(),
    ridged_bin :: binary(),
    gap_bin :: binary(),
    noise_router :: undefined | #worldgen_records:wg_noise_router{},
    vein_pos_factory :: wg_random:positional_factory(),
    copper_ore :: non_neg_integer(),
    raw_copper :: non_neg_integer(),
    granite :: non_neg_integer(),
    iron_ore :: non_neg_integer(),
    raw_iron :: non_neg_integer(),
    tuff :: non_neg_integer()
}.

-type vein_state() :: #vein_state{}.

%%====================================================================
%% Public API
%%====================================================================

-doc "Initialize a chunk-local ore veinifier from `#wg_seed_config{}`, `#wg_density_grid{}`, and `#wg_aquifer_inputs{}`.".
-spec new(
    #worldgen_records:wg_seed_config{},
    #worldgen_records:wg_density_grid{},
    #worldgen_records:wg_aquifer_inputs{}
) -> vein_state().
new(
    #worldgen_records:wg_seed_config{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        noise_router = NoiseRouter
    },
    #worldgen_records:wg_density_grid{chunk_x = ChunkX, chunk_z = ChunkZ} = Grid,
    #worldgen_records:wg_aquifer_inputs{
        vein_toggle = ToggleBin,
        vein_ridged = RidgedBin,
        vein_gap = GapBin
    }
) ->
    RootRng = case LegacyRandom of
        true -> wg_random:legacy_from_seed(Seed);
        false -> wg_random:from_seed(Seed)
    end,
    {PosFactory0, _} = wg_random:fork_positional(RootRng),
    OreRng = wg_random:from_hash_of(PosFactory0, <<"minecraft:ore">>),
    {VeinPosFactory, _} = wg_random:fork_positional(OreRng),
    #vein_state{
        base_x = ChunkX * 16,
        base_z = ChunkZ * 16,
        grid = Grid,
        toggle_bin = ToggleBin,
        ridged_bin = RidgedBin,
        gap_bin = GapBin,
        noise_router = NoiseRouter,
        vein_pos_factory = VeinPosFactory,
        copper_ore = wg_blocks:copper_ore(),
        raw_copper = wg_blocks:raw_copper_block(),
        granite = wg_blocks:granite(),
        iron_ore = wg_blocks:deepslate_iron_ore(),
        raw_iron = wg_blocks:raw_iron_block(),
        tuff = wg_blocks:tuff()
    }.

-doc """
Fast section-level rejection check for ore veins.

Returns `false` if section `SecIdx` lies outside `[-60, 50]` or if every
`vein_toggle` cell corner overlapping the section has `abs(Toggle) < 0.4`.
""".
-spec section_has_veins(vein_state(), integer()) -> boolean().
section_has_veins(#vein_state{toggle_bin = <<>>}, _SecIdx) ->
    false;
section_has_veins(
    #vein_state{
        grid = #worldgen_records:wg_density_grid{
            min_y = MinY,
            cell_height = CellH,
            corner_count_xz = CornerXZ,
            corner_count_y = CornerY
        } = Grid,
        toggle_bin = ToggleBin
    },
    SecIdx
) ->
    SecMinY = SecIdx bsl 4,
    SecMaxY = SecMinY + 15,
    case (SecMaxY < ?IRON_MIN_Y) orelse (SecMinY > ?COPPER_MAX_Y) of
        true ->
            false;
        false ->
            CYMin = max(0, (SecMinY - MinY) div CellH),
            CYMax = min(CornerY - 1, ((SecMaxY - MinY) div CellH) + 1),
            any_corner_above_threshold(0, CornerXZ, CYMin, CYMax, ToggleBin, Grid)
    end.

-doc """
Sample the block ID at a solid (`Density > 0.0`) voxel `{LocalX, WorldY, LocalZ}`.

Returns `DefaultBlock` if outside ore vein regions, or the copper/iron vein
filler, ore, or raw ore block.
""".
-spec sample_block(
    vein_state(),
    0..15,
    integer(),
    0..15,
    non_neg_integer()
) -> non_neg_integer().
sample_block(_State, _LocalX, WorldY, _LocalZ, DefaultBlock)
  when WorldY < ?IRON_MIN_Y; WorldY > ?COPPER_MAX_Y ->
    DefaultBlock;
sample_block(#vein_state{toggle_bin = <<>>}, _LocalX, _WorldY, _LocalZ, DefaultBlock) ->
    DefaultBlock;
sample_block(
    #vein_state{
        base_x = BaseX,
        base_z = BaseZ,
        grid = Grid,
        toggle_bin = ToggleBin,
        ridged_bin = RidgedBin,
        gap_bin = GapBin,
        noise_router = NoiseRouter,
        vein_pos_factory = PosFactory,
        copper_ore = CopperOre,
        raw_copper = RawCopper,
        granite = Granite,
        iron_ore = IronOre,
        raw_iron = RawIron,
        tuff = Tuff
    },
    LocalX,
    WorldY,
    LocalZ,
    DefaultBlock
) ->
    Toggle = wg_noise_chunk:sample_grid_value(ToggleBin, Grid, LocalX, WorldY, LocalZ),
    {VeinMinY, VeinMaxY, OreBlock, RawOreBlock, FillerBlock} = if
        Toggle > 0.0 ->
            {?COPPER_MIN_Y, ?COPPER_MAX_Y, CopperOre, RawCopper, Granite};
        true ->
            {?IRON_MIN_Y, ?IRON_MAX_Y, IronOre, RawIron, Tuff}
    end,
    if
        WorldY < VeinMinY; WorldY > VeinMaxY ->
            DefaultBlock;
        true ->
            DistToEdge = min(VeinMaxY - WorldY, WorldY - VeinMinY),
            EdgeRoundoff = clamped_map(float(DistToEdge), 0.0, ?EDGE_ROUNDOFF_BEGIN, -?MAX_EDGE_ROUNDOFF, 0.0),
            AbsToggle = abs(Toggle),
            if
                AbsToggle + EdgeRoundoff < ?VEININESS_THRESHOLD ->
                    DefaultBlock;
                true ->
                    WorldX = BaseX + LocalX,
                    WorldZ = BaseZ + LocalZ,
                    Rng0 = wg_random:at(PosFactory, WorldX, WorldY, WorldZ),
                    {F1, Rng1} = wg_random:next_float(Rng0),
                    if
                        F1 > ?VEIN_SOLIDNESS ->
                            DefaultBlock;
                        true ->
                            Ridged = sample_vein_channel(
                                NoiseRouter, vein_ridged, RidgedBin, Grid,
                                WorldX, WorldY, WorldZ, LocalX, LocalZ
                            ),
                            if
                                Ridged >= 0.0 ->
                                    DefaultBlock;
                                true ->
                                    Richness = clamped_map(
                                        AbsToggle,
                                        ?VEININESS_THRESHOLD,
                                        ?MAX_RICHNESS_THRESHOLD,
                                        ?MIN_RICHNESS,
                                        ?MAX_RICHNESS
                                    ),
                                    {F2, Rng2} = wg_random:next_float(Rng1),
                                    if
                                        F2 < Richness ->
                                            Gap = sample_vein_channel(
                                                NoiseRouter, vein_gap, GapBin, Grid,
                                                WorldX, WorldY, WorldZ, LocalX, LocalZ
                                            ),
                                            if
                                                Gap > ?SKIP_ORE_IF_GAP_NOISE_IS_BELOW ->
                                                    {F3, _Rng3} = wg_random:next_float(Rng2),
                                                    if
                                                        F3 < ?CHANCE_OF_RAW_ORE_BLOCK -> RawOreBlock;
                                                        true -> OreBlock
                                                    end;
                                                true ->
                                                    FillerBlock
                                            end;
                                        true ->
                                            FillerBlock
                                    end
                            end
                    end
            end
    end.

%%====================================================================
%% Internal Helpers
%%====================================================================

sample_vein_channel(undefined, _Channel, Bin, Grid, _WX, WY, _WZ, LX, LZ) ->
    wg_noise_chunk:sample_grid_value(Bin, Grid, LX, WY, LZ);
sample_vein_channel(Router, Channel, _Bin, _Grid, WX, WY, WZ, _LX, _LZ) ->
    wg_noise_router:sample_channel(Router, Channel, WX, WY, WZ).

any_corner_above_threshold(CX, CornerXZ, _CYMin, _CYMax, _ToggleBin, _Grid) when CX >= CornerXZ ->
    false;
any_corner_above_threshold(CX, CornerXZ, CYMin, CYMax, ToggleBin, Grid) ->
    case any_corner_z(CX, 0, CornerXZ, CYMin, CYMax, ToggleBin, Grid) of
        true -> true;
        false -> any_corner_above_threshold(CX + 1, CornerXZ, CYMin, CYMax, ToggleBin, Grid)
    end.

any_corner_z(_CX, CZ, CornerXZ, _CYMin, _CYMax, _ToggleBin, _Grid) when CZ >= CornerXZ ->
    false;
any_corner_z(CX, CZ, CornerXZ, CYMin, CYMax, ToggleBin, Grid) ->
    case any_corner_y(CX, CZ, CYMin, CYMax, ToggleBin, Grid) of
        true -> true;
        false -> any_corner_z(CX, CZ + 1, CornerXZ, CYMin, CYMax, ToggleBin, Grid)
    end.

any_corner_y(_CX, _CZ, CY, CYMax, _ToggleBin, _Grid) when CY > CYMax ->
    false;
any_corner_y(CX, CZ, CY, CYMax, ToggleBin, Grid) ->
    Val = wg_noise_chunk:get_grid_corner(ToggleBin, Grid, CX, CY, CZ),
    if
        abs(Val) >= ?VEININESS_THRESHOLD -> true;
        true -> any_corner_y(CX, CZ, CY + 1, CYMax, ToggleBin, Grid)
    end.

-compile({inline, [clamped_map/5]}).

clamped_map(Val, InMin, InMax, OutMin, OutMax) ->
    if
        Val =< InMin -> OutMin;
        Val >= InMax -> OutMax;
        true -> OutMin + ((Val - InMin) / (InMax - InMin)) * (OutMax - OutMin)
    end.
