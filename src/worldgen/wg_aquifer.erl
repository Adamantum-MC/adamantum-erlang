-module(wg_aquifer).
-moduledoc """
Minecraft 26.2 local aquifer cell grid solver (`NoiseBasedAquifer`).

Partitions space into `16 x 12 x 16` jittered aquifer cells, assigns
per-cell fluid level and fluid type (water, deep lava below `Y = -54`, or
dry air) from `preliminary_surface_level`, `fluid_level_floodedness`,
`fluid_level_spread`, and `lava` noise channels, and resolves block-level
aquifer fluid vs barrier stone using distance-weighted pressure against
the `barrier` noise channel.
""".

-export_type([aquifer_state/0]).

-export([
    new/3,
    compute_fluid/6,
    sample_cell_fluid/5,
    prelim_bounds/1
]).

-define(X_SPACING, 16).
-define(Y_SPACING, 12).
-define(Z_SPACING, 16).
-define(X_RANGE, 10).
-define(Y_RANGE, 9).
-define(Z_RANGE, 10).
-define(MAX_REASONABLE_SURFACE_DIFF, 1.0e-5).

-record #aquifer_cell{
    cx :: integer(),
    cy :: integer(),
    cz :: integer(),
    fluid_level :: integer(),
    fluid_block :: non_neg_integer()
}.

-record #aquifer_state{
    base_x :: integer(),
    base_z :: integer(),
    min_y :: integer(),
    sea_level :: integer(),
    air_id :: non_neg_integer(),
    water_id :: non_neg_integer(),
    lava_id :: non_neg_integer(),
    min_prelim :: float(),
    max_prelim :: float(),
    min_cell_x :: integer(),
    min_cell_y :: integer(),
    min_cell_z :: integer(),
    size_y :: pos_integer(),
    size_z :: pos_integer(),
    cells :: tuple(),
    density_grid :: #worldgen_records:wg_density_grid{},
    barrier_bin :: binary()
}.

-type aquifer_state() :: #aquifer_state{}.

%%====================================================================
%% Public API
%%====================================================================

-doc "Initialize a chunk-local aquifer cell solver from `#wg_seed_config{}`, `#wg_density_grid{}`, and `#wg_aquifer_inputs{}`.".
-spec new(
    #worldgen_records:wg_seed_config{},
    #worldgen_records:wg_density_grid{},
    #worldgen_records:wg_aquifer_inputs{}
) -> aquifer_state().
new(
    #worldgen_records:wg_seed_config{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        min_y = MinY,
        height = Height,
        sea_level = SeaLevel,
        default_fluid = WaterId
    } = SeedConfig,
    #worldgen_records:wg_density_grid{
        chunk_x = ChunkX,
        chunk_z = ChunkZ
    } = DensityGrid,
    #worldgen_records:wg_aquifer_inputs{
        barrier = BarrierBin
    } = AquiferInputs
) ->
    BaseX = ChunkX * 16,
    BaseZ = ChunkZ * 16,
    AirId = wg_blocks:air(),
    LavaId = wg_blocks:lava(),
    RootRng = case LegacyRandom of
        true -> wg_random:legacy_from_seed(Seed);
        false -> wg_random:from_seed(Seed)
    end,
    {PosFactory0, _} = wg_random:fork_positional(RootRng),
    AqRng = wg_random:from_hash_of(PosFactory0, <<"minecraft:aquifer">>),
    {AqPosFactory, _} = wg_random:fork_positional(AqRng),

    {MinPrelim, MaxPrelim} = compute_prelim_bounds(DensityGrid),

    MinCX = ChunkX - 1,
    MaxCX = ChunkX + 1,
    MinCZ = ChunkZ - 1,
    MaxCZ = ChunkZ + 1,
    MinCY = floor_div(MinY - 4, ?Y_SPACING) - 1,
    MaxCY = floor_div(MinY + Height - 1 - 4, ?Y_SPACING) + 1,

    SizeY = MaxCY - MinCY + 1,
    SizeZ = MaxCZ - MinCZ + 1,

    Cache0 = wg_density:new_cache(),
    {CellsRev, _CacheFinal} = build_cells_x(
        MinCX, MaxCX, MinCY, MaxCY, MinCZ, MaxCZ,
        SeedConfig, DensityGrid, AquiferInputs, AqPosFactory, AirId, WaterId, LavaId,
        Cache0, []
    ),
    #aquifer_state{
        base_x = BaseX,
        base_z = BaseZ,
        min_y = MinY,
        sea_level = SeaLevel,
        air_id = AirId,
        water_id = WaterId,
        lava_id = LavaId,
        min_prelim = MinPrelim,
        max_prelim = MaxPrelim,
        min_cell_x = MinCX,
        min_cell_y = MinCY,
        min_cell_z = MinCZ,
        size_y = SizeY,
        size_z = SizeZ,
        cells = list_to_tuple(lists:reverse(CellsRev)),
        density_grid = DensityGrid,
        barrier_bin = BarrierBin
    }.

