%%%-------------------------------------------------------------------
%%% @doc Staged `ProtoChunk` -> `#chunk_column{}` worldgen pipeline.
%%%
%%% Coordinates stage metadata (neighbor radii & ordering) and runs
%%% per-chunk generation over `wg_noise_backend` into bulk-finalized
%%% `#chunk_column{}` records ready for `chunk_manager` and packet
%%% serialization.
%%% @end
%%%-------------------------------------------------------------------
-module(wg_pipeline).

-export([
    stages/0,
    stage_index/1,
    stage_neighbor_radius/1,
    new_proto_chunk/2,
    new_proto_chunk/3,
    run_noise_stage/2,
    run_noise_stage/3,
    finalize_chunk/1,
    generate_chunk/2,
    generate_chunk/3,
    generate_chunk/4
]).

%% @doc Ordered list of vanilla chunk generation stages.
-spec stages() -> [worldgen_records:wg_stage()].
stages() ->
    [
        empty,
        structure_starts,
        structure_references,
        biomes,
        noise,
        surface,
        carvers,
        features,
        initialize_light,
        light,
        spawn,
        full
    ].

%% @doc Zero-based ordinal index of a `wg_stage()`.
-spec stage_index(worldgen_records:wg_stage()) -> 0..11.
stage_index(empty) -> 0;
stage_index(structure_starts) -> 1;
stage_index(structure_references) -> 2;
stage_index(biomes) -> 3;
stage_index(noise) -> 4;
stage_index(surface) -> 5;
stage_index(carvers) -> 6;
stage_index(features) -> 7;
stage_index(initialize_light) -> 8;
stage_index(light) -> 9;
stage_index(spawn) -> 10;
stage_index(full) -> 11;
stage_index(Other) -> error({unknown_stage, Other}).

%% @doc Required neighbor chunk radius `R` for stage `S` (Section 3.5).
-spec stage_neighbor_radius(worldgen_records:wg_stage()) -> 0 | 1 | 8.
stage_neighbor_radius(structure_references) -> 8;
stage_neighbor_radius(features) -> 1;
stage_neighbor_radius(light) -> 1;
stage_neighbor_radius(Stage) ->
    _ = stage_index(Stage),
    0.

%% @doc Allocate an `empty` `#proto_chunk{}` using `wg_config:seed_config()`.
-spec new_proto_chunk(integer(), integer()) -> #worldgen_records:proto_chunk{}.
new_proto_chunk(ChunkX, ChunkZ) ->
    new_proto_chunk(wg_config:seed_config(), ChunkX, ChunkZ).

%% @doc Allocate an `empty` `#proto_chunk{}` from an explicit `#wg_seed_config{}`.
-spec new_proto_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) -> #worldgen_records:proto_chunk{}.
new_proto_chunk(#worldgen_records:wg_seed_config{min_y = MinY, height = Height}, ChunkX, ChunkZ)
  when is_integer(ChunkX), is_integer(ChunkZ) ->
    #worldgen_records:proto_chunk{
        x = ChunkX,
        z = ChunkZ,
        min_y = MinY,
        max_y = MinY + Height,
        status = empty
    }.

%% @doc Execute the `noise` stage on a `#proto_chunk{}` using the configured backend.
-spec run_noise_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) -> #worldgen_records:proto_chunk{}.
run_noise_stage(ProtoChunk, SeedConfig) ->
    run_noise_stage(ProtoChunk, SeedConfig, #{}).

%% @doc Execute the `noise` stage on a `#proto_chunk{}` with optional `#{noise_backend => Mod}`.
-spec run_noise_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}, map()) -> #worldgen_records:proto_chunk{}.
run_noise_stage(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        sea_level = SeaLevel,
        default_block = DefaultBlock,
        default_fluid = DefaultFluid
    } = SeedConfig,
    Opts
) when is_map(Opts) ->
    {DensityGrid, AquiferInputs} = case maps:find(noise_backend, Opts) of
        {ok, BackendMod} ->
            wg_noise_backend:evaluate_chunk(BackendMod, SeedConfig, ChunkX, ChunkZ);
        error ->
            wg_noise_backend:evaluate_chunk(SeedConfig, ChunkX, ChunkZ)
    end,
    Air = air_state_id(),
    MinSec = MinY bsr 4,
    MaxSec = (MinY + Height - 1) bsr 4,
    Sections = build_noise_sections(
        MinSec,
        MaxSec,
        DensityGrid,
        SeaLevel,
        DefaultBlock,
        DefaultFluid,
        Air,
        #{}
    ),
    ProtoChunk#worldgen_records:proto_chunk{
        status = noise,
        density_grid = DensityGrid,
        aquifer_inputs = AquiferInputs,
        sections = Sections
    }.

%% @doc Finalize a `#proto_chunk{}` into a `#chunk_column{}` in one bulk pass per section.
-spec finalize_chunk(#worldgen_records:proto_chunk{}) -> #chunk_records:chunk_column{}.
finalize_chunk(#worldgen_records:proto_chunk{
    x = ChunkX,
    z = ChunkZ,
    min_y = MinY,
    max_y = MaxY,
    sections = RawSections,
    biomes = RawBiomes
}) ->
    Air = air_state_id(),
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    ChunkSections = lists:foldl(
        fun(SecIdx, Acc) ->
            Blocks = maps:get(SecIdx, RawSections, {uniform, Air}),
            Biomes = maps:get(SecIdx, RawBiomes, 0),
            Section = chunk:build_section_from_blocks(Blocks, Biomes),
            Acc#{SecIdx => Section}
        end,
        #{},
        lists:seq(MinSec, MaxSec)
    ),
    #chunk_records:chunk_column{
        x = ChunkX,
        z = ChunkZ,
        min_y = MinY,
        max_y = MaxY,
        chunk_sections = ChunkSections
    }.

