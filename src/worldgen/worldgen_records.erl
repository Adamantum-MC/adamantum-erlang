-module(worldgen_records).
-moduledoc """
Shared records and types for the worldgen subsystem (`src/worldgen/`).
""".
-export_type([wg_stage/0]).
-export_record([
    wg_noise_params,
    wg_noise_router,
    wg_seed_config,
    wg_density_grid,
    wg_aquifer_inputs,
    wg_structure_piece,
    wg_structure_start,
    proto_chunk
]).

-type wg_stage() ::
      empty
    | structure_starts
    | structure_references
    | biomes
    | noise
    | surface
    | carvers
    | features
    | initialize_light
    | light
    | spawn
    | full.

-record #wg_noise_params{
    name :: binary(),
    first_octave :: integer(),
    amplitudes :: [float()]
}.

-record #wg_noise_router{
    seed = 0 :: integer(),
    legacy_random_source = false :: boolean(),
    barrier :: wg_density:ast(),
    fluid_level_floodedness :: wg_density:ast(),
    fluid_level_spread :: wg_density:ast(),
    lava :: wg_density:ast(),
    temperature :: wg_density:ast(),
    vegetation :: wg_density:ast(),
    continents :: wg_density:ast(),
    erosion :: wg_density:ast(),
    depth :: wg_density:ast(),
    ridges :: wg_density:ast(),
    preliminary_surface_level :: wg_density:ast(),
    final_density :: wg_density:ast(),
    vein_toggle :: wg_density:ast(),
    vein_ridged :: wg_density:ast(),
    vein_gap :: wg_density:ast()
}.

-record #wg_seed_config{
    dimension = overworld :: atom(),
    seed = 0 :: integer(),
    min_y = -64 :: integer(),
    height = 384 :: pos_integer(),
    size_horizontal = 1 :: pos_integer(),
    size_vertical = 2 :: pos_integer(),
    cell_width = 4 :: pos_integer(),
    cell_height = 8 :: pos_integer(),
    sea_level = 63 :: integer(),
    aquifers_enabled = true :: boolean(),
    ore_veins_enabled = true :: boolean(),
    legacy_random_source = false :: boolean(),
    disable_mob_generation = false :: boolean(),
    default_block = 1 :: non_neg_integer(),
    default_fluid = 86 :: non_neg_integer(),
    default_block_name = <<"minecraft:stone">> :: binary(),
    default_fluid_name = <<"minecraft:water">> :: binary(),
    default_fluid_properties = #{<<"level">> => <<"0">>} :: #{binary() => binary()},
    noise_params = #{} :: #{binary() => #wg_noise_params{}},
    noise_router = undefined :: undefined | #wg_noise_router{},
    surface_rule = undefined :: term()
}.

%% Canonical NIF-ready density grid layout.
%% Both `final_density` and `preliminary_surface_level` pack IEEE-754
%% 64-bit big-endian floats (`<<F:64/big-float>>`):
%%   - `final_density`: `corner_count_xz * corner_count_xz * corner_count_y * 8`
%%     bytes, indexed at `((CX * corner_count_xz + CZ) * corner_count_y + CY) * 8`
%%     where `0 =< CX < corner_count_xz`, `0 =< CZ < corner_count_xz`,
%%     `0 =< CY < corner_count_y`.
%%   - `preliminary_surface_level`: `corner_count_xz * corner_count_xz * 8` bytes,
%%     indexed at `(CX * corner_count_xz + CZ) * 8`.
-record #wg_density_grid{
    chunk_x :: integer(),
    chunk_z :: integer(),
    min_y :: integer(),
    height :: pos_integer(),
    cell_width :: pos_integer(),
    cell_height :: pos_integer(),
    cell_count_xz :: pos_integer(),
    cell_count_y :: pos_integer(),
    corner_count_xz :: pos_integer(),
    corner_count_y :: pos_integer(),
    final_density :: binary(),
    preliminary_surface_level :: binary()
}.

%% Canonical NIF-ready aquifer & ore-vein inputs.
%% Packed IEEE-754 64-bit big-endian float buffers (or empty binaries when
%% disabled or unpopulated by a stage).
-record #wg_aquifer_inputs{
    chunk_x :: integer(),
    chunk_z :: integer(),
    barrier = <<>> :: binary(),
    fluid_level_floodedness = <<>> :: binary(),
    fluid_level_spread = <<>> :: binary(),
    lava = <<>> :: binary(),
    vein_toggle = <<>> :: binary(),
    vein_ridged = <<>> :: binary(),
    vein_gap = <<>> :: binary()
}.

-record #wg_structure_piece{
    template :: binary(),
    origin :: {integer(), integer(), integer()},
    rotation = 0 :: 0 | 90 | 180 | 270,
    bounding_box :: {integer(), integer(), integer(), integer(), integer(), integer()},
    processors = [] :: term(),
    projection = rigid :: rigid | terrain_matching
}.

-record #wg_structure_start{
    structure :: binary(),
    structure_type :: binary(),
    chunk_x :: integer(),
    chunk_z :: integer(),
    bounding_box :: {integer(), integer(), integer(), integer(), integer(), integer()},
    terrain_adaptation = none :: atom(),
    pieces = [] :: [#wg_structure_piece{}]
}.

-record #proto_chunk{
    x :: integer(),
    z :: integer(),
    min_y = -64 :: integer(),
    max_y = 320 :: integer(),
    status = empty :: wg_stage(),
    sections = #{} :: #{integer() => term()},
    biomes = #{} :: #{integer() => non_neg_integer() | [non_neg_integer()]},
    heightmaps = #{} :: #{atom() => [integer()]},
    density_grid = undefined :: undefined | #wg_density_grid{},
    aquifer_inputs = undefined :: undefined | #wg_aquifer_inputs{},
    aquifer_state = undefined :: term(),
    carver_mask = undefined :: term(),
    block_entities = [] :: list(),
    structure_starts = #{} :: map(),
    structure_references = #{} :: map(),
    sky_light = #{} :: #{integer() => binary()},
    block_light = #{} :: #{integer() => binary()},
    light_data = undefined :: undefined | #packet_records:light_data{},
    spawn_entities = [] :: [map()]
}.