-doc "Return `{MinPrelimSurface, MaxPrelimSurface}` across the chunk's `5x5` column corners.".
-spec prelim_bounds(aquifer_state()) -> {float(), float()}.
prelim_bounds(#aquifer_state{min_prelim = MinP, max_prelim = MaxP}) ->
    {MinP, MaxP}.

-doc """
Resolve the block ID at an empty (`Density =< 0.0`) voxel `{LocalX, WorldY, LocalZ}`.

Returns `Air`, `Water`, `Lava`, or `DefaultBlock` (stone barrier separating
adjacent aquifers with different fluid levels or types).
""".
-spec compute_fluid(
    aquifer_state(),
    0..15,
    integer(),
    0..15,
    float(),
    non_neg_integer()
) -> non_neg_integer().
compute_fluid(
    #aquifer_state{
        min_y = MinY,
        sea_level = SeaLevel,
        lava_id = LavaId
    },
    _LocalX,
    WorldY,
    _LocalZ,
    _Density,
    _DefaultBlock
) when WorldY < SeaLevel, WorldY < MinY + 10 ->
    LavaId;
compute_fluid(
    #aquifer_state{
        sea_level = SeaLevel,
        air_id = AirId,
        max_prelim = MaxPrelim
    },
    _LocalX,
    WorldY,
    _LocalZ,
    _Density,
    _DefaultBlock
) when WorldY >= SeaLevel, float(WorldY) > MaxPrelim + 12.0 ->
    AirId;
compute_fluid(
    #aquifer_state{
        base_x = BaseX,
        base_z = BaseZ,
        air_id = AirId,
        density_grid = Grid,
        barrier_bin = BarrierBin
    } = State,
    LocalX,
    WorldY,
    LocalZ,
    Density,
    DefaultBlock
) ->
    WorldX = BaseX + LocalX,
    WorldZ = BaseZ + LocalZ,
    {C1, D1, C2, D2} = find_two_closest_cells(State, WorldX, WorldY, WorldZ),
    #aquifer_cell{fluid_level = Level1, fluid_block = Block1} = C1,
    if
        WorldY >= Level1 ->
            AirId;
        true ->
            #aquifer_cell{fluid_level = Level2, fluid_block = Block2} = C2,
            case (Level1 =/= Level2 orelse Block1 =/= Block2) andalso BarrierBin =/= <<>> of
                false ->
                    Block1;
                true ->
                    Similarity = 1.0 - abs(float(D2 - D1)) / 25.0,
                    if
                        Similarity =< 0.0 ->
                            Block1;
                        true ->
                            Barrier = wg_noise_chunk:sample_grid_value(BarrierBin, Grid, LocalX, WorldY, LocalZ),
                            Pressure = calculate_pressure(WorldY, C1, C2, State),
                            case Density + (Pressure + Barrier) * Similarity > 0.0 of
                                true -> DefaultBlock;
                                false -> Block1
                            end
                    end
            end
    end.

