-module(wg_pipeline).
-moduledoc """
Staged `ProtoChunk` -> `#chunk_column{}` worldgen pipeline.

Coordinates stage metadata (neighbor radii & ordering) and runs
per-chunk generation (`biomes` -> `noise` -> `surface` -> `full`)
over `wg_noise_backend`, `wg_biome_source`, `wg_aquifer`, `wg_ore_vein`,
`wg_surface`, and `wg_heightmaps` into bulk-finalized `#chunk_column{}`
records ready for `chunk_manager` and packet serialization.
""".

-export([
    stages/0,
    stage_index/1,
    prev_stage/1,
    next_stage/1,
    stage_neighbor_radius/1,
    stage_lease/1,
    new_proto_chunk/2,
    new_proto_chunk/3,
    run_structure_starts_stage/2,
    run_structure_references_stage/2,
    run_structure_references_stage/3,
    run_biomes_stage/2,
    run_noise_stage/2,
    run_noise_stage/3,
    run_surface_stage/2,
    run_carvers_stage/2,
    run_features_stage/2,
    run_features_stage/3,
    run_initialize_light_stage/2,
    run_light_stage/2,
    run_light_stage/3,
    run_spawn_stage/2,
    update_heightmaps/1,
    finalize_chunk/1,
    generate_chunk/2,
    generate_chunk/3,
    generate_chunk/4
]).

-doc "Ordered list of vanilla chunk generation stages.".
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

-doc "Zero-based ordinal index of a `wg_stage()`.".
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

-doc "Required neighbor chunk radius `R` for stage `S` (Section 3.5).".
-spec stage_neighbor_radius(worldgen_records:wg_stage()) -> 0 | 1 | 8.
stage_neighbor_radius(structure_references) -> 8;
stage_neighbor_radius(features) -> 1;
stage_neighbor_radius(light) -> 1;
stage_neighbor_radius(Stage) ->
    _ = stage_index(Stage),
    0.

-doc "Return the immediate predecessor stage of `Stage`.".
-spec prev_stage(worldgen_records:wg_stage()) -> worldgen_records:wg_stage().
prev_stage(structure_starts) -> empty;
prev_stage(structure_references) -> structure_starts;
prev_stage(biomes) -> structure_references;
prev_stage(noise) -> biomes;
prev_stage(surface) -> noise;
prev_stage(carvers) -> surface;
prev_stage(features) -> carvers;
prev_stage(initialize_light) -> features;
prev_stage(light) -> initialize_light;
prev_stage(spawn) -> light;
prev_stage(full) -> spawn;
prev_stage(empty) -> error(no_prev_stage_for_empty).

-doc "Return the immediate successor stage of `Stage`.".
-spec next_stage(worldgen_records:wg_stage()) -> worldgen_records:wg_stage().
next_stage(empty) -> structure_starts;
next_stage(structure_starts) -> structure_references;
next_stage(structure_references) -> biomes;
next_stage(biomes) -> noise;
next_stage(noise) -> surface;
next_stage(surface) -> carvers;
next_stage(carvers) -> features;
next_stage(features) -> initialize_light;
next_stage(initialize_light) -> light;
next_stage(light) -> spawn;
next_stage(spawn) -> full;
next_stage(full) -> error(no_next_stage_for_full).

-doc "Return the `wg_scheduler` lease mode required for `Stage`.".
-spec stage_lease(worldgen_records:wg_stage()) -> single | region_3x3.
stage_lease(features) -> region_3x3;
stage_lease(light) -> region_3x3;
stage_lease(Stage) ->
    _ = stage_index(Stage),
    single.

-doc "Allocate an `empty` `#proto_chunk{}` using `wg_config:seed_config()`.".
-spec new_proto_chunk(integer(), integer()) -> #worldgen_records:proto_chunk{}.
new_proto_chunk(ChunkX, ChunkZ) ->
    new_proto_chunk(wg_config:seed_config(), ChunkX, ChunkZ).

-doc "Allocate an `empty` `#proto_chunk{}` from an explicit `#wg_seed_config{}`.".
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

