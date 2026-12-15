-module(wg_noise_chunk).
-moduledoc """
Pure-Erlang `wg_noise_backend` implementation and cell-grid
trilinear interpolation helpers.

Evaluates real Overworld `final_density` (`5x5x49` corners),
`preliminary_surface_level` (`5x5` columns), and optional aquifer/ore-vein
noise channels via `wg_density` when `#wg_seed_config.noise_router` is
present, or falls back to the flat sea-level baseline (`SeaLevel - WorldY`)
when `noise_router =:= undefined`.
""".
-behaviour(wg_noise_backend).

-export([
    evaluate_chunk/3,
    corner_index/4,
    get_corner_density/4,
    get_grid_corner/5,
    get_preliminary_surface/3,
    sample_block_density/4,
    sample_grid_value/5
]).

-doc """
Evaluate chunk density grid and aquifer/ore-vein inputs in pure Erlang.

Retains the flat sea-level baseline (`SeaLevel - WorldY`) when
`#wg_seed_config.noise_router =:= undefined`; otherwise evaluates the
compiled `#wg_noise_router{}` with a chunk-local shared `wg_density` cache.
""".
-spec evaluate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.
evaluate_chunk(
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        sea_level = SeaLevel,
        aquifers_enabled = AquifersEnabled,
        ore_veins_enabled = OreVeinsEnabled,
        noise_router = NoiseRouter
    } = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    {CellXZ, CellY, CornerXZ, CornerY} = wg_noise_backend:grid_dimensions(SeedConfig),
    {
        FinalDensity,
        PrelimSurface,
        Barrier,
        Floodedness,
        Spread,
        Lava,
        VeinToggle,
        VeinRidged,
        VeinGap
    } = case NoiseRouter of
        undefined ->
            SurfaceFloat = float(SeaLevel),
            {
                pack_baseline_density(CornerXZ, CornerY, MinY, CellH, SurfaceFloat),
                binary:copy(<<SurfaceFloat:64/big-float>>, CornerXZ * CornerXZ),
                <<>>, <<>>, <<>>, <<>>, <<>>, <<>>, <<>>
            };
        #worldgen_records:wg_noise_router{} = Router ->
            evaluate_router_grid(
                Router,
                AquifersEnabled,
                OreVeinsEnabled,
                ChunkX * 16,
                ChunkZ * 16,
                CornerXZ,
                CornerY,
                MinY,
                CellW,
                CellH
            )
    end,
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
        final_density = FinalDensity,
        preliminary_surface_level = PrelimSurface
    },
    AquiferInputs = #worldgen_records:wg_aquifer_inputs{
        chunk_x = ChunkX,
        chunk_z = ChunkZ,
        barrier = Barrier,
        fluid_level_floodedness = Floodedness,
        fluid_level_spread = Spread,
        lava = Lava,
        vein_toggle = VeinToggle,
        vein_ridged = VeinRidged,
        vein_gap = VeinGap
    },
    {Grid, AquiferInputs}.