-doc "Compute `{CenterX, CenterY, CenterZ, FluidLevel, FluidBlock}` for an individual aquifer cell `{CellX, CellY, CellZ}`.".
-spec sample_cell_fluid(
    #worldgen_records:wg_seed_config{},
    #worldgen_records:wg_density_grid{},
    #worldgen_records:wg_aquifer_inputs{},
    {integer(), integer(), integer()},
    wg_density:eval_cache()
) -> {{integer(), integer(), integer(), integer(), non_neg_integer()}, wg_density:eval_cache()}.
sample_cell_fluid(
    #worldgen_records:wg_seed_config{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        default_fluid = WaterId
    } = SeedConfig,
    DensityGrid,
    AquiferInputs,
    {CellX, CellY, CellZ},
    Cache0
) ->
    RootRng = case LegacyRandom of
        true -> wg_random:legacy_from_seed(Seed);
        false -> wg_random:from_seed(Seed)
    end,
    {PosFactory0, _} = wg_random:fork_positional(RootRng),
    AqRng = wg_random:from_hash_of(PosFactory0, <<"minecraft:aquifer">>),
    {AqPosFactory, _} = wg_random:fork_positional(AqRng),
    {#aquifer_cell{cx = CX, cy = CY, cz = CZ, fluid_level = Level, fluid_block = Block}, Cache1} =
        compute_cell(
            CellX, CellY, CellZ, SeedConfig, DensityGrid, AquiferInputs,
            AqPosFactory, wg_blocks:air(), WaterId, wg_blocks:lava(), Cache0
        ),
    {{CX, CY, CZ, Level, Block}, Cache1}.

%%====================================================================
%% Internal Helpers
%%====================================================================

build_cells_x(CX, MaxCX, _MinCY, _MaxCY, _MinCZ, _MaxCZ, _Cfg, _Grid, _Aq, _PF, _Air, _Water, _Lava, Cache, Acc)
  when CX > MaxCX ->
    {Acc, Cache};
build_cells_x(CX, MaxCX, MinCY, MaxCY, MinCZ, MaxCZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0, Acc0) ->
    {Acc1, Cache1} = build_cells_z(
        CX, MinCZ, MaxCZ, MinCY, MaxCY, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0, Acc0
    ),
    build_cells_x(CX + 1, MaxCX, MinCY, MaxCY, MinCZ, MaxCZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache1, Acc1).

build_cells_z(_CX, CZ, MaxCZ, _MinCY, _MaxCY, _Cfg, _Grid, _Aq, _PF, _Air, _Water, _Lava, Cache, Acc)
  when CZ > MaxCZ ->
    {Acc, Cache};
build_cells_z(CX, CZ, MaxCZ, MinCY, MaxCY, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0, Acc0) ->
    {Acc1, Cache1} = build_cells_y(
        CX, MinCY, MaxCY, CZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0, Acc0
    ),
    build_cells_z(CX, CZ + 1, MaxCZ, MinCY, MaxCY, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache1, Acc1).

build_cells_y(_CX, CY, MaxCY, _CZ, _Cfg, _Grid, _Aq, _PF, _Air, _Water, _Lava, Cache, Acc)
  when CY > MaxCY ->
    {Acc, Cache};
build_cells_y(CX, CY, MaxCY, CZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0, Acc0) ->
    {Cell, Cache1} = compute_cell(CX, CY, CZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache0),
    build_cells_y(CX, CY + 1, MaxCY, CZ, Cfg, Grid, Aq, PF, Air, Water, Lava, Cache1, [Cell | Acc0]).

compute_cell(
    CellX, CellY, CellZ,
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        sea_level = SeaLevel,
        noise_router = NoiseRouter
    },
    #worldgen_records:wg_density_grid{chunk_x = ChunkX, chunk_z = ChunkZ} = Grid,
    #worldgen_records:wg_aquifer_inputs{
        fluid_level_floodedness = FloodBin,
        fluid_level_spread = SpreadBin,
        lava = LavaBin
    },
    AqPosFactory,
    AirId,
    WaterId,
    LavaId,
    Cache0
) ->
    Rng0 = wg_random:at(AqPosFactory, CellX, CellY, CellZ),
    {DX, Rng1} = wg_random:next_int(?X_RANGE, Rng0),
    {DY, Rng2} = wg_random:next_int(?Y_RANGE, Rng1),
    {DZ, _Rng3} = wg_random:next_int(?Z_RANGE, Rng2),
    CenterX = CellX * ?X_SPACING + DX,
    CenterY = CellY * ?Y_SPACING + DY,
    CenterZ = CellZ * ?Z_SPACING + DZ,

    BaseX = ChunkX * 16,
    BaseZ = ChunkZ * 16,
    InChunkXZ = CenterX >= BaseX andalso CenterX < BaseX + 16 andalso
                CenterZ >= BaseZ andalso CenterZ < BaseZ + 16,
    InChunkY = CenterY >= MinY andalso CenterY < MinY + Height,

    {OwnPrelimSurface, Cache1a} = sample_prelim_at(CenterX, CenterZ, BaseX, BaseZ, Grid, NoiseRouter, float(SeaLevel), Cache0),
    {MinPrelimSurface, Cache1} = sample_min_prelim_surface(
        CenterX, CenterZ, BaseX, BaseZ, Grid, NoiseRouter, OwnPrelimSurface, Cache1a
    ),

    LavaThreshold = MinY + 10,
    DryLevel = MinY - 1,

    {FluidLevel, FluidBlock, CacheFinal} = if
        float(CenterY) > OwnPrelimSurface ->
            %% Above preliminary terrain surface (open air or river/ocean water):
            %% vanilla returns globalFluidPicker = {SeaLevel, WaterId} (Water below SeaLevel, Air at/above SeaLevel).
            {SeaLevel, WaterId, Cache1};
        CenterY < SeaLevel andalso float(CenterY) + 4.0 > MinPrelimSurface ->
            %% Within 4 blocks of (or above) the lowest nearby terrain surface below sea level:
            %% use sea-level water so dry bank cells never undercut adjacent rivers/oceans.
            {SeaLevel, WaterId, Cache1};
        true ->
            {FloodVal, SpreadVal, LavaVal, Cache2} = sample_aquifer_channels(
                InChunkXZ andalso InChunkY,
                CenterX, CenterY, CenterZ,
                BaseX, BaseZ,
                Grid, FloodBin, SpreadBin, LavaBin, NoiseRouter, Cache1
            ),
            DistanceBias = clamp_float((MinPrelimSurface - float(CenterY)) / 40.0, 0.0, 1.0) * 0.25,
            BiasedFlood = FloodVal + DistanceBias,
            PrelimCap = trunc(MinPrelimSurface) - 8,
            Level = if
                BiasedFlood > 0.75 ->
                    min(PrelimCap, SeaLevel);
                BiasedFlood < -0.5 ->
                    DryLevel;
                true ->
                    RawLevel = floor_div(CenterY, 40) * 40 + 20 + round(SpreadVal * 16.0),
                    min(PrelimCap, RawLevel)
            end,
            Block = if
                Level =< DryLevel ->
                    AirId;
                Level =< LavaThreshold ->
                    LavaId;
                Level =< -10 andalso abs(LavaVal) > 0.3 ->
                    LavaId;
                true ->
                    WaterId
            end,
            {Level, Block, Cache2}
    end,
    Cell = #aquifer_cell{
        cx = CenterX,
        cy = CenterY,
        cz = CenterZ,
        fluid_level = FluidLevel,
        fluid_block = FluidBlock
    },
    {Cell, CacheFinal}.