-doc "Execute the `structure_starts` stage on a `#proto_chunk{}`.".
-spec run_structure_starts_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_structure_starts_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    wg_structures:run_structure_starts(ProtoChunk, SeedConfig).

-doc "Execute the `structure_references` stage on a `#proto_chunk{}`.".
-spec run_structure_references_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_structure_references_stage(ProtoChunk, SeedConfig) ->
    run_structure_references_stage(ProtoChunk, SeedConfig, #{}).

-doc "Execute the `structure_references` stage with precomputed neighbor `#proto_chunk{}`s.".
-spec run_structure_references_stage(
    #worldgen_records:proto_chunk{},
    #worldgen_records:wg_seed_config{},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}}
) -> #worldgen_records:proto_chunk{}.
run_structure_references_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig, NeighborMap) ->
    wg_structures:run_structure_references(ProtoChunk, SeedConfig, NeighborMap).

-doc "Execute the `biomes` stage on a `#proto_chunk{}`.".
-spec run_biomes_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_biomes_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    wg_biome_source:populate_chunk_biomes(ProtoChunk, SeedConfig).

-doc "Execute the `noise` stage on a `#proto_chunk{}` using the configured backend.".
-spec run_noise_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_noise_stage(ProtoChunk, SeedConfig) ->
    run_noise_stage(ProtoChunk, SeedConfig, #{}).

-doc "Execute the `noise` stage on a `#proto_chunk{}` with optional `#{noise_backend => Mod}`.".
-spec run_noise_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}, map()) ->
    #worldgen_records:proto_chunk{}.
run_noise_stage(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        sea_level = SeaLevel,
        aquifers_enabled = AquifersEnabled,
        ore_veins_enabled = OreVeinsEnabled,
        default_block = DefaultBlock,
        default_fluid = DefaultFluid,
        noise_router = NoiseRouter
    } = SeedConfig,
    Opts
) when is_map(Opts) ->
    {DensityGrid, AquiferInputs} = case maps:find(noise_backend, Opts) of
        {ok, BackendMod} when is_atom(BackendMod) ->
            wg_noise_backend:evaluate_chunk(BackendMod, SeedConfig, ChunkX, ChunkZ);
        _ ->
            wg_noise_backend:evaluate_chunk(SeedConfig, ChunkX, ChunkZ)
    end,
    AquiferState = case AquifersEnabled andalso
                        NoiseRouter =/= undefined andalso
                        AquiferInputs#worldgen_records:wg_aquifer_inputs.barrier =/= <<>> of
        true ->
            wg_blocks:ensure_initialized(),
            wg_aquifer:new(SeedConfig, DensityGrid, AquiferInputs);
        false ->
            undefined
    end,
    VeinState = case OreVeinsEnabled andalso
                     AquiferInputs#worldgen_records:wg_aquifer_inputs.vein_toggle =/= <<>> of
        true ->
            wg_blocks:ensure_initialized(),
            wg_ore_vein:new(SeedConfig, DensityGrid, AquiferInputs);
        false ->
            undefined
    end,
    Air = air_state_id(),
    MinSec = MinY bsr 4,
    MaxSec = (MinY + Height - 1) bsr 4,
    Sections = build_noise_sections(
        MinSec,
        MaxSec,
        DensityGrid,
        AquiferState,
        VeinState,
        SeaLevel,
        DefaultBlock,
        DefaultFluid,
        Air,
        #{}
    ),
    Proto1 = ProtoChunk#worldgen_records:proto_chunk{
        status = noise,
        density_grid = DensityGrid,
        aquifer_inputs = AquiferInputs,
        aquifer_state = AquiferState,
        sections = Sections
    },
    update_heightmaps(Proto1).

-doc "Execute the `surface` stage on a `#proto_chunk{}` and refresh its heightmaps.".
-spec run_surface_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_surface_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    Proto1 = wg_surface:apply_surface(ProtoChunk, SeedConfig),
    update_heightmaps(Proto1).

-doc "Execute the `carvers` stage on a `#proto_chunk{}` and refresh its heightmaps.".
-spec run_carvers_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_carvers_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    Proto1 = wg_carvers:apply_carvers(ProtoChunk, SeedConfig),
    update_heightmaps(Proto1).

