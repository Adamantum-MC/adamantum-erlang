-module(wg_blocks_tests).
-include_lib("eunit/include/eunit.hrl").

wg_blocks_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
      {"init lifecycle, idempotency, and max_state_id", fun test_lifecycle_and_idempotency/0},
      {"common terrain block accessors match registry defaults", fun test_common_accessors/0},
      {"resolve_state_id and state_id for multi-state blocks and errors", fun test_resolve_state_id/0},
      {"predicates for terrain, solid, opaque, transparent, replaceable, and bounds", fun test_predicates/0},
      {"exhaustive full-registry parity with chunk:is_air and chunk:is_fluid", fun test_exhaustive_chunk_parity/0}
     ]}.

setup() ->
    clear_blocks_state(),
    ok.

cleanup(_State) ->
    clear_blocks_state(),
    ok.

clear_blocks_state() ->
    try persistent_term:erase({wg_blocks, table}) catch _:_ -> ok end.

test_lifecycle_and_idempotency() ->
    ?assertEqual(false, wg_blocks:is_initialized()),
    ?assertError(wg_blocks_not_initialized, wg_blocks:max_state_id()),
    ?assertEqual(ok, wg_blocks:init()),
    ?assertEqual(true, wg_blocks:is_initialized()),
    ?assert(wg_blocks:max_state_id() >= 32365),
    %% Idempotent re-init and ensure_initialized succeed cleanly
    ?assertEqual(ok, wg_blocks:init()),
    ?assertEqual(ok, wg_blocks:ensure_initialized()).

test_common_accessors() ->
    ok = wg_blocks:init(),
    Pairs = [
        {wg_blocks:air(), 'minecraft:air'},
        {wg_blocks:cave_air(), 'minecraft:cave_air'},
        {wg_blocks:void_air(), 'minecraft:void_air'},
        {wg_blocks:stone(), 'minecraft:stone'},
        {wg_blocks:deepslate(), 'minecraft:deepslate'},
        {wg_blocks:bedrock(), 'minecraft:bedrock'},
        {wg_blocks:water(), 'minecraft:water'},
        {wg_blocks:lava(), 'minecraft:lava'},
        {wg_blocks:grass_block(), 'minecraft:grass_block'},
        {wg_blocks:dirt(), 'minecraft:dirt'},
        {wg_blocks:coarse_dirt(), 'minecraft:coarse_dirt'},
        {wg_blocks:podzol(), 'minecraft:podzol'},
        {wg_blocks:mycelium(), 'minecraft:mycelium'},
        {wg_blocks:mud(), 'minecraft:mud'},
        {wg_blocks:clay(), 'minecraft:clay'},
        {wg_blocks:sand(), 'minecraft:sand'},
        {wg_blocks:red_sand(), 'minecraft:red_sand'},
        {wg_blocks:sandstone(), 'minecraft:sandstone'},
        {wg_blocks:red_sandstone(), 'minecraft:red_sandstone'},
        {wg_blocks:gravel(), 'minecraft:gravel'},
        {wg_blocks:snow(), 'minecraft:snow'},
        {wg_blocks:snow_block(), 'minecraft:snow_block'},
        {wg_blocks:powder_snow(), 'minecraft:powder_snow'},
        {wg_blocks:ice(), 'minecraft:ice'},
        {wg_blocks:packed_ice(), 'minecraft:packed_ice'},
        {wg_blocks:blue_ice(), 'minecraft:blue_ice'},
        {wg_blocks:granite(), 'minecraft:granite'},
        {wg_blocks:diorite(), 'minecraft:diorite'},
        {wg_blocks:andesite(), 'minecraft:andesite'},
        {wg_blocks:tuff(), 'minecraft:tuff'},
        {wg_blocks:calcite(), 'minecraft:calcite'},
        {wg_blocks:dripstone_block(), 'minecraft:dripstone_block'},
        {wg_blocks:terracotta(), 'minecraft:terracotta'},
        {wg_blocks:copper_ore(), 'minecraft:copper_ore'},
        {wg_blocks:deepslate_copper_ore(), 'minecraft:deepslate_copper_ore'},
        {wg_blocks:raw_copper_block(), 'minecraft:raw_copper_block'},
        {wg_blocks:iron_ore(), 'minecraft:iron_ore'},
        {wg_blocks:deepslate_iron_ore(), 'minecraft:deepslate_iron_ore'},
        {wg_blocks:raw_iron_block(), 'minecraft:raw_iron_block'},
        {wg_blocks:netherrack(), 'minecraft:netherrack'},
        {wg_blocks:end_stone(), 'minecraft:end_stone'},
        {wg_blocks:obsidian(), 'minecraft:obsidian'},
        {wg_blocks:basalt(), 'minecraft:basalt'},
        {wg_blocks:blackstone(), 'minecraft:blackstone'},
        {wg_blocks:soul_sand(), 'minecraft:soul_sand'},
        {wg_blocks:soul_soil(), 'minecraft:soul_soil'}
    ],
    lists:foreach(
        fun({ActualId, AtomName}) ->
            ?assertEqual(block_type_registry:default_state_id(AtomName), ActualId)
        end,
        Pairs
    ).