sample_aquifer_channels(
    true, CenterX, CenterY, CenterZ, BaseX, BaseZ, Grid,
    FloodBin, SpreadBin, LavaBin, _NoiseRouter, Cache
) when FloodBin =/= <<>>, SpreadBin =/= <<>>, LavaBin =/= <<>> ->
    LX = CenterX - BaseX,
    LZ = CenterZ - BaseZ,
    Flood = wg_noise_chunk:sample_grid_value(FloodBin, Grid, LX, CenterY, LZ),
    Spread = wg_noise_chunk:sample_grid_value(SpreadBin, Grid, LX, CenterY, LZ),
    Lava = wg_noise_chunk:sample_grid_value(LavaBin, Grid, LX, CenterY, LZ),
    {Flood, Spread, Lava, Cache};
sample_aquifer_channels(
    _InChunk, CenterX, CenterY, CenterZ, _BaseX, _BaseZ, _Grid,
    _FloodBin, _SpreadBin, _LavaBin, NoiseRouter, Cache0
) ->
    {Flood, Cache1} = eval_channel_or_default(NoiseRouter, fluid_level_floodedness, CenterX, CenterY, CenterZ, -1.0, Cache0),
    {Spread, Cache2} = eval_channel_or_default(NoiseRouter, fluid_level_spread, CenterX, CenterY, CenterZ, 0.0, Cache1),
    {Lava, Cache3} = eval_channel_or_default(NoiseRouter, lava, CenterX, CenterY, CenterZ, 0.0, Cache2),
    {Flood, Spread, Lava, Cache3}.