%% @doc Generate a `#chunk_column{}` for `{ChunkX, ChunkZ}` using `wg_config:seed_config()`.
-spec generate_chunk(integer(), integer()) -> #chunk_records:chunk_column{}.
generate_chunk(ChunkX, ChunkZ) ->
    generate_chunk(wg_config:seed_config(), ChunkX, ChunkZ).

%% @doc Generate a `#chunk_column{}` using an explicit `#wg_seed_config{}`.
-spec generate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) -> #chunk_records:chunk_column{}.
generate_chunk(SeedConfig, ChunkX, ChunkZ) ->
    generate_chunk(SeedConfig, ChunkX, ChunkZ, #{}).

%% @doc Generate a `#chunk_column{}` using an explicit `#wg_seed_config{}` and options.
-spec generate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer(), map()) -> #chunk_records:chunk_column{}.
generate_chunk(#worldgen_records:wg_seed_config{} = SeedConfig, ChunkX, ChunkZ, Opts)
  when is_integer(ChunkX), is_integer(ChunkZ), is_map(Opts) ->
    P0 = new_proto_chunk(SeedConfig, ChunkX, ChunkZ),
    P1 = run_noise_stage(P0, SeedConfig, Opts),
    finalize_chunk(P1).

%%====================================================================
%% Internal helpers
%%====================================================================

air_state_id() ->
    case wg_blocks:is_initialized() of
        true -> wg_blocks:air();
        false -> 0
    end.

build_noise_sections(SecIdx, MaxSec, _Grid, _SeaLevel, _DefaultBlock, _DefaultFluid, _Air, Acc)
  when SecIdx > MaxSec ->
    Acc;
build_noise_sections(SecIdx, MaxSec, Grid, SeaLevel, DefaultBlock, DefaultFluid, Air, Acc) ->
    SectionBlocks = build_section_blocks(SecIdx, Grid, SeaLevel, DefaultBlock, DefaultFluid, Air),
    build_noise_sections(
        SecIdx + 1,
        MaxSec,
        Grid,
        SeaLevel,
        DefaultBlock,
        DefaultFluid,
        Air,
        Acc#{SecIdx => SectionBlocks}
    ).

build_section_blocks(
    SecIdx,
    #worldgen_records:wg_density_grid{min_y = MinY, cell_height = CellH, corner_count_y = CornerY} = Grid,
    SeaLevel,
    DefaultBlock,
    DefaultFluid,
    Air
) ->
    SecMinY = SecIdx bsl 4,
    SecMaxY = SecMinY + 15,
    CYMin = (SecMinY - MinY) div CellH,
    CYMax = min(CornerY - 1, ((SecMaxY - MinY) div CellH) + 1),
    case classify_section_corners(Grid, CYMin, CYMax) of
        all_solid ->
            {uniform, DefaultBlock};
        all_empty when SecMaxY < SeaLevel ->
            {uniform, DefaultFluid};
        all_empty when SecMinY >= SeaLevel ->
            {uniform, Air};
        _ ->
            %% Emit in Y -> Z -> X order matching index = X + (Z bsl 4) + (Y bsl 8).
            [
                begin
                    WorldY = SecMinY + Y,
                    Density = wg_noise_chunk:sample_block_density(Grid, X, WorldY, Z),
                    if
                        Density > 0.0 -> DefaultBlock;
                        WorldY < SeaLevel -> DefaultFluid;
                        true -> Air
                    end
                end
                || Y <- lists:seq(0, 15),
                   Z <- lists:seq(0, 15),
                   X <- lists:seq(0, 15)
            ]
    end.

classify_section_corners(#worldgen_records:wg_density_grid{corner_count_xz = CornerXZ} = Grid, CYMin, CYMax) ->
    classify_cx(0, CornerXZ, CYMin, CYMax, Grid, undefined).

classify_cx(CX, CornerXZ, _CYMin, _CYMax, _Grid, Acc) when CX >= CornerXZ ->
    Acc;
classify_cx(CX, CornerXZ, CYMin, CYMax, Grid, Acc) ->
    case classify_cz(CX, 0, CornerXZ, CYMin, CYMax, Grid, Acc) of
        mixed -> mixed;
        Acc1 -> classify_cx(CX + 1, CornerXZ, CYMin, CYMax, Grid, Acc1)
    end.

classify_cz(_CX, CZ, CornerXZ, _CYMin, _CYMax, _Grid, Acc) when CZ >= CornerXZ ->
    Acc;
classify_cz(CX, CZ, CornerXZ, CYMin, CYMax, Grid, Acc) ->
    case classify_cy(CX, CZ, CYMin, CYMax, Grid, Acc) of
        mixed -> mixed;
        Acc1 -> classify_cz(CX, CZ + 1, CornerXZ, CYMin, CYMax, Grid, Acc1)
    end.

classify_cy(_CX, _CZ, CY, CYMax, _Grid, Acc) when CY > CYMax ->
    Acc;
classify_cy(CX, CZ, CY, CYMax, Grid, Acc) ->
    D = wg_noise_chunk:get_corner_density(Grid, CX, CY, CZ),
    Kind = if D > 0.0 -> all_solid; true -> all_empty end,
    case Acc of
        undefined -> classify_cy(CX, CZ, CY + 1, CYMax, Grid, Kind);
        Kind -> classify_cy(CX, CZ, CY + 1, CYMax, Grid, Kind);
        _ -> mixed
    end.