test_resolve_state_id() ->
    ok = wg_blocks:init(),
    ?assertEqual(wg_blocks:stone(), wg_blocks:default_state_id(<<"minecraft:stone">>)),
    ?assertEqual(wg_blocks:stone(), wg_blocks:default_state_id('minecraft:stone')),

    %% Water level 0 and level 7
    {ok, Water0} = wg_blocks:resolve_state_id(<<"minecraft:water">>, #{<<"level">> => <<"0">>}),
    ?assertEqual(wg_blocks:water(), Water0),
    {ok, Water7} = wg_blocks:resolve_state_id(<<"minecraft:water">>, #{<<"level">> => <<"7">>}),
    ?assertNotEqual(Water0, Water7),
    ?assertEqual(#{<<"level">> => <<"7">>}, wg_blocks:properties(Water7)),

    %% Grass block snowy true/false
    GrassFalse = wg_blocks:state_id(<<"minecraft:grass_block">>, #{<<"snowy">> => <<"false">>}),
    GrassTrue = wg_blocks:state_id(<<"minecraft:grass_block">>, #{<<"snowy">> => <<"true">>}),
    ?assertEqual(wg_blocks:grass_block(), GrassFalse),
    ?assertNotEqual(GrassFalse, GrassTrue),

    %% Deepslate axes
    DeepslateX = wg_blocks:state_id('minecraft:deepslate', #{<<"axis">> => <<"x">>}),
    DeepslateY = wg_blocks:state_id('minecraft:deepslate', #{<<"axis">> => <<"y">>}),
    DeepslateZ = wg_blocks:state_id('minecraft:deepslate', #{<<"axis">> => <<"z">>}),
    ?assertEqual(wg_blocks:deepslate(), DeepslateY),
    ?assertEqual(3, length(lists:usort([DeepslateX, DeepslateY, DeepslateZ]))),

    %% Error cases
    ?assertEqual({error, unknown_block}, wg_blocks:resolve_state_id(<<"minecraft:not_a_block">>, #{})),
    ?assertEqual({error, unknown_state}, wg_blocks:resolve_state_id(<<"minecraft:stone">>, #{<<"axis">> => <<"x">>})),
    ?assertEqual({error, unknown_state}, wg_blocks:resolve_state_id(<<"minecraft:water">>, #{<<"level">> => <<"99">>})),
    ?assertError({unknown_state, _, _}, wg_blocks:state_id(<<"minecraft:water">>, #{<<"level">> => <<"99">>})).

test_predicates() ->
    ok = wg_blocks:init(),
    Air = wg_blocks:air(),
    CaveAir = wg_blocks:cave_air(),
    VoidAir = wg_blocks:void_air(),
    Stone = wg_blocks:stone(),
    Bedrock = wg_blocks:bedrock(),
    Water = wg_blocks:water(),
    Lava = wg_blocks:lava(),
    Glass = wg_blocks:default_state_id(<<"minecraft:glass">>),
    TintedGlass = wg_blocks:default_state_id(<<"minecraft:tinted_glass">>),
    OakLeaves = wg_blocks:default_state_id(<<"minecraft:oak_leaves">>),
    ShortGrass = wg_blocks:default_state_id(<<"minecraft:short_grass">>),
    DoubleSlab = wg_blocks:state_id(<<"minecraft:oak_slab">>, #{<<"type">> => <<"double">>, <<"waterlogged">> => <<"false">>}),
    BottomSlab = wg_blocks:state_id(<<"minecraft:oak_slab">>, #{<<"type">> => <<"bottom">>, <<"waterlogged">> => <<"false">>}),
    WaterloggedSlab = wg_blocks:state_id(<<"minecraft:oak_slab">>, #{<<"type">> => <<"bottom">>, <<"waterlogged">> => <<"true">>}),
    SnowLayer1 = wg_blocks:state_id(<<"minecraft:snow">>, #{<<"layers">> => <<"1">>}),
    SnowLayer8 = wg_blocks:state_id(<<"minecraft:snow">>, #{<<"layers">> => <<"8">>}),

    %% Air
    ?assert(wg_blocks:is_air(Air)),
    ?assert(wg_blocks:is_air(CaveAir)),
    ?assert(wg_blocks:is_air(VoidAir)),
    ?assertNot(wg_blocks:is_air(Stone)),
    ?assert(wg_blocks:is_transparent(Air)),
    ?assertNot(wg_blocks:is_solid(Air)),
    ?assert(wg_blocks:is_replaceable(Air)),

    %% Stone, Deepslate (all 3 axes), Bedrock
    ?assert(wg_blocks:is_stone(Stone)),
    ?assert(wg_blocks:is_solid(Stone)),
    ?assert(wg_blocks:is_opaque(Stone)),
    ?assertNot(wg_blocks:is_transparent(Stone)),
    ?assertNot(wg_blocks:is_fluid(Stone)),
    ?assertNot(wg_blocks:is_replaceable(Stone)),

    ?assert(wg_blocks:is_bedrock(Bedrock)),
    ?assertNot(wg_blocks:is_bedrock(Stone)),

    lists:foreach(
        fun(Axis) ->
            Id = wg_blocks:state_id(<<"minecraft:deepslate">>, #{<<"axis">> => Axis}),
            ?assert(wg_blocks:is_deepslate(Id)),
            ?assert(wg_blocks:is_solid(Id)),
            ?assert(wg_blocks:is_opaque(Id))
        end,
        [<<"x">>, <<"y">>, <<"z">>]
    ),
    ?assertNot(wg_blocks:is_deepslate(Stone)),

    %% Fluids
    ?assert(wg_blocks:is_water(Water)),
    ?assert(wg_blocks:is_fluid(Water)),
    ?assertNot(wg_blocks:is_lava(Water)),
    ?assertNot(wg_blocks:is_solid(Water)),
    ?assert(wg_blocks:is_replaceable(Water)),

    ?assert(wg_blocks:is_lava(Lava)),
    ?assert(wg_blocks:is_fluid(Lava)),
    ?assertNot(wg_blocks:is_water(Lava)),
    ?assertNot(wg_blocks:is_solid(Lava)),
    ?assert(wg_blocks:is_replaceable(Lava)),

    ?assert(wg_blocks:is_water(WaterloggedSlab)),
    ?assert(wg_blocks:is_fluid(WaterloggedSlab)),
    ?assert(wg_blocks:is_solid(WaterloggedSlab)),

    %% Transparency / opacity nuances
    ?assert(wg_blocks:is_solid(Glass)),
    ?assert(wg_blocks:is_transparent(Glass)),
    ?assertNot(wg_blocks:is_opaque(Glass)),

    ?assert(wg_blocks:is_solid(TintedGlass)),
    ?assert(wg_blocks:is_opaque(TintedGlass)),

    ?assert(wg_blocks:is_solid(OakLeaves)),
    ?assert(wg_blocks:is_transparent(OakLeaves)),
    ?assertNot(wg_blocks:is_opaque(OakLeaves)),

    ?assertNot(wg_blocks:is_solid(ShortGrass)),
    ?assert(wg_blocks:is_replaceable(ShortGrass)),

    ?assert(wg_blocks:is_solid(BottomSlab)),
    ?assert(wg_blocks:is_transparent(BottomSlab)),
    ?assert(wg_blocks:is_solid(DoubleSlab)),
    ?assert(wg_blocks:is_opaque(DoubleSlab)),

    ?assert(wg_blocks:is_solid(SnowLayer1)),
    ?assert(wg_blocks:is_transparent(SnowLayer1)),
    ?assert(wg_blocks:is_replaceable(SnowLayer1)),
    ?assert(wg_blocks:is_solid(SnowLayer8)),
    ?assert(wg_blocks:is_opaque(SnowLayer8)),

    %% Out of bounds safety
    ?assertEqual(0, wg_blocks:flags(-1)),
    ?assertEqual(0, wg_blocks:flags(999999)),
    ?assertNot(wg_blocks:is_air(-1)),
    ?assertNot(wg_blocks:is_solid(999999)),
    ?assertNot(wg_blocks:is_deepslate(-5)).

test_exhaustive_chunk_parity() ->
    ok = wg_blocks:init(),
    MaxId = wg_blocks:max_state_id(),
    Mismatches = lists:foldl(
        fun(Id, Acc) ->
            AirMatch = wg_blocks:is_air(Id) =:= chunk:is_air(Id),
            FluidMatch = wg_blocks:is_fluid(Id) =:= chunk:is_fluid(Id),
            case AirMatch andalso FluidMatch of
                true -> Acc;
                false -> [{Id, wg_blocks:block_name(Id), AirMatch, FluidMatch} | Acc]
            end
        end,
        [],
        lists:seq(0, MaxId)
    ),
    ?assertEqual([], Mismatches).