eval_channel_or_default(undefined, _Channel, _X, _Y, _Z, Default, Cache) ->
    {Default, Cache};
eval_channel_or_default(Router, Channel, X, Y, Z, _Default, Cache) ->
    wg_noise_router:sample_channel(Router, Channel, X, Y, Z, Cache).

sample_prelim_at(WX, WZ, BaseX, BaseZ, Grid, _NoiseRouter, _Fallback, Cache)
  when WX >= BaseX, WX < BaseX + 16, WZ >= BaseZ, WZ < BaseZ + 16 ->
    {sample_prelim_in_chunk(Grid, WX - BaseX, WZ - BaseZ), Cache};
sample_prelim_at(WX, WZ, _BaseX, _BaseZ, _Grid, NoiseRouter, Fallback, Cache) ->
    eval_channel_or_default(NoiseRouter, preliminary_surface_level, WX, 0, WZ, Fallback, Cache).

sample_min_prelim_surface(CenterX, CenterZ, BaseX, BaseZ, Grid, NoiseRouter, OwnPrelim, Cache0) ->
    Offsets = [
        {-16, -16}, {-16, 0}, {-16, 16},
        {0, -16},             {0, 16},
        {16, -16},  {16, 0},  {16, 16}
    ],
    lists:foldl(
        fun({DX, DZ}, {MinAcc, CAcc}) ->
            {Val, CNext} = sample_prelim_at(
                CenterX + DX, CenterZ + DZ, BaseX, BaseZ, Grid, NoiseRouter, OwnPrelim, CAcc
            ),
            {min(MinAcc, Val), CNext}
        end,
        {OwnPrelim, Cache0},
        Offsets
    ).

sample_prelim_in_chunk(
    #worldgen_records:wg_density_grid{cell_width = CellW} = Grid,
    LocalX,
    LocalZ
) ->
    CX = LocalX div CellW,
    CZ = LocalZ div CellW,
    FX = (LocalX rem CellW) / CellW,
    FZ = (LocalZ rem CellW) / CellW,
    P00 = wg_noise_chunk:get_preliminary_surface(Grid, CX, CZ),
    P10 = wg_noise_chunk:get_preliminary_surface(Grid, CX + 1, CZ),
    P01 = wg_noise_chunk:get_preliminary_surface(Grid, CX, CZ + 1),
    P11 = wg_noise_chunk:get_preliminary_surface(Grid, CX + 1, CZ + 1),
    X0 = P00 + FX * (P10 - P00),
    X1 = P01 + FX * (P11 - P01),
    X0 + FZ * (X1 - X0).

