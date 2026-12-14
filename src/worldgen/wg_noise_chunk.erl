-module(wg_noise_chunk).
-moduledoc """
Pure-Erlang `wg_noise_backend` implementation and cell-grid
trilinear interpolation helpers.

Evaluates real Overworld `final_density` (`5x5x49` corners) and
`preliminary_surface_level` (`5x5` columns) via `wg_density` when
`#wg_seed_config.noise_router` is present, or falls back to the
flat sea-level baseline (`SeaLevel - WorldY`) when `noise_router =:= undefined`.
""".
-behaviour(wg_noise_backend).

-export([
    evaluate_chunk/3,
    corner_index/4,
    get_corner_density/4,
    get_preliminary_surface/3,
    sample_block_density/4
]).

-doc """
Evaluate chunk density grid and aquifer inputs in pure Erlang.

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
        noise_router = NoiseRouter
    } = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    {CellXZ, CellY, CornerXZ, CornerY} = wg_noise_backend:grid_dimensions(SeedConfig),
    {FinalDensity, PrelimSurface} = case NoiseRouter of
        undefined ->
            SurfaceFloat = float(SeaLevel),
            {
                pack_baseline_density(CornerXZ, CornerY, MinY, CellH, SurfaceFloat),
                binary:copy(<<SurfaceFloat:64/big-float>>, CornerXZ * CornerXZ)
            };
        #worldgen_records:wg_noise_router{
            final_density = FinalAst,
            preliminary_surface_level = PrelimAst
        } ->
            evaluate_router_grid(
                FinalAst,
                PrelimAst,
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
        chunk_z = ChunkZ
    },
    {Grid, AquiferInputs}.

-doc "Compute the linear float index into `final_density` for a cell corner.".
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
sample_block_density(
    #worldgen_records:wg_density_grid{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        corner_count_xz = CornerXZ,
        corner_count_y = CornerY,
        final_density = Bin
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

-spec evaluate_router_grid(
    wg_density:ast(),
    wg_density:ast(),
    integer(),
    integer(),
    pos_integer(),
    pos_integer(),
    integer(),
    pos_integer(),
    pos_integer()
) -> {binary(), binary()}.
evaluate_router_grid(FinalAst, PrelimAst, BaseX, BaseZ, CornerXZ, CornerY, MinY, CellW, CellH) ->
    Cache0 = wg_density:new_cache(),
    {DensityAcc, PrelimAcc, _CacheFinal} = eval_cx(
        0, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH,
        FinalAst, PrelimAst, Cache0, <<>>, <<>>
    ),
    {DensityAcc, PrelimAcc}.

-spec eval_cx(
    non_neg_integer(), pos_integer(), pos_integer(),
    integer(), integer(), integer(), pos_integer(), pos_integer(),
    wg_density:ast(), wg_density:ast(), wg_density:eval_cache(),
    binary(), binary()
) -> {binary(), binary(), wg_density:eval_cache()}.
eval_cx(CX, CornerXZ, _CornerY, _BaseX, _BaseZ, _MinY, _CellW, _CellH, _FinalAst, _PrelimAst, Cache, DAcc, PAcc)
  when CX >= CornerXZ ->
    {DAcc, PAcc, Cache};
eval_cx(CX, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH, FinalAst, PrelimAst, Cache0, DAcc0, PAcc0) ->
    WorldX = BaseX + CX * CellW,
    {DAcc1, PAcc1, Cache1} = eval_cz(
        0, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH,
        FinalAst, PrelimAst, Cache0, DAcc0, PAcc0
    ),
    eval_cx(CX + 1, CornerXZ, CornerY, BaseX, BaseZ, MinY, CellW, CellH, FinalAst, PrelimAst, Cache1, DAcc1, PAcc1).

-spec eval_cz(
    non_neg_integer(), pos_integer(), pos_integer(),
    integer(), integer(), integer(), pos_integer(), pos_integer(),
    wg_density:ast(), wg_density:ast(), wg_density:eval_cache(),
    binary(), binary()
) -> {binary(), binary(), wg_density:eval_cache()}.
eval_cz(CZ, CornerXZ, _CornerY, _WorldX, _BaseZ, _MinY, _CellW, _CellH, _FinalAst, _PrelimAst, Cache, DAcc, PAcc)
  when CZ >= CornerXZ ->
    {DAcc, PAcc, Cache};
eval_cz(CZ, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH, FinalAst, PrelimAst, Cache0, DAcc0, PAcc0) ->
    WorldZ = BaseZ + CZ * CellW,
    {PrelimVal, Cache1} = wg_density:eval(PrelimAst, WorldX, 0, WorldZ, Cache0),
    PAcc1 = <<PAcc0/binary, PrelimVal:64/big-float>>,
    {DAcc1, Cache2} = eval_cy(
        0, CornerY, WorldX, MinY, WorldZ, CellH, FinalAst, Cache1, DAcc0
    ),
    eval_cz(CZ + 1, CornerXZ, CornerY, WorldX, BaseZ, MinY, CellW, CellH, FinalAst, PrelimAst, Cache2, DAcc1, PAcc1).

-spec eval_cy(
    non_neg_integer(), pos_integer(),
    integer(), integer(), integer(), pos_integer(),
    wg_density:ast(), wg_density:eval_cache(), binary()
) -> {binary(), wg_density:eval_cache()}.
eval_cy(CY, CornerY, _WorldX, _MinY, _WorldZ, _CellH, _FinalAst, Cache, DAcc)
  when CY >= CornerY ->
    {DAcc, Cache};
eval_cy(CY, CornerY, WorldX, MinY, WorldZ, CellH, FinalAst, Cache0, DAcc0) ->
    WorldY = MinY + CY * CellH,
    {DensityVal, Cache1} = wg_density:eval(FinalAst, WorldX, WorldY, WorldZ, Cache0),
    DAcc1 = <<DAcc0/binary, DensityVal:64/big-float>>,
    eval_cy(CY + 1, CornerY, WorldX, MinY, WorldZ, CellH, FinalAst, Cache1, DAcc1).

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