-doc "Compute the linear float index into a corner grid binary for a cell corner.".
-spec corner_index(#worldgen_records:wg_density_grid{}, non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    non_neg_integer().
corner_index(
    #worldgen_records:wg_density_grid{corner_count_xz = CornerXZ, corner_count_y = CornerY},
    CornerX,
    CornerYIdx,
    CornerZ
) when CornerX >= 0, CornerX < CornerXZ,
       CornerYIdx >= 0, CornerYIdx < CornerY,
       CornerZ >= 0, CornerZ < CornerXZ ->
    (CornerX * CornerXZ + CornerZ) * CornerY + CornerYIdx.

-doc "Read a corner density float from `#wg_density_grid.final_density`.".
-spec get_corner_density(#worldgen_records:wg_density_grid{}, non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    float().
get_corner_density(#worldgen_records:wg_density_grid{final_density = Bin} = Grid, CornerX, CornerYIdx, CornerZ) ->
    get_grid_corner(Bin, Grid, CornerX, CornerYIdx, CornerZ).

-doc "Read a corner float from any canonical corner grid binary (`5x5x49` layout).".
-spec get_grid_corner(binary(), #worldgen_records:wg_density_grid{}, non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    float().
get_grid_corner(Bin, Grid, CornerX, CornerYIdx, CornerZ) ->
    ByteOffset = corner_index(Grid, CornerX, CornerYIdx, CornerZ) * 8,
    <<_:ByteOffset/binary, Val:64/big-float, _/binary>> = Bin,
    Val.

-doc "Read a column corner value from `#wg_density_grid.preliminary_surface_level`.".
-spec get_preliminary_surface(#worldgen_records:wg_density_grid{}, non_neg_integer(), non_neg_integer()) ->
    float().
get_preliminary_surface(
    #worldgen_records:wg_density_grid{corner_count_xz = CornerXZ, preliminary_surface_level = Bin},
    CornerX,
    CornerZ
) when CornerX >= 0, CornerX < CornerXZ, CornerZ >= 0, CornerZ < CornerXZ ->
    ByteOffset = (CornerX * CornerXZ + CornerZ) * 8,
    <<_:ByteOffset/binary, Val:64/big-float, _/binary>> = Bin,
    Val.

-doc """
Sample trilinearly interpolated density for a block inside the chunk.

`LocalX` and `LocalZ` are in `0..15`; `WorldY` is in `MinY..(MinY + Height - 1)`.
""".
-spec sample_block_density(#worldgen_records:wg_density_grid{}, 0..15, integer(), 0..15) -> float().
sample_block_density(#worldgen_records:wg_density_grid{final_density = Bin} = Grid, LocalX, WorldY, LocalZ) ->
    sample_grid_value(Bin, Grid, LocalX, WorldY, LocalZ).

-doc """
Sample a trilinearly interpolated float from any canonical corner grid binary
(`final_density`, `barrier`, `vein_toggle`, etc.) for a block inside the chunk.
""".
-spec sample_grid_value(binary(), #worldgen_records:wg_density_grid{}, 0..15, integer(), 0..15) -> float().
sample_grid_value(
    Bin,
    #worldgen_records:wg_density_grid{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        corner_count_xz = CornerXZ,
        corner_count_y = CornerY
    },
    LocalX,
    WorldY,
    LocalZ
) when LocalX >= 0, LocalX =< 15,
       LocalZ >= 0, LocalZ =< 15,
       WorldY >= MinY, WorldY < MinY + Height ->
    CX = LocalX div CellW,
    CZ = LocalZ div CellW,
    RelY = WorldY - MinY,
    CY = RelY div CellH,

    FX = (LocalX rem CellW) / CellW,
    FY = (RelY rem CellH) / CellH,
    FZ = (LocalZ rem CellW) / CellW,

    %% Read the 8 cell corners directly without intermediate allocations.
    %% Layout index: ((CX * CornerXZ + CZ) * CornerY + CY) * 8.
    StrideX = CornerXZ * CornerY * 8,
    StrideZ = CornerY * 8,
    Base00 = (CX * CornerXZ + CZ) * StrideZ + CY * 8,
    Base01 = Base00 + StrideZ,
    Base10 = Base00 + StrideX,
    Base11 = Base10 + StrideZ,

    <<_:Base00/binary, D000:64/big-float, D010:64/big-float, _/binary>> = Bin,
    <<_:Base01/binary, D001:64/big-float, D011:64/big-float, _/binary>> = Bin,
    <<_:Base10/binary, D100:64/big-float, D110:64/big-float, _/binary>> = Bin,
    <<_:Base11/binary, D101:64/big-float, D111:64/big-float, _/binary>> = Bin,

    lerp3(FX, FY, FZ, D000, D100, D010, D110, D001, D101, D011, D111).

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec pack_baseline_density(pos_integer(), pos_integer(), integer(), pos_integer(), float()) -> binary().
pack_baseline_density(CornerXZ, CornerY, MinY, CellH, SeaLevelFloat) ->
    ColumnBytes = list_to_binary([
        <<(SeaLevelFloat - float(MinY + CY * CellH)):64/big-float>>
        || CY <- lists:seq(0, CornerY - 1)
    ]),
    binary:copy(ColumnBytes, CornerXZ * CornerXZ).

-record #grid_acc{
    density = [] :: [float()],
    prelim = [] :: [float()],
    barrier = [] :: [float()],
    floodedness = [] :: [float()],
    spread = [] :: [float()],
    lava = [] :: [float()],
    vein_toggle = [] :: [float()],
    vein_ridged = [] :: [float()],
    vein_gap = [] :: [float()]
}.

-spec evaluate_router_grid(
    #worldgen_records:wg_noise_router{},
    boolean(),
    boolean(),
    integer(),
    integer(),
    pos_integer(),
    pos_integer(),
    integer(),
    pos_integer(),
    pos_integer()
) -> {binary(), binary(), binary(), binary(), binary(), binary(), binary(), binary(), binary()}.
evaluate_router_grid(Router, AquifersEnabled, OreVeinsEnabled, BaseX, BaseZ, CornerXZ, CornerY, MinY, CellW, CellH) ->
    Cache0 = wg_density:new_cache(),
    {AccFinal, _CacheFinal} = eval_cx(
        0, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH,
        Router, AquifersEnabled, OreVeinsEnabled, Cache0, #grid_acc{}
    ),
    {
        pack_float_list(AccFinal#grid_acc.density),
        pack_float_list(AccFinal#grid_acc.prelim),
        pack_opt_float_list(AquifersEnabled, AccFinal#grid_acc.barrier),
        pack_opt_float_list(AquifersEnabled, AccFinal#grid_acc.floodedness),
        pack_opt_float_list(AquifersEnabled, AccFinal#grid_acc.spread),
        pack_opt_float_list(AquifersEnabled, AccFinal#grid_acc.lava),
        pack_opt_float_list(OreVeinsEnabled, AccFinal#grid_acc.vein_toggle),
        pack_opt_float_list(OreVeinsEnabled, AccFinal#grid_acc.vein_ridged),
        pack_opt_float_list(OreVeinsEnabled, AccFinal#grid_acc.vein_gap)
    }.

pack_float_list(RevFloats) ->
    << <<F:64/big-float>> || F <- lists:reverse(RevFloats) >>.

pack_opt_float_list(false, _RevFloats) -> <<>>;
pack_opt_float_list(true, RevFloats) -> pack_float_list(RevFloats).

eval_cx(CX, CornerXZ, _CornerY, _BaseX, _BaseZ, _MinY, _CellW, _CellH, _Router, _AqEn, _VeinEn, Cache, Acc)
  when CX >= CornerXZ ->
    {Acc, Cache};
eval_cx(CX, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH, Router, AqEn, VeinEn, Cache0, Acc0) ->
    WorldX = BaseX + CX * CellW,
    {Acc1, Cache1} = eval_cz(
        0, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH,
        Router, AqEn, VeinEn, Cache0, Acc0
    ),
    eval_cx(CX + 1, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH, Router, AqEn, VeinEn, Cache1, Acc1).

eval_cz(CZ, CornerXZ, _CornerY, _WorldX, _BaseZ, _MinY, _CellW, _CellH, _Router, _AqEn, _VeinEn, Cache, Acc)
  when CZ >= CornerXZ ->
    {Acc, Cache};
eval_cz(
    CZ, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH,
    #worldgen_records:wg_noise_router{preliminary_surface_level = PrelimAst} = Router,
    AqEn, VeinEn, Cache0, #grid_acc{prelim = PAcc} = Acc0
) ->
    WorldZ = BaseZ + CZ * CellW,
    {PrelimVal, Cache1} = wg_density:eval(PrelimAst, WorldX, 0, WorldZ, Cache0),
    Acc1 = Acc0#grid_acc{prelim = [PrelimVal | PAcc]},
    {Acc2, Cache2} = eval_cy(
        0, CornerY, WorldX, MinY, WorldZ, CellH, Router, AqEn, VeinEn, Cache1, Acc1
    ),
    eval_cz(CZ + 1, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH, Router, AqEn, VeinEn, Cache2, Acc2).

eval_cy(CY, CornerY, _WorldX, _MinY, _WorldZ, _CellH, _Router, _AqEn, _VeinEn, Cache, Acc)
  when CY >= CornerY ->
    {Acc, Cache};
eval_cy(
    CY, CornerY, WorldX, MinY, WorldZ, CellH,
    #worldgen_records:wg_noise_router{
        final_density = FinalAst,
        barrier = BarrierAst,
        fluid_level_floodedness = FloodAst,
        fluid_level_spread = SpreadAst,
        lava = LavaAst,
        vein_toggle = VeinToggleAst,
        vein_ridged = VeinRidgedAst,
        vein_gap = VeinGapAst
    } = Router,
    AqEn, VeinEn, Cache0,
    #grid_acc{
        density = DAcc,
        barrier = BAcc,
        floodedness = FAcc,
        spread = SAcc,
        lava = LAcc,
        vein_toggle = VTAcc,
        vein_ridged = VRAcc,
        vein_gap = VGAcc
    } = Acc0
) ->
    WorldY = MinY + CY * CellH,
    {DensityVal, Cache1} = wg_density:eval(FinalAst, WorldX, WorldY, WorldZ, Cache0),
    {BAcc1, FAcc1, SAcc1, LAcc1, Cache2} = case AqEn of
        false ->
            {BAcc, FAcc, SAcc, LAcc, Cache1};
        true ->
            {BVal, C2a} = wg_density:eval(BarrierAst, WorldX, WorldY, WorldZ, Cache1),
            {FVal, C2b} = wg_density:eval(FloodAst, WorldX, WorldY, WorldZ, C2a),
            {SVal, C2c} = wg_density:eval(SpreadAst, WorldX, WorldY, WorldZ, C2b),
            {LVal, C2d} = wg_density:eval(LavaAst, WorldX, WorldY, WorldZ, C2c),
            {[BVal | BAcc], [FVal | FAcc], [SVal | SAcc], [LVal | LAcc], C2d}
    end,
    {VTAcc1, VRAcc1, VGAcc1, Cache3} = case VeinEn of
        false ->
            {VTAcc, VRAcc, VGAcc, Cache2};
        true ->
            {VTVal, C3a} = wg_density:eval(VeinToggleAst, WorldX, WorldY, WorldZ, Cache2),
            {VRVal, C3b} = wg_density:eval(VeinRidgedAst, WorldX, WorldY, WorldZ, C3a),
            {VGVal, C3c} = if
                WorldY >= -60, WorldY =< 50 ->
                    wg_density:eval(VeinGapAst, WorldX, WorldY, WorldZ, C3b);
                true ->
                    {0.0, C3b}
            end,
            {[VTVal | VTAcc], [VRVal | VRAcc], [VGVal | VGAcc], C3c}
    end,
    Acc1 = Acc0#grid_acc{
        density = [DensityVal | DAcc],
        barrier = BAcc1,
        floodedness = FAcc1,
        spread = SAcc1,
        lava = LAcc1,
        vein_toggle = VTAcc1,
        vein_ridged = VRAcc1,
        vein_gap = VGAcc1
    },
    eval_cy(CY + 1, CornerY, WorldX, MinY, WorldZ, CellH, Router, AqEn, VeinEn, Cache3, Acc1).

-spec lerp3(
    float(), float(), float(),
    float(), float(), float(), float(),
    float(), float(), float(), float()
) -> float().
lerp3(FX, FY, FZ, D000, D100, D010, D110, D001, D101, D011, D111) ->
    X00 = D000 + FX * (D100 - D000),
    X10 = D010 + FX * (D110 - D010),
    X01 = D001 + FX * (D101 - D001),
    X11 = D011 + FX * (D111 - D011),
    Y0 = X00 + FY * (X10 - X00),
    Y1 = X01 + FY * (X11 - X01),
    Y0 + FZ * (Y1 - Y0).