compute_prelim_bounds(#worldgen_records:wg_density_grid{
    corner_count_xz = CornerXZ,
    preliminary_surface_level = <<First:64/big-float, _/binary>>
} = Grid) ->
    compute_prelim_bounds_x(0, CornerXZ, Grid, First, First).

compute_prelim_bounds_x(CX, CornerXZ, _Grid, MinP, MaxP) when CX >= CornerXZ ->
    {MinP, MaxP};
compute_prelim_bounds_x(CX, CornerXZ, Grid, MinP0, MaxP0) ->
    {MinP1, MaxP1} = compute_prelim_bounds_z(CX, 0, CornerXZ, Grid, MinP0, MaxP0),
    compute_prelim_bounds_x(CX + 1, CornerXZ, Grid, MinP1, MaxP1).

compute_prelim_bounds_z(_CX, CZ, CornerXZ, _Grid, MinP, MaxP) when CZ >= CornerXZ ->
    {MinP, MaxP};
compute_prelim_bounds_z(CX, CZ, CornerXZ, Grid, MinP0, MaxP0) ->
    Val = wg_noise_chunk:get_preliminary_surface(Grid, CX, CZ),
    compute_prelim_bounds_z(CX, CZ + 1, CornerXZ, Grid, min(MinP0, Val), max(MaxP0, Val)).

find_two_closest_cells(
    #aquifer_state{
        min_cell_x = MinCX,
        min_cell_y = MinCY,
        min_cell_z = MinCZ,
        size_y = SizeY,
        size_z = SizeZ,
        cells = Cells
    },
    WorldX,
    WorldY,
    WorldZ
) ->
    BaseCX = floor_div(WorldX - 5, ?X_SPACING),
    BaseCY = floor_div(WorldY - 4, ?Y_SPACING),
    BaseCZ = floor_div(WorldZ - 5, ?Z_SPACING),
    InitDist = 1 bsl 60,
    {C1, D1, C2, D2} = scan_dx(
        -1, BaseCX, BaseCY, BaseCZ, MinCX, MinCY, MinCZ, SizeY, SizeZ, Cells,
        WorldX, WorldY, WorldZ,
        undefined, InitDist, undefined, InitDist
    ),
    {C1, D1, C2, D2}.

scan_dx(2, _BCX, _BCY, _BCZ, _MinCX, _MinCY, _MinCZ, _SY, _SZ, _Cells, _WX, _WY, _WZ, C1, D1, C2, D2) ->
    {C1, D1, C2, D2};
scan_dx(DX, BCX, BCY, BCZ, MinCX, MinCY, MinCZ, SY, SZ, Cells, WX, WY, WZ, C1, D1, C2, D2) ->
    CX = BCX + DX,
    {C1a, D1a, C2a, D2a} = case (CX >= MinCX) andalso (CX < MinCX + 3) of
        true ->
            XOff = (CX - MinCX) * SZ * SY,
            scan_dz(-1, BCY, BCZ, MinCY, MinCZ, SY, SZ, XOff, Cells, WX, WY, WZ, C1, D1, C2, D2);
        false ->
            {C1, D1, C2, D2}
    end,
    scan_dx(DX + 1, BCX, BCY, BCZ, MinCX, MinCY, MinCZ, SY, SZ, Cells, WX, WY, WZ, C1a, D1a, C2a, D2a).

scan_dz(2, _BCY, _BCZ, _MinCY, _MinCZ, _SY, _SZ, _XOff, _Cells, _WX, _WY, _WZ, C1, D1, C2, D2) ->
    {C1, D1, C2, D2};