-doc "Execute the `features` stage on a single `#proto_chunk{}` (1x1 fallback) and refresh its heightmaps.".
-spec run_features_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_features_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    Proto1 = wg_features:apply_features(ProtoChunk, SeedConfig),
    update_heightmaps(Proto1).

-doc "Execute the `features` stage over a 3x3 chunk map centered at `Center`, refreshing the center chunk's heightmaps.".
-spec run_features_stage(
    {integer(), integer()},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}},
    #worldgen_records:wg_seed_config{}
) -> #{{integer(), integer()} => #worldgen_records:proto_chunk{}}.
run_features_stage(Center, ProtoMap, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    OutMap = wg_features:apply_features(Center, ProtoMap, SeedConfig),
    CenterProto = update_heightmaps(maps:get(Center, OutMap)),
    OutMap#{Center => CenterProto}.

-doc "Execute the `initialize_light` stage on a `#proto_chunk{}`.".
-spec run_initialize_light_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_initialize_light_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    wg_light:initialize_light(ProtoChunk, SeedConfig).

-doc "Execute the `light` stage on a single `#proto_chunk{}` (1x1 fallback).".
-spec run_light_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_light_stage(#worldgen_records:proto_chunk{} = ProtoChunk, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    wg_light:propagate_light(ProtoChunk, SeedConfig).

-doc "Execute the `light` stage over a 3x3 chunk map centered at `Center`.".
-spec run_light_stage(
    {integer(), integer()},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}},
    #worldgen_records:wg_seed_config{}
) -> #{{integer(), integer()} => #worldgen_records:proto_chunk{}}.
run_light_stage(Center, ProtoMap, #worldgen_records:wg_seed_config{} = SeedConfig) ->
    wg_light:propagate_light(Center, ProtoMap, SeedConfig).

-doc "Execute the `spawn` stage on a `#proto_chunk{}` (deterministic initial creature spawn placements).".
-spec run_spawn_stage(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_spawn_stage(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{disable_mob_generation = true}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = spawn};
run_spawn_stage(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = spawn};
run_spawn_stage(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{seed = Seed, legacy_random_source = LegacyRandom}
) ->
    Entities = compute_initial_spawns(ProtoChunk, Seed, ChunkX, ChunkZ, LegacyRandom),
    ProtoChunk#worldgen_records:proto_chunk{
        status = spawn,
        spawn_entities = Entities
    }.

-doc "Recompute all 5 packed heightmaps on `#proto_chunk.heightmaps`.".
-spec update_heightmaps(#worldgen_records:proto_chunk{}) -> #worldgen_records:proto_chunk{}.
update_heightmaps(#worldgen_records:proto_chunk{} = ProtoChunk) ->
    Heightmaps = wg_heightmaps:compute_all(ProtoChunk),
    ProtoChunk#worldgen_records:proto_chunk{heightmaps = Heightmaps}.

-doc "Finalize a `#proto_chunk{}` into a `#chunk_column{}` in one bulk pass per section.".
-spec finalize_chunk(#worldgen_records:proto_chunk{}) -> #chunk_records:chunk_column{}.
finalize_chunk(#worldgen_records:proto_chunk{
    x = ChunkX,
    z = ChunkZ,
    min_y = MinY,
    max_y = MaxY,
    sections = RawSections,
    biomes = RawBiomes,
    heightmaps = RawHeightmaps,
    block_entities = BlockEntities,
    light_data = MaybeLightData,
    sky_light = SkyLight,
    block_light = BlockLight
} = ProtoChunk) ->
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
    Heightmaps = case map_size(RawHeightmaps) of
        0 -> wg_heightmaps:compute_all(ProtoChunk);
        _ -> RawHeightmaps
    end,
    LightData = case MaybeLightData of
        #packet_records:light_data{} = LD ->
            LD;
        undefined when map_size(SkyLight) > 0; map_size(BlockLight) > 0 ->
            wg_light:to_light_data(ProtoChunk);
        undefined ->
            undefined
    end,
    #chunk_records:chunk_column{
        x = ChunkX,
        z = ChunkZ,
        min_y = MinY,
        max_y = MaxY,
        chunk_sections = ChunkSections,
        heightmaps = Heightmaps,
        block_entities = BlockEntities,
        light = LightData
    }.

-doc "Generate a `#chunk_column{}` for `{ChunkX, ChunkZ}` using `wg_config:seed_config()`.".
-spec generate_chunk(integer(), integer()) -> #chunk_records:chunk_column{}.
generate_chunk(ChunkX, ChunkZ) ->
    generate_chunk(wg_config:seed_config(), ChunkX, ChunkZ).

-doc "Generate a `#chunk_column{}` using an explicit `#wg_seed_config{}`.".
-spec generate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) -> #chunk_records:chunk_column{}.
generate_chunk(SeedConfig, ChunkX, ChunkZ) ->
    generate_chunk(SeedConfig, ChunkX, ChunkZ, #{}).

-doc "Generate a `#chunk_column{}` using an explicit `#wg_seed_config{}` and options.".
-spec generate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer(), map()) -> #chunk_records:chunk_column{}.
generate_chunk(#worldgen_records:wg_seed_config{} = SeedConfig, ChunkX, ChunkZ, Opts)
  when is_integer(ChunkX), is_integer(ChunkZ), is_map(Opts) ->
    P0 = new_proto_chunk(SeedConfig, ChunkX, ChunkZ),
    P1 = run_structure_starts_stage(P0, SeedConfig),
    P2 = run_structure_references_stage(P1, SeedConfig),
    P3 = run_biomes_stage(P2, SeedConfig),
    P4 = run_noise_stage(P3, SeedConfig, Opts),
    P5 = run_surface_stage(P4, SeedConfig),
    P6 = run_carvers_stage(P5, SeedConfig),
    P7 = run_features_stage(P6, SeedConfig),
    P8 = run_initialize_light_stage(P7, SeedConfig),
    P9 = run_light_stage(P8, SeedConfig),
    P10 = run_spawn_stage(P9, SeedConfig),
    finalize_chunk(P10).

%%====================================================================
%% Internal Helpers
%%====================================================================

compute_initial_spawns(
    #worldgen_records:proto_chunk{biomes = RawBiomes} = ProtoChunk,
    Seed, ChunkX, ChunkZ, LegacyRandom
) ->
    wg_biome_source:ensure_initialized(),
    BaseX = ChunkX * 16,
    BaseZ = ChunkZ * 16,
    Rng0 = case LegacyRandom of
        true -> wg_random:legacy_from_seed(Seed bxor (ChunkX * 341873128712) bxor (ChunkZ * 132897987541));
        false -> wg_random:from_seed(Seed bxor (ChunkX * 341873128712) bxor (ChunkZ * 132897987541))
    end,
    {Roll, Rng1} = wg_random:next_float(Rng0),
    if
        Roll > 0.1 ->
            [];
        true ->
            BiomeLookup = wg_biome_source:build_section_biome_lookup(RawBiomes),
            {LX, Rng2} = wg_random:next_int(16, Rng1),
            {LZ, Rng3} = wg_random:next_int(16, Rng2),
            WX = BaseX + LX,
            WZ = BaseZ + LZ,
            Reg = wg_region:from_proto_chunk(ProtoChunk),
            WY = wg_region:get_height(Reg, motion_blocking_no_leaves, WX, WZ),
            BiomeId = wg_biome_source:get_biome_at_block(BiomeLookup, LX, WY, LZ),
            case wg_biome_source:biome_creature_spawners(BiomeId) of
                [] ->
                    [];
                Spawners ->
                    TotalW = lists:sum([maps:get(weight, S, 1) || S <- Spawners]),
                    {Pick, Rng4} = wg_random:next_int(max(1, TotalW), Rng3),
                    Chosen = pick_spawner_weighted(Spawners, Pick),
                    MinC = maps:get(min_count, Chosen, 1),
                    MaxC = maps:get(max_count, Chosen, MinC),
                    {Extra, _Rng5} = wg_random:next_int(max(1, MaxC - MinC + 1), Rng4),
                    Count = MinC + Extra,
                    [
                        #{
                            type => maps:get(type, Chosen),
                            x => float(WX) + 0.5,
                            y => float(WY),
                            z => float(WZ) + 0.5
                        }
                        || _ <- lists:seq(1, Count)
                    ]
            end
    end.

pick_spawner_weighted([#{weight := W} = S | Rest], Rem) ->
    if
        Rem < W orelse Rest =:= [] -> S;
        true -> pick_spawner_weighted(Rest, Rem - W)
    end.

air_state_id() ->
    case wg_blocks:is_initialized() of
        true -> wg_blocks:air();
        false -> 0
    end.

build_noise_sections(SecIdx, MaxSec, _Grid, _Aq, _Vein, _SeaLevel, _DefaultBlock, _DefaultFluid, _Air, Acc)
  when SecIdx > MaxSec ->
    Acc;
build_noise_sections(SecIdx, MaxSec, Grid, Aq, Vein, SeaLevel, DefaultBlock, DefaultFluid, Air, Acc) ->
    SectionBlocks = build_section_blocks(
        SecIdx, Grid, Aq, Vein, SeaLevel, DefaultBlock, DefaultFluid, Air
    ),
    build_noise_sections(
        SecIdx + 1, MaxSec, Grid, Aq, Vein, SeaLevel, DefaultBlock, DefaultFluid, Air,
        Acc#{SecIdx => SectionBlocks}
    ).

build_section_blocks(
    SecIdx,
    #worldgen_records:wg_density_grid{min_y = MinY, cell_height = CellH, corner_count_y = CornerY} = Grid,
    AquiferState,
    VeinState,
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
            case VeinState =/= undefined andalso wg_ore_vein:section_has_veins(VeinState, SecIdx) of
                false ->
                    {uniform, DefaultBlock};
                true ->
                    build_mixed_section(
                        SecMinY, Grid, AquiferState, VeinState, SeaLevel, DefaultBlock, DefaultFluid, Air
                    )
            end;
        all_empty ->
            case AquiferState of
                undefined ->
                    if
                        SecMaxY < SeaLevel -> {uniform, DefaultFluid};
                        SecMinY >= SeaLevel -> {uniform, Air};
                        true ->
                            build_mixed_section(
                                SecMinY, Grid, AquiferState, VeinState, SeaLevel, DefaultBlock, DefaultFluid, Air
                            )
                    end;
                _ ->
                    {MinPrelim, MaxPrelim} = wg_aquifer:prelim_bounds(AquiferState),
                    if
                        SecMinY >= SeaLevel andalso float(SecMinY) > MaxPrelim + 12.0 ->
                            {uniform, Air};
                        SecMaxY < SeaLevel andalso float(SecMinY) >= MaxPrelim - 8.0 andalso float(SecMinY) >= MinPrelim - 12.0 ->
                            {uniform, DefaultFluid};
                        true ->
                            build_mixed_section(
                                SecMinY, Grid, AquiferState, VeinState, SeaLevel, DefaultBlock, DefaultFluid, Air
                            )
                    end
            end;
        mixed ->
            build_mixed_section(
                SecMinY, Grid, AquiferState, VeinState, SeaLevel, DefaultBlock, DefaultFluid, Air
            )
    end.

build_mixed_section(SecMinY, Grid, AquiferState, VeinState, SeaLevel, DefaultBlock, DefaultFluid, Air) ->
    %% Emit in Y -> Z -> X order matching index = X + (Z bsl 4) + (Y bsl 8).
    [
        begin
            WorldY = SecMinY + Y,
            Density = wg_noise_chunk:sample_block_density(Grid, X, WorldY, Z),
            if
                Density > 0.0 ->
                    case VeinState of
                        undefined -> DefaultBlock;
                        _ -> wg_ore_vein:sample_block(VeinState, X, WorldY, Z, DefaultBlock)
                    end;
                true ->
                    case AquiferState of
                        undefined ->
                            if
                                WorldY < SeaLevel -> DefaultFluid;
                                true -> Air
                            end;
                        _ ->
                            wg_aquifer:compute_fluid(AquiferState, X, WorldY, Z, Density, DefaultBlock)
                    end
            end
        end
        || Y <- lists:seq(0, 15),
           Z <- lists:seq(0, 15),
           X <- lists:seq(0, 15)
    ].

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
