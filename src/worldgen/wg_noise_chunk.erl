%%%-------------------------------------------------------------------
%%% @doc Pure-Erlang `wg_noise_backend` implementation and cell-grid
%%% trilinear interpolation helpers.
%%%
%%% Provides the baseline pure-functional `(SeedConfig, ChunkX, ChunkZ)`
%%% evaluator and canonical packed-float accessors used by `wg_pipeline`
%%% (and later by `wg_density` / `wg_noise_router` in Phases 1-3).
%%% @end
%%%-------------------------------------------------------------------
-module(wg_noise_chunk).
-behaviour(wg_noise_backend).

-export([
    evaluate_chunk/3,
    corner_index/4,
    get_corner_density/4,
    get_preliminary_surface/3,
    sample_block_density/4
]).

%% @doc Evaluate chunk density grid and aquifer inputs in pure Erlang.
%% Baseline implementation models flat sea-level density
%% (`SeaLevel - WorldY`) so terrain parity layers can drop directly into
%% corner evaluation without changing the grid or pipeline boundary.
-spec evaluate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.
evaluate_chunk(
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        sea_level = SeaLevel
    } = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    {CellXZ, CellY, CornerXZ, CornerY} = wg_noise_backend:grid_dimensions(SeedConfig),
    SurfaceFloat = float(SeaLevel),
    FinalDensity = pack_baseline_density(CornerXZ, CornerY, MinY, CellH, SurfaceFloat),
    PrelimSurface = binary:copy(<<SurfaceFloat:64/big-float>>, CornerXZ * CornerXZ),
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

%% @doc Compute the linear float index into `final_density` for a cell corner.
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

%% @doc Read a corner density float from `#wg_density_grid.final_density`.
-spec get_corner_density(#worldgen_records:wg_density_grid{}, non_neg_integer(), non_neg_integer(), non_neg_integer()) ->
    float().
get_corner_density(#worldgen_records:wg_density_grid{final_density = Bin} = Grid, CornerX, CornerYIdx, CornerZ) ->
    ByteOffset = corner_index(Grid, CornerX, CornerYIdx, CornerZ) * 8,
    <<_:ByteOffset/binary, Val:64/big-float, _/binary>> = Bin,
    Val.

%% @doc Read a column corner value from `#wg_density_grid.preliminary_surface_level`.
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

%% @doc Sample trilinearly interpolated density for a block inside the chunk.
%% `LocalX` and `LocalZ` are in `0..15`; `WorldY` is in `MinY..(MinY + Height - 1)`.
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
%% Internal helpers
%%====================================================================

pack_baseline_density(CornerXZ, CornerY, MinY, CellH, SeaLevelFloat) ->
    ColumnBytes = list_to_binary([
        <<(SeaLevelFloat - float(MinY + CY * CellH)):64/big-float>>
        || CY <- lists:seq(0, CornerY - 1)
    ]),
    binary:copy(ColumnBytes, CornerXZ * CornerXZ).

lerp3(FX, FY, FZ, D000, D100, D010, D110, D001, D101, D011, D111) ->
    X00 = D000 + FX * (D100 - D000),
    X10 = D010 + FX * (D110 - D010),
    X01 = D001 + FX * (D101 - D001),
    X11 = D011 + FX * (D111 - D011),
    Y0 = X00 + FY * (X10 - X00),
    Y1 = X01 + FY * (X11 - X01),
    Y0 + FZ * (Y1 - Y0).