scan_dz(DZ, BCY, BCZ, MinCY, MinCZ, SY, SZ, XOff, Cells, WX, WY, WZ, C1, D1, C2, D2) ->
    CZ = BCZ + DZ,
    {C1a, D1a, C2a, D2a} = case (CZ >= MinCZ) andalso (CZ < MinCZ + SZ) of
        true ->
            XZOff = XOff + (CZ - MinCZ) * SY,
            scan_dy(-1, BCY, MinCY, SY, XZOff, Cells, WX, WY, WZ, C1, D1, C2, D2);
        false ->
            {C1, D1, C2, D2}
    end,
    scan_dz(DZ + 1, BCY, BCZ, MinCY, MinCZ, SY, SZ, XOff, Cells, WX, WY, WZ, C1a, D1a, C2a, D2a).

scan_dy(2, _BCY, _MinCY, _SY, _XZOff, _Cells, _WX, _WY, _WZ, C1, D1, C2, D2) ->
    {C1, D1, C2, D2};
scan_dy(DY, BCY, MinCY, SY, XZOff, Cells, WX, WY, WZ, C1, D1, C2, D2) ->
    CY = BCY + DY,
    {C1a, D1a, C2a, D2a} = case (CY >= MinCY) andalso (CY < MinCY + SY) of
        true ->
            Idx = XZOff + (CY - MinCY) + 1,
            #aquifer_cell{cx = CellX, cy = CellY, cz = CellZ} = Cell = element(Idx, Cells),
            DX = CellX - WX,
            DYi = CellY - WY,
            DZ = CellZ - WZ,
            DistSq = DX * DX + DYi * DYi + DZ * DZ,
            if
                DistSq < D1 ->
                    {Cell, DistSq, C1, D1};
                DistSq < D2 ->
                    {C1, D1, Cell, DistSq};
                true ->
                    {C1, D1, C2, D2}
            end;
        false ->
            {C1, D1, C2, D2}
    end,
    scan_dy(DY + 1, BCY, MinCY, SY, XZOff, Cells, WX, WY, WZ, C1a, D1a, C2a, D2a).

calculate_pressure(
    WorldY,
    #aquifer_cell{fluid_level = Level1, fluid_block = Block1},
    #aquifer_cell{fluid_level = Level2, fluid_block = Block2},
    #aquifer_state{air_id = AirId, lava_id = LavaId}
) ->
    Filled1 = WorldY < Level1 andalso Block1 =/= AirId,
    Filled2 = WorldY < Level2 andalso Block2 =/= AirId,
    case {Filled1, Filled2} of
        {true, true} when Block1 =:= LavaId, Block2 =/= LavaId -> 2.0;
        {true, true} when Block2 =:= LavaId, Block1 =/= LavaId -> 2.0;
        {true, true} ->
            Diff = abs(Level1 - Level2),
            if
                Diff =:= 0 ->
                    0.0;
                true ->
                    MidY = 0.5 * float(Level1 + Level2),
                    DistFromMid = abs(float(WorldY) + 0.5 - MidY),
                    HalfSpan = 0.5 * float(Diff),
                    Bias = HalfSpan - DistFromMid,
                    MaxVal = if
                        Bias > 0.0 -> Bias / 1.5;
                        true -> Bias / 2.5
                    end,
                    clamp_float(MaxVal, -1.0, 2.0)
            end;
        {false, false} ->
            0.0;
        _ ->
            %% One cell is fluid, the other is air at this Y: barrier prevents water spilling
            2.0
    end.

-compile({inline, [floor_div/2, clamp_float/3]}).

floor_div(A, B) when B > 0 ->
    Q = A div B,
    R = A rem B,
    if
        R < 0 -> Q - 1;
        true -> Q
    end.

clamp_float(V, Min, _Max) when V < Min -> Min;
clamp_float(V, _Min, Max) when V > Max -> Max;
clamp_float(V, _Min, _Max) -> V.
