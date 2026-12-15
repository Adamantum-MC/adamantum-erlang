-module(wg_blocks).
-moduledoc """
Fast `persistent_term`-backed block state IDs and O(1) predicates.

Wraps `block_type_registry` and `block_properties_registry` into a
compact byte-per-state bitmask table, contiguous ID-range index, and
pre-resolved common terrain block state IDs stored once in
`persistent_term`.
""".

%% Lifecycle
-export([
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    max_state_id/0
]).

%% Common terrain block state IDs
-export([
    air/0,
    cave_air/0,
    void_air/0,
    stone/0,
    deepslate/0,
    bedrock/0,
    water/0,
    lava/0,
    grass_block/0,
    dirt/0,
    coarse_dirt/0,
    podzol/0,
    mycelium/0,
    mud/0,
    clay/0,
    sand/0,
    red_sand/0,
    sandstone/0,
    red_sandstone/0,
    gravel/0,
    snow/0,
    snow_block/0,
    powder_snow/0,
    ice/0,
    packed_ice/0,
    blue_ice/0,
    granite/0,
    diorite/0,
    andesite/0,
    tuff/0,
    calcite/0,
    dripstone_block/0,
    terracotta/0,
    copper_ore/0,
    deepslate_copper_ore/0,
    raw_copper_block/0,
    iron_ore/0,
    deepslate_iron_ore/0,
    raw_iron_block/0,
    netherrack/0,
    end_stone/0,
    obsidian/0,
    basalt/0,
    blackstone/0,
    soul_sand/0,
    soul_soil/0
]).

%% General lookups
-export([
    default_state_id/1,
    resolve_state_id/2,
    state_id/2,
    block_name/1,
    properties/1
]).

%% O(1) predicates, tags & light properties
-export([
    flags/1,
    is_air/1,
    is_water/1,
    is_lava/1,
    is_fluid/1,
    is_stone/1,
    is_deepslate/1,
    is_leaves/1,
    is_bedrock/1,
    is_solid/1,
    is_opaque/1,
    is_transparent/1,
    is_replaceable/1,
    is_in_tag/2,
    tag_atoms/1,
    light_emission/1,
    light_opacity/1
]).

-define(PT_KEY, {wg_blocks, table}).
-define(DEFAULT_TAGS_DIR, "registry/tags/block").

