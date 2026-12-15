-module(chunk_records).
-export_type([bpe/0, palette/0]).
-export_record([
    paletted_container,
    chunk_section,
    chunk_column,
    'minecraft:level_chunk_with_light',
    block_entity
]).

-type bpe() :: non_neg_integer().
-type palette() ::
      non_neg_integer()
    | #{non_neg_integer() => non_neg_integer()}.
%% Paletted Container Record
-record #paletted_container{
    bits_per_entry :: bpe(),
    type :: single_valued | indirect | direct,
    palette_index_to_id :: palette(),
    palette_id_to_index :: palette(),
    top_index :: non_neg_integer(),
    data :: array:array(non_neg_integer())
}.
%% Chunk Section Record
-record #chunk_section{
    non_air_blocks  = 0 :: integer(),                % 16-bit short
    fluid_count  = 0 :: integer(),                % 16-bit short
    block_states     :: #paletted_container{},   % 4,096 entries (16x16x16)
    biomes           :: #paletted_container{}    % 64 entries (4x4x4)
}.

-record #chunk_column{
    x :: integer(),
    z :: integer(),
    min_y :: integer(),
    max_y :: integer(),
    chunk_sections :: #{integer() => #chunk_section{}},
    heightmaps = #{} :: #{atom() => [integer()]},
    block_entities = [] :: list(),
    light = undefined :: undefined | #packet_records:light_data{}
}.

-record #'minecraft:level_chunk_with_light'{
    chunk_x,
    chunk_z,
    heightmaps,
    data,
    block_entities,
    light
}.

-record #block_entity{
    packed_xz :: integer(),
    y :: integer(),
    type :: string(),
    nbt_data :: binary()
}.
