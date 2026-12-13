%%%-------------------------------------------------------------------
%%% @doc NIF-swappable pure-functional boundary for chunk noise/density
%%% evaluation.
%%%
%%% Any backend implementing `evaluate_chunk/3` takes `#wg_seed_config{}`
%%% and chunk coordinates `{ChunkX, ChunkZ}` and returns a validated
%%% `{#wg_density_grid{}, #wg_aquifer_inputs{}}` tuple using packed
%%% 64-bit big-endian IEEE-754 float binaries.
%%% @end
%%%-------------------------------------------------------------------
-module(wg_noise_backend).

-callback evaluate_chunk(
    SeedConfig :: #worldgen_records:wg_seed_config{},
    ChunkX :: integer(),
    ChunkZ :: integer()
) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.

-export([
    evaluate_chunk/3,
    evaluate_chunk/4,
    grid_dimensions/1,
    validate_output/4
]).

%% @doc Evaluate chunk density and aquifer inputs using the configured
%% noise backend (defaults to `wg_noise_chunk` if `wg_config` is not
%% initialized).
-spec evaluate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.
evaluate_chunk(SeedConfig, ChunkX, ChunkZ) ->
    BackendMod = case wg_config:is_initialized() of
        true -> wg_config:noise_backend();
        false -> wg_noise_chunk
    end,
    evaluate_chunk(BackendMod, SeedConfig, ChunkX, ChunkZ).

%% @doc Evaluate chunk density and aquifer inputs via `BackendMod` and
%% validate the canonical output contract.
-spec evaluate_chunk(module(), #worldgen_records:wg_seed_config{}, integer(), integer()) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.
evaluate_chunk(BackendMod, #worldgen_records:wg_seed_config{} = SeedConfig, ChunkX, ChunkZ)
  when is_atom(BackendMod), is_integer(ChunkX), is_integer(ChunkZ) ->
    Result = BackendMod:evaluate_chunk(SeedConfig, ChunkX, ChunkZ),
    case validate_output(SeedConfig, ChunkX, ChunkZ, Result) of
        ok ->
            Result;
        {error, Reason} ->
            error({invalid_noise_backend_output, BackendMod, Reason})
    end.

%% @doc Compute `{CellCountXZ, CellCountY, CornerCountXZ, CornerCountY}`
%% for a `#wg_seed_config{}`.
-spec grid_dimensions(#worldgen_records:wg_seed_config{}) ->
    {pos_integer(), pos_integer(), pos_integer(), pos_integer()}.
grid_dimensions(#worldgen_records:wg_seed_config{height = Height, cell_width = CellW, cell_height = CellH}) ->
    CellCountXZ = 16 div CellW,
    CellCountY = Height div CellH,
    {CellCountXZ, CellCountY, CellCountXZ + 1, CellCountY + 1}.

%% @doc Validate that a backend result matches the canonical NIF-ready
%% `#wg_density_grid{}` and `#wg_aquifer_inputs{}` contract.
-spec validate_output(#worldgen_records:wg_seed_config{}, integer(), integer(), term()) ->
    ok | {error, term()}.
validate_output(
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH
    } = SeedConfig,
    ChunkX,
    ChunkZ,
    {
        #worldgen_records:wg_density_grid{
            chunk_x = GX,
            chunk_z = GZ,
            min_y = GMinY,
            height = GHeight,
            cell_width = GCellW,
            cell_height = GCellH,
            cell_count_xz = GCellXZ,
            cell_count_y = GCellY,
            corner_count_xz = GCornerXZ,
            corner_count_y = GCornerY,
            final_density = FinalDensity,
            preliminary_surface_level = PrelimSurface
        },
        #worldgen_records:wg_aquifer_inputs{
            chunk_x = AX,
            chunk_z = AZ,
            barrier = Barrier,
            fluid_level_floodedness = Floodedness,
            fluid_level_spread = Spread,
            lava = Lava,
            vein_toggle = VeinToggle,
            vein_ridged = VeinRidged,
            vein_gap = VeinGap
        }
    }
) ->
    {ExpectedCellXZ, ExpectedCellY, ExpectedCornerXZ, ExpectedCornerY} = grid_dimensions(SeedConfig),
    ExpectedDensityBytes = ExpectedCornerXZ * ExpectedCornerXZ * ExpectedCornerY * 8,
    ExpectedSurfaceBytes = ExpectedCornerXZ * ExpectedCornerXZ * 8,
    Checks = [
        {grid_coords, GX =:= ChunkX andalso GZ =:= ChunkZ},
        {aquifer_coords, AX =:= ChunkX andalso AZ =:= ChunkZ},
        {vertical_bounds, GMinY =:= MinY andalso GHeight =:= Height},
        {cell_size, GCellW =:= CellW andalso GCellH =:= CellH},
        {grid_counts,
            GCellXZ =:= ExpectedCellXZ andalso
            GCellY =:= ExpectedCellY andalso
            GCornerXZ =:= ExpectedCornerXZ andalso
            GCornerY =:= ExpectedCornerY},
        {final_density_size,
            is_binary(FinalDensity) andalso byte_size(FinalDensity) =:= ExpectedDensityBytes},
        {preliminary_surface_size,
            is_binary(PrelimSurface) andalso byte_size(PrelimSurface) =:= ExpectedSurfaceBytes},
        {aquifer_binaries,
            is_binary(Barrier) andalso
            is_binary(Floodedness) andalso
            is_binary(Spread) andalso
            is_binary(Lava) andalso
            is_binary(VeinToggle) andalso
            is_binary(VeinRidged) andalso
            is_binary(VeinGap)}
    ],
    case [Name || {Name, false} <- Checks] of
        [] -> ok;
        Failed -> {error, {contract_mismatch, Failed}}
    end;
validate_output(_SeedConfig, _ChunkX, _ChunkZ, Other) ->
    {error, {invalid_return_shape, Other}}.