%% 1-byte per-state bitmask flags
-define(FLAG_AIR,         16#01).
-define(FLAG_WATER,       16#02).
-define(FLAG_LAVA,        16#04).
-define(FLAG_FLUID,       16#08).
-define(FLAG_SOLID,       16#10).
-define(FLAG_OPAQUE,      16#20).
-define(FLAG_TRANSPARENT, 16#40).
-define(FLAG_REPLACEABLE, 16#80).

%%====================================================================
%% Lifecycle
%%====================================================================

-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    TagsDir = case maps:find(tags_dir, Opts) of
        {ok, D} when is_list(D); is_binary(D) -> D;
        _ -> ?DEFAULT_TAGS_DIR
    end,
    Table = build_table(TagsDir),
    case persistent_term:get(?PT_KEY, undefined) of
        Table ->
            ok;
        _ ->
            persistent_term:put(?PT_KEY, Table),
            ok
    end.

-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-spec max_state_id() -> non_neg_integer().
max_state_id() ->
    maps:get(max_id, get_table()).

%%====================================================================
%% Common Terrain Block State IDs
%%====================================================================

air() -> common_id('minecraft:air').
cave_air() -> common_id('minecraft:cave_air').
void_air() -> common_id('minecraft:void_air').
stone() -> common_id('minecraft:stone').
deepslate() -> common_id('minecraft:deepslate').
bedrock() -> common_id('minecraft:bedrock').
water() -> common_id('minecraft:water').
lava() -> common_id('minecraft:lava').
grass_block() -> common_id('minecraft:grass_block').
dirt() -> common_id('minecraft:dirt').
coarse_dirt() -> common_id('minecraft:coarse_dirt').
podzol() -> common_id('minecraft:podzol').
mycelium() -> common_id('minecraft:mycelium').
mud() -> common_id('minecraft:mud').
clay() -> common_id('minecraft:clay').
sand() -> common_id('minecraft:sand').
red_sand() -> common_id('minecraft:red_sand').
sandstone() -> common_id('minecraft:sandstone').
red_sandstone() -> common_id('minecraft:red_sandstone').
gravel() -> common_id('minecraft:gravel').
snow() -> common_id('minecraft:snow').
snow_block() -> common_id('minecraft:snow_block').
powder_snow() -> common_id('minecraft:powder_snow').
ice() -> common_id('minecraft:ice').
packed_ice() -> common_id('minecraft:packed_ice').
blue_ice() -> common_id('minecraft:blue_ice').
granite() -> common_id('minecraft:granite').
diorite() -> common_id('minecraft:diorite').
andesite() -> common_id('minecraft:andesite').
tuff() -> common_id('minecraft:tuff').
calcite() -> common_id('minecraft:calcite').
dripstone_block() -> common_id('minecraft:dripstone_block').
terracotta() -> common_id('minecraft:terracotta').
copper_ore() -> common_id('minecraft:copper_ore').
deepslate_copper_ore() -> common_id('minecraft:deepslate_copper_ore').
raw_copper_block() -> common_id('minecraft:raw_copper_block').
iron_ore() -> common_id('minecraft:iron_ore').
deepslate_iron_ore() -> common_id('minecraft:deepslate_iron_ore').
raw_iron_block() -> common_id('minecraft:raw_iron_block').
netherrack() -> common_id('minecraft:netherrack').
end_stone() -> common_id('minecraft:end_stone').
obsidian() -> common_id('minecraft:obsidian').
basalt() -> common_id('minecraft:basalt').
blackstone() -> common_id('minecraft:blackstone').
soul_sand() -> common_id('minecraft:soul_sand').
soul_soil() -> common_id('minecraft:soul_soil').

%%====================================================================
%% General Lookups
%%====================================================================

-spec default_state_id(binary() | atom()) -> non_neg_integer().
default_state_id(Name) when is_binary(Name) ->
    Atom = block_type_registry:name_to_atom(Name),
    block_type_registry:default_state_id(Atom);
default_state_id(Atom) when is_atom(Atom) ->
    block_type_registry:default_state_id(Atom).

-spec resolve_state_id(binary() | atom(), map()) ->
    {ok, non_neg_integer()} | {error, unknown_block | unknown_state}.
resolve_state_id(Name, Props) when is_map(Props) ->
    case to_block_atom(Name) of
        error ->
            {error, unknown_block};
        {ok, Atom} ->
            RangesMap = maps:get(ranges, get_table()),
            case maps:find(Atom, RangesMap) of
                error ->
                    {error, unknown_block};
                {ok, _Ranges} when map_size(Props) =:= 0 ->
                    {ok, block_type_registry:default_state_id(Atom)};
                {ok, Ranges} ->
                    DefaultId = block_type_registry:default_state_id(Atom),
                    find_matching_state(Ranges, Props, DefaultId)
            end
    end.

-spec state_id(binary() | atom(), map()) -> non_neg_integer().
state_id(Name, Props) ->
    case resolve_state_id(Name, Props) of
        {ok, Id} -> Id;
        {error, Reason} -> error({Reason, Name, Props})
    end.

-spec block_name(non_neg_integer()) -> atom().
block_name(StateId) ->
    block_type_registry:id_to_name(StateId).

-spec properties(non_neg_integer()) -> map().
properties(StateId) ->
    block_properties_registry:id_to_properties(StateId).

%%====================================================================
%% O(1) Predicates
%%====================================================================

-spec flags(integer()) -> byte().
flags(Id) when is_integer(Id), Id >= 0 ->
    #{max_id := MaxId, flags := FlagsBin} = get_table(),
    if
        Id =< MaxId -> binary:at(FlagsBin, Id);
        true -> 0
    end;
flags(_) ->
    0.

-spec is_air(integer()) -> boolean().
is_air(Id) ->
    (flags(Id) band ?FLAG_AIR) =/= 0.

-spec is_water(integer()) -> boolean().
is_water(Id) ->
    (flags(Id) band ?FLAG_WATER) =/= 0.

-spec is_lava(integer()) -> boolean().
is_lava(Id) ->
    (flags(Id) band ?FLAG_LAVA) =/= 0.

-spec is_fluid(integer()) -> boolean().
is_fluid(Id) ->
    (flags(Id) band ?FLAG_FLUID) =/= 0.

-spec is_stone(integer()) -> boolean().
is_stone(Id) ->
    Id =:= stone().

-spec is_deepslate(integer()) -> boolean().
is_deepslate(Id) when is_integer(Id) ->
    #{deepslate_ranges := Ranges} = get_table(),
    in_ranges(Id, Ranges);
is_deepslate(_) ->
    false.

-spec is_leaves(integer()) -> boolean().
is_leaves(Id) when is_integer(Id) ->
    #{leaves_ranges := Ranges} = get_table(),
    in_ranges(Id, Ranges);
is_leaves(_) ->
    false.

-spec is_bedrock(integer()) -> boolean().
is_bedrock(Id) ->
    Id =:= bedrock().

-spec is_solid(integer()) -> boolean().
is_solid(Id) ->
    (flags(Id) band ?FLAG_SOLID) =/= 0.

-spec is_opaque(integer()) -> boolean().
is_opaque(Id) ->
    (flags(Id) band ?FLAG_OPAQUE) =/= 0.

-spec is_transparent(integer()) -> boolean().
is_transparent(Id) ->
    (flags(Id) band ?FLAG_TRANSPARENT) =/= 0.

-spec is_replaceable(integer()) -> boolean().
is_replaceable(Id) ->
    (flags(Id) band ?FLAG_REPLACEABLE) =/= 0.

-doc "Return `true` when block state `Id` belongs to block tag `TagName` (`<<\"#minecraft:...\">>` or `<<\"minecraft:...\">>`).".
-spec is_in_tag(integer(), binary()) -> boolean().
is_in_tag(Id, TagName) when is_integer(Id), Id >= 0, is_binary(TagName) ->
    NormTag = normalize_tag_name(TagName),
    #{tag_sets := TagSets} = get_table(),
    case maps:find(NormTag, TagSets) of
        {ok, AtomSet} ->
            try block_type_registry:id_to_name(Id) of
                NameAtom -> maps:is_key(NameAtom, AtomSet)
            catch
                error:unknown_id -> false
            end;
        error ->
            false
    end;
is_in_tag(_, _) ->
    false.

-doc "Return the resolved `#{atom() => true}` block-name set for `TagName`.".
-spec tag_atoms(binary()) -> #{atom() => true}.
tag_atoms(TagName) when is_binary(TagName) ->
    NormTag = normalize_tag_name(TagName),
    #{tag_sets := TagSets} = get_table(),
    maps:get(NormTag, TagSets, #{}).

-doc "Return block light emission (`0..15`) for block state `Id` in O(1).".
-spec light_emission(integer()) -> 0..15.
light_emission(Id) when is_integer(Id), Id >= 0 ->
    #{max_id := MaxId, light_emission := Bin} = get_table(),
    if
        Id =< MaxId -> binary:at(Bin, Id);
        true -> 0
    end;
light_emission(_) ->
    0.

-doc "Return light attenuation opacity (`0..15`) for block state `Id` in O(1).".
-spec light_opacity(integer()) -> 0..15.
light_opacity(Id) when is_integer(Id), Id >= 0 ->
    #{max_id := MaxId, light_opacity := Bin} = get_table(),
    if
        Id =< MaxId -> binary:at(Bin, Id);
        true -> 0
    end;
light_opacity(_) ->
    0.

normalize_tag_name(<<"#", Rest/binary>>) ->
    Rest;
normalize_tag_name(TagName) ->
    TagName.

%%====================================================================
%% Internal Table Building
%%====================================================================

get_table() ->
    case persistent_term:get(?PT_KEY, undefined) of
        undefined -> error(wg_blocks_not_initialized);
        Table -> Table
    end.

common_id(Atom) ->
    #{common := Common} = get_table(),
    maps:get(Atom, Common).

to_block_atom(Name) when is_binary(Name) ->
    try
        {ok, block_type_registry:name_to_atom(Name)}
    catch
        error:unknown_name -> error
    end;
to_block_atom(Atom) when is_atom(Atom) ->
    try
        _ = block_type_registry:atom_to_name(Atom),
        {ok, Atom}
    catch
        error:unknown_atom -> error
    end;
to_block_atom(_) ->
    error.

find_matching_state(Ranges, TargetProps, DefaultId) ->
    Matches = collect_matching_states(Ranges, TargetProps, []),
    case Matches of
        [] ->
            {error, unknown_state};
        [Id] ->
            {ok, Id};
        _ ->
            TargetSize = map_size(TargetProps),
            ExactMatches = [
                Id || Id <- Matches,
                map_size(block_properties_registry:id_to_properties(Id)) =:= TargetSize
            ],
            case ExactMatches of
                [ExactId | _] ->
                    {ok, ExactId};
                [] ->
                    case lists:member(DefaultId, Matches) of
                        true -> {ok, DefaultId};
                        false -> {ok, hd(lists:reverse(Matches))}
                    end
            end
    end.

collect_matching_states([], _TargetProps, Acc) ->
    Acc;
collect_matching_states([{Min, Max} | Rest], TargetProps, Acc) ->
    Acc1 = collect_range_matches(Min, Max, TargetProps, Acc),
    collect_matching_states(Rest, TargetProps, Acc1).

collect_range_matches(Id, Max, _TargetProps, Acc) when Id > Max ->
    Acc;
collect_range_matches(Id, Max, TargetProps, Acc) ->
    Props = block_properties_registry:id_to_properties(Id),
    Acc1 = case props_match(TargetProps, Props) of
        true -> [Id | Acc];
        false -> Acc
    end,
    collect_range_matches(Id + 1, Max, TargetProps, Acc1).

props_match(TargetProps, StateProps) ->
    maps:fold(
        fun(_K, _V, false) ->
               false;
           (K, V, true) ->
               maps:find(K, StateProps) =:= {ok, V}
        end,
        true,
        TargetProps
    ).

in_ranges(_Id, []) ->
    false;
in_ranges(Id, [{Min, Max} | Rest]) ->
    case Id >= Min andalso Id =< Max of
        true -> true;
        false -> in_ranges(Id, Rest)
    end.

build_table(TagsDir) ->
    TagSets = load_tag_sets(TagsDir),
    Classifier = build_classifier(TagSets),
    {MaxId, FlagsBin, EmissionBin, OpacityBin, RangesMap} =
        scan_states(0, Classifier, [], [], [], undefined, #{}),
    Common = build_common_map(),
    DeepslateRanges = maps:get('minecraft:deepslate', RangesMap, []),
    LeavesSet = maps:get(leaves, Classifier, #{}),
    LeavesRanges = lists:sort(lists:flatmap(
        fun(Atom) -> maps:get(Atom, RangesMap, []) end,
        maps:keys(LeavesSet)
    )),
    #{
        max_id => MaxId,
        flags => FlagsBin,
        light_emission => EmissionBin,
        light_opacity => OpacityBin,
        tag_sets => TagSets,
        common => Common,
        ranges => RangesMap,
        deepslate_ranges => DeepslateRanges,
        leaves_ranges => LeavesRanges
    }.

build_common_map() ->
    CommonAtoms = [
        'minecraft:air',
        'minecraft:cave_air',
        'minecraft:void_air',
        'minecraft:stone',
        'minecraft:deepslate',
        'minecraft:bedrock',
        'minecraft:water',
        'minecraft:lava',
        'minecraft:grass_block',
        'minecraft:dirt',
        'minecraft:coarse_dirt',
        'minecraft:podzol',
        'minecraft:mycelium',
        'minecraft:mud',
        'minecraft:clay',
        'minecraft:sand',
        'minecraft:red_sand',
        'minecraft:sandstone',
        'minecraft:red_sandstone',
        'minecraft:gravel',
        'minecraft:snow',
        'minecraft:snow_block',
        'minecraft:powder_snow',
        'minecraft:ice',
        'minecraft:packed_ice',
        'minecraft:blue_ice',
        'minecraft:granite',
        'minecraft:diorite',
        'minecraft:andesite',
        'minecraft:tuff',
        'minecraft:calcite',
        'minecraft:dripstone_block',
        'minecraft:terracotta',
        'minecraft:copper_ore',
        'minecraft:deepslate_copper_ore',
        'minecraft:raw_copper_block',
        'minecraft:iron_ore',
        'minecraft:deepslate_iron_ore',
        'minecraft:raw_iron_block',
        'minecraft:netherrack',
        'minecraft:end_stone',
        'minecraft:obsidian',
        'minecraft:basalt',
        'minecraft:blackstone',
        'minecraft:soul_sand',
        'minecraft:soul_soil'
    ],
    maps:from_list([
        {Atom, block_type_registry:default_state_id(Atom)}
        || Atom <- CommonAtoms
    ]).

scan_states(Id, Classifier, FlagsAcc, EmisAcc, OpacAcc, CurRun, RangesAcc) ->
    try block_type_registry:id_to_name(Id) of
        NameAtom ->
            Props = block_properties_registry:id_to_properties(Id),
            FlagByte = compute_flags(NameAtom, Props, Classifier),
            EmissionByte = compute_light_emission(NameAtom, Props),
            OpacityByte = compute_light_opacity(NameAtom, FlagByte, Classifier),
            NewFlagsAcc = [FlagByte | FlagsAcc],
            NewEmisAcc = [EmissionByte | EmisAcc],
            NewOpacAcc = [OpacityByte | OpacAcc],
            {NewRun, NewRanges} = extend_run(Id, NameAtom, CurRun, RangesAcc),
            scan_states(Id + 1, Classifier, NewFlagsAcc, NewEmisAcc, NewOpacAcc, NewRun, NewRanges)
    catch
        error:unknown_id ->
            FinalRanges = finish_run(CurRun, RangesAcc),
            ReversedRanges = maps:map(fun(_K, V) -> lists:reverse(V) end, FinalRanges),
            FlagsBin = list_to_binary(lists:reverse(FlagsAcc)),
            EmissionBin = list_to_binary(lists:reverse(EmisAcc)),
            OpacityBin = list_to_binary(lists:reverse(OpacAcc)),
            {Id - 1, FlagsBin, EmissionBin, OpacityBin, ReversedRanges}
    end.

compute_light_emission('minecraft:light', Props) ->
    case maps:get(<<"level">>, Props, <<"15">>) of
        Bin when is_binary(Bin) ->
            try min(15, max(0, binary_to_integer(Bin))) catch _:_ -> 15 end;
        _ -> 15
    end;
compute_light_emission('minecraft:lava', _Props) -> 15;
compute_light_emission('minecraft:glowstone', _Props) -> 15;
compute_light_emission('minecraft:sea_lantern', _Props) -> 15;
compute_light_emission('minecraft:shroomlight', _Props) -> 15;
compute_light_emission('minecraft:ochre_froglight', _Props) -> 15;
compute_light_emission('minecraft:verdant_froglight', _Props) -> 15;
compute_light_emission('minecraft:pearlescent_froglight', _Props) -> 15;
compute_light_emission('minecraft:beacon', _Props) -> 15;
compute_light_emission('minecraft:jack_o_lantern', _Props) -> 15;
compute_light_emission('minecraft:lantern', _Props) -> 15;
compute_light_emission('minecraft:fire', _Props) -> 15;
compute_light_emission('minecraft:conduit', _Props) -> 15;
compute_light_emission('minecraft:end_gateway', _Props) -> 15;
compute_light_emission('minecraft:campfire', Props) ->
    case maps:get(<<"lit">>, Props, <<"true">>) of <<"true">> -> 15; _ -> 0 end;
compute_light_emission('minecraft:redstone_lamp', Props) ->
    case maps:get(<<"lit">>, Props, <<"false">>) of <<"true">> -> 15; _ -> 0 end;
compute_light_emission('minecraft:torch', _Props) -> 14;
compute_light_emission('minecraft:wall_torch', _Props) -> 14;
compute_light_emission('minecraft:copper_torch', _Props) -> 14;
compute_light_emission('minecraft:end_rod', _Props) -> 14;
compute_light_emission('minecraft:cave_vines', Props) ->
    case maps:get(<<"berries">>, Props, <<"false">>) of <<"true">> -> 14; _ -> 0 end;
compute_light_emission('minecraft:cave_vines_plant', Props) ->
    case maps:get(<<"berries">>, Props, <<"false">>) of <<"true">> -> 14; _ -> 0 end;
compute_light_emission('minecraft:furnace', Props) ->
    case maps:get(<<"lit">>, Props, <<"false">>) of <<"true">> -> 13; _ -> 0 end;
compute_light_emission('minecraft:blast_furnace', Props) ->
    case maps:get(<<"lit">>, Props, <<"false">>) of <<"true">> -> 13; _ -> 0 end;
compute_light_emission('minecraft:smoker', Props) ->
    case maps:get(<<"lit">>, Props, <<"false">>) of <<"true">> -> 13; _ -> 0 end;
compute_light_emission('minecraft:nether_portal', _Props) -> 11;
compute_light_emission('minecraft:soul_lantern', _Props) -> 10;
compute_light_emission('minecraft:soul_torch', _Props) -> 10;
compute_light_emission('minecraft:soul_wall_torch', _Props) -> 10;
compute_light_emission('minecraft:soul_fire', _Props) -> 10;
compute_light_emission('minecraft:crying_obsidian', _Props) -> 10;
compute_light_emission('minecraft:soul_campfire', Props) ->
    case maps:get(<<"lit">>, Props, <<"true">>) of <<"true">> -> 10; _ -> 0 end;
compute_light_emission('minecraft:enchanting_table', _Props) -> 7;
compute_light_emission('minecraft:ender_chest', _Props) -> 7;
compute_light_emission('minecraft:glow_lichen', _Props) -> 7;
compute_light_emission('minecraft:redstone_torch', Props) ->
    case maps:get(<<"lit">>, Props, <<"true">>) of <<"true">> -> 7; _ -> 0 end;
compute_light_emission('minecraft:redstone_wall_torch', Props) ->
    case maps:get(<<"lit">>, Props, <<"true">>) of <<"true">> -> 7; _ -> 0 end;
compute_light_emission('minecraft:sculk_catalyst', _Props) -> 6;
compute_light_emission('minecraft:sea_pickle', Props) ->
    case maps:get(<<"waterlogged">>, Props, <<"true">>) of
        <<"true">> ->
            Pickles = try binary_to_integer(maps:get(<<"pickles">>, Props, <<"1">>)) catch _:_ -> 1 end,
            min(15, 3 + 3 * Pickles);
        _ -> 0
    end;
compute_light_emission('minecraft:amethyst_cluster', _Props) -> 5;
compute_light_emission('minecraft:large_amethyst_bud', _Props) -> 4;
compute_light_emission('minecraft:magma_block', _Props) -> 3;
compute_light_emission('minecraft:medium_amethyst_bud', _Props) -> 2;
compute_light_emission('minecraft:small_amethyst_bud', _Props) -> 1;
compute_light_emission('minecraft:brown_mushroom', _Props) -> 1;
compute_light_emission('minecraft:brewing_stand', _Props) -> 1;
compute_light_emission(_, _) -> 0.

compute_light_opacity(Name, FlagByte, #{leaves := LeavesSet}) ->
    IsAir = (FlagByte band ?FLAG_AIR) =/= 0,
    IsOpaque = (FlagByte band ?FLAG_OPAQUE) =/= 0,
    IsWater = (FlagByte band ?FLAG_WATER) =/= 0,
    IsLava = (FlagByte band ?FLAG_LAVA) =/= 0,
    if
        IsAir -> 0;
        IsOpaque -> 15;
        IsLava -> 15;
        Name =:= 'minecraft:tinted_glass' -> 15;
        IsWater -> 1;
        Name =:= 'minecraft:ice' -> 1;
        Name =:= 'minecraft:frosted_ice' -> 1;
        Name =:= 'minecraft:cobweb' -> 1;
        true ->
            case maps:is_key(Name, LeavesSet) of
                true -> 1;
                false -> 0
            end
    end.

extend_run(Id, NameAtom, undefined, RangesAcc) ->
    {{NameAtom, Id, Id}, RangesAcc};
extend_run(Id, NameAtom, {NameAtom, Min, _Max}, RangesAcc) ->
    {{NameAtom, Min, Id}, RangesAcc};
extend_run(Id, NameAtom, {PrevAtom, Min, Max}, RangesAcc) ->
    RangesAcc1 = prepend_range(PrevAtom, {Min, Max}, RangesAcc),
    {{NameAtom, Id, Id}, RangesAcc1}.

finish_run(undefined, RangesAcc) ->
    RangesAcc;
finish_run({PrevAtom, Min, Max}, RangesAcc) ->
    prepend_range(PrevAtom, {Min, Max}, RangesAcc).

prepend_range(Atom, Range, RangesAcc) ->
    Existing = maps:get(Atom, RangesAcc, []),
    RangesAcc#{Atom => [Range | Existing]}.

%%====================================================================
%% Block Classification & Tag Loading
%%====================================================================

compute_flags(Name, Props, #{
    air := AirSet,
    replaceable := ReplaceableSet,
    non_solid := NonSolidSet,
    non_opaque := NonOpaqueSet,
    slabs := SlabSet,
    leaves := LeavesSet,
    opaque_override := OpaqueOverrideSet
}) ->
    IsAir = maps:is_key(Name, AirSet),
    IsWaterBlock =
        Name =:= 'minecraft:water' orelse
        Name =:= 'minecraft:bubble_column' orelse
        Name =:= 'minecraft:kelp' orelse
        Name =:= 'minecraft:kelp_plant' orelse
        Name =:= 'minecraft:seagrass' orelse
        Name =:= 'minecraft:tall_seagrass',
    IsWaterlogged = maps:get(<<"waterlogged">>, Props, undefined) =:= <<"true">>,
    IsWater = IsWaterBlock orelse IsWaterlogged,
    IsLava = Name =:= 'minecraft:lava',
    IsFluid = IsWater orelse IsLava,
    IsReplaceable = maps:is_key(Name, ReplaceableSet),

    IsNonSolid =
        IsAir orelse
        IsLava orelse
        IsWaterBlock orelse
        (IsReplaceable andalso Name =/= 'minecraft:snow') orelse
        maps:is_key(Name, NonSolidSet) orelse
        is_non_solid_name(Name),
    IsSolid = not IsNonSolid,

    IsOpaque =
        IsSolid andalso
        (maps:is_key(Name, OpaqueOverrideSet) orelse
            not (
                maps:is_key(Name, NonOpaqueSet) orelse
                maps:is_key(Name, LeavesSet) orelse
                (maps:is_key(Name, SlabSet) andalso
                    maps:get(<<"type">>, Props, undefined) =/= <<"double">>) orelse
                (Name =:= 'minecraft:snow' andalso
                    maps:get(<<"layers">>, Props, <<"1">>) =/= <<"8">>) orelse
                is_non_opaque_name(Name)
            )),
    IsTransparent = not IsOpaque,

    bit_if(IsAir, ?FLAG_AIR)
        bor bit_if(IsWater, ?FLAG_WATER)
        bor bit_if(IsLava, ?FLAG_LAVA)
        bor bit_if(IsFluid, ?FLAG_FLUID)
        bor bit_if(IsSolid, ?FLAG_SOLID)
        bor bit_if(IsOpaque, ?FLAG_OPAQUE)
        bor bit_if(IsTransparent, ?FLAG_TRANSPARENT)
        bor bit_if(IsReplaceable, ?FLAG_REPLACEABLE).

bit_if(true, Flag) -> Flag;
bit_if(false, _Flag) -> 0.

is_non_solid_name(Name) ->
    Bin = atom_to_binary(Name, utf8),
    has_suffix(Bin, <<"_torch">>) orelse
    has_suffix(Bin, <<"_wall_torch">>) orelse
    has_suffix(Bin, <<"_amethyst_bud">>) orelse
    has_suffix(Bin, <<"_carpet">>) orelse
    has_suffix(Bin, <<"_stem">>) orelse
    has_suffix(Bin, <<"_vines">>) orelse
    has_suffix(Bin, <<"_vines_plant">>) orelse
    has_suffix(Bin, <<"_bush">>).

is_non_opaque_name(Name) ->
    Bin = atom_to_binary(Name, utf8),
    has_suffix(Bin, <<"_glass_pane">>) orelse
    has_suffix(Bin, <<"_head">>) orelse
    has_suffix(Bin, <<"_wall_head">>) orelse
    has_suffix(Bin, <<"_skull">>) orelse
    has_suffix(Bin, <<"_wall_skull">>) orelse
    has_suffix(Bin, <<"_shelf">>) orelse
    has_suffix(Bin, <<"_copper_grate">>).

has_suffix(Bin, Suffix) ->
    SuffixLen = byte_size(Suffix),
    BinLen = byte_size(Bin),
    BinLen >= SuffixLen andalso
        binary:part(Bin, BinLen - SuffixLen, SuffixLen) =:= Suffix.

build_classifier(TagSets) ->
    AirSet = union_tag_or_default(<<"minecraft:air">>, [
        'minecraft:air', 'minecraft:cave_air', 'minecraft:void_air'
    ], TagSets),

    ReplaceableFallback = [
        'minecraft:air', 'minecraft:cave_air', 'minecraft:void_air',
        'minecraft:water', 'minecraft:lava', 'minecraft:bubble_column',
        'minecraft:short_grass', 'minecraft:tall_grass', 'minecraft:fern',
        'minecraft:large_fern', 'minecraft:dead_bush', 'minecraft:bush',
        'minecraft:short_dry_grass', 'minecraft:tall_dry_grass',
        'minecraft:seagrass', 'minecraft:tall_seagrass',
        'minecraft:fire', 'minecraft:soul_fire', 'minecraft:snow',
        'minecraft:vine', 'minecraft:glow_lichen', 'minecraft:resin_clump',
        'minecraft:light', 'minecraft:structure_void',
        'minecraft:warped_roots', 'minecraft:nether_sprouts',
        'minecraft:crimson_roots', 'minecraft:leaf_litter',
        'minecraft:hanging_roots'
    ],
    ReplaceableSet = union_tag_or_default(<<"minecraft:replaceable">>, ReplaceableFallback, TagSets),

    NonSolidTagNames = [
        <<"minecraft:flowers">>,
        <<"minecraft:saplings">>,
        <<"minecraft:banners">>,
        <<"minecraft:buttons">>,
        <<"minecraft:rails">>,
        <<"minecraft:all_signs">>,
        <<"minecraft:all_hanging_signs">>,
        <<"minecraft:wool_carpets">>,
        <<"minecraft:pressure_plates">>,
        <<"minecraft:corals">>,
        <<"minecraft:wall_corals">>,
        <<"minecraft:candles">>,
        <<"minecraft:crops">>,
        <<"minecraft:fire">>,
        <<"minecraft:portals">>
    ],
    ExplicitNonSolid = [
        'minecraft:torch', 'minecraft:wall_torch',
        'minecraft:soul_torch', 'minecraft:soul_wall_torch',
        'minecraft:redstone_torch', 'minecraft:redstone_wall_torch',
        'minecraft:copper_torch', 'minecraft:copper_wall_torch',
        'minecraft:vine', 'minecraft:powder_snow', 'minecraft:cobweb',
        'minecraft:moss_carpet', 'minecraft:pale_moss_carpet',
        'minecraft:lily_pad', 'minecraft:sugar_cane', 'minecraft:bamboo_sapling',
        'minecraft:redstone_wire', 'minecraft:lever',
        'minecraft:tripwire', 'minecraft:tripwire_hook',
        'minecraft:repeater', 'minecraft:comparator',
        'minecraft:ladder', 'minecraft:scaffolding',
        'minecraft:end_rod', 'minecraft:lightning_rod',
        'minecraft:lantern', 'minecraft:soul_lantern',
        'minecraft:iron_chain',
        'minecraft:hanging_roots', 'minecraft:spore_blossom',
        'minecraft:pointed_dripstone', 'minecraft:amethyst_cluster',
        'minecraft:brown_mushroom', 'minecraft:red_mushroom',
        'minecraft:crimson_fungus', 'minecraft:warped_fungus',
        'minecraft:crimson_roots', 'minecraft:warped_roots', 'minecraft:nether_sprouts',
        'minecraft:flower_pot', 'minecraft:frogspawn',
        'minecraft:pink_petals', 'minecraft:wildflowers', 'minecraft:leaf_litter',
        'minecraft:sweet_berry_bush', 'minecraft:sea_pickle',
        'minecraft:structure_void', 'minecraft:light',
        'minecraft:big_dripleaf', 'minecraft:big_dripleaf_stem', 'minecraft:small_dripleaf',
        'minecraft:glow_lichen', 'minecraft:sculk_vein', 'minecraft:resin_clump',
        'minecraft:nether_wart', 'minecraft:cocoa', 'minecraft:dead_bush',
        'minecraft:fern', 'minecraft:large_fern',
        'minecraft:short_grass', 'minecraft:tall_grass',
        'minecraft:azalea', 'minecraft:flowering_azalea',
        'minecraft:conduit', 'minecraft:heavy_core',
        'minecraft:turtle_egg', 'minecraft:sniffer_egg',
        'minecraft:decorated_pot', 'minecraft:dried_ghast'
    ],
    NonSolidSet = merge_tags_and_atoms(NonSolidTagNames, ExplicitNonSolid, TagSets),

    NonOpaqueTagNames = [
        <<"minecraft:stairs">>,
        <<"minecraft:fences">>,
        <<"minecraft:fence_gates">>,
        <<"minecraft:walls">>,
        <<"minecraft:doors">>,
        <<"minecraft:trapdoors">>,
        <<"minecraft:beds">>,
        <<"minecraft:bars">>,
        <<"minecraft:impermeable">>,
        <<"minecraft:shulker_boxes">>,
        <<"minecraft:anvil">>,
        <<"minecraft:cauldrons">>,
        <<"minecraft:campfires">>,
        <<"minecraft:candle_cakes">>
    ],
    ExplicitNonOpaque = [
        'minecraft:glass_pane',
        'minecraft:ice',
        'minecraft:frosted_ice',
        'minecraft:barrier',
        'minecraft:spawner',
        'minecraft:trial_spawner',
        'minecraft:vault',
        'minecraft:slime_block',
        'minecraft:honey_block',
        'minecraft:beacon',
        'minecraft:chest',
        'minecraft:trapped_chest',
        'minecraft:ender_chest',
        'minecraft:hopper',
        'minecraft:enchanting_table',
        'minecraft:lectern',
        'minecraft:grindstone',
        'minecraft:stonecutter',
        'minecraft:composter',
        'minecraft:cake',
        'minecraft:cactus',
        'minecraft:farmland',
        'minecraft:dirt_path',
        'minecraft:bamboo',
        'minecraft:chorus_plant',
        'minecraft:chorus_flower',
        'minecraft:dragon_egg',
        'minecraft:mangrove_roots',
        'minecraft:piston_head',
        'minecraft:moving_piston',
        'minecraft:bell',
        'minecraft:brewing_stand',
        'minecraft:daylight_detector',
        'minecraft:sculk_sensor',
        'minecraft:calibrated_sculk_sensor',
        'minecraft:sculk_shrieker',
        'minecraft:muddy_mangrove_roots'
    ],
    NonOpaqueSet = merge_tags_and_atoms(NonOpaqueTagNames, ExplicitNonOpaque, TagSets),

    SlabSet = union_tag_or_default(<<"minecraft:slabs">>, [], TagSets),
    LeavesSet = union_tag_or_default(<<"minecraft:leaves">>, [], TagSets),
    OpaqueOverrideSet = atoms_to_set([
        'minecraft:tinted_glass',
        'minecraft:packed_ice',
        'minecraft:blue_ice',
        'minecraft:snow_block'
    ]),
    #{
        air => AirSet,
        replaceable => ReplaceableSet,
        non_solid => NonSolidSet,
        non_opaque => NonOpaqueSet,
        slabs => SlabSet,
        leaves => LeavesSet,
        opaque_override => OpaqueOverrideSet
    }.

merge_tags_and_atoms(TagNames, ExplicitAtoms, TagSets) ->
    Base = atoms_to_set(ExplicitAtoms),
    lists:foldl(
        fun(TagName, Acc) ->
            maps:merge(Acc, maps:get(TagName, TagSets, #{}))
        end,
        Base,
        TagNames
    ).

union_tag_or_default(TagName, FallbackAtoms, TagSets) ->
    case maps:find(TagName, TagSets) of
        {ok, Set} when map_size(Set) > 0 -> Set;
        _ -> atoms_to_set(FallbackAtoms)
    end.

atoms_to_set(Atoms) ->
    lists:foldl(fun(A, Acc) -> Acc#{A => true} end, #{}, Atoms).

load_tag_sets(TagsDir) ->
    case filelib:is_dir(TagsDir) of
        false ->
            #{};
        true ->
            Files = find_json_files(TagsDir),
            RawMap = lists:foldl(
                fun(FilePath, Acc) ->
                    case parse_tag_file(FilePath, TagsDir) of
                        {ok, TagName, Values} -> Acc#{TagName => Values};
                        error -> Acc
                    end
                end,
                #{},
                Files
            ),
            maps:fold(
                fun(TagName, _Values, Acc) ->
                    Resolved = resolve_tag(TagName, RawMap, #{}),
                    Acc#{TagName => Resolved}
                end,
                #{},
                RawMap
            )
    end.

find_json_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:flatmap(
                fun(Entry) ->
                    Path = filename:join(Dir, Entry),
                    case filelib:is_dir(Path) of
                        true -> find_json_files(Path);
                        false ->
                            case filename:extension(Entry) of
                                ".json" -> [Path];
                                _ -> []
                            end
                    end
                end,
                Entries
            );
        {error, _} ->
            []
    end.

parse_tag_file(FilePath, BaseDir) ->
    Rel = relative_path(FilePath, BaseDir),
    Root = filename:rootname(Rel),
    case unicode:characters_to_binary("minecraft:" ++ normalize_slashes(Root)) of
        TagName when is_binary(TagName) ->
            case file:read_file(FilePath) of
                {ok, Bin} ->
                    try json:decode(Bin) of
                        #{<<"values">> := Values} when is_list(Values) ->
                            Parsed = lists:filtermap(fun extract_tag_value/1, Values),
                            {ok, TagName, Parsed};
                        _ ->
                            error
                    catch
                        _:_ -> error
                    end;
                {error, _} ->
                    error
            end;
        _ ->
            error
    end.

extract_tag_value(V) when is_binary(V) ->
    {true, binary:copy(V)};
extract_tag_value(#{<<"id">> := V}) when is_binary(V) ->
    {true, binary:copy(V)};
extract_tag_value(_) ->
    false.

resolve_tag(TagName, RawMap, Visited) ->
    case maps:is_key(TagName, Visited) of
        true ->
            #{};
        false ->
            Visited1 = Visited#{TagName => true},
            Values = maps:get(TagName, RawMap, []),
            lists:foldl(
                fun(<<"#", RefTag/binary>>, Acc) ->
                       SubSet = resolve_tag(RefTag, RawMap, Visited1),
                       maps:merge(Acc, SubSet);
                   (BlockBin, Acc) ->
                       try block_type_registry:name_to_atom(BlockBin) of
                           Atom -> Acc#{Atom => true}
                       catch
                           error:unknown_name -> Acc
                       end
                end,
                #{},
                Values
            )
    end.

relative_path(Path, BaseDir) ->
    BaseParts = filename:split(BaseDir),
    PathParts = filename:split(Path),
    strip_prefix(BaseParts, PathParts).

strip_prefix([H | T1], [H | T2]) ->
    strip_prefix(T1, T2);
strip_prefix(_, Rest) ->
    filename:join(Rest).

normalize_slashes(Str) when is_list(Str) ->
    [case C of $\\ -> $/; _ -> C end || C <- Str];
normalize_slashes(Bin) when is_binary(Bin) ->
    normalize_slashes(binary_to_list(Bin)).
