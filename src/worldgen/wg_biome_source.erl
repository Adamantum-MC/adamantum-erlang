-module(wg_biome_source).
-moduledoc """
Minecraft 26.2 multi-noise biome registry, 7D quantized R-tree climate sampler,
and `biomes` stage chunk populator.

Loads all biome definitions from `registry/worldgen/biome/*.json` in sorted
filename order so 0-based biome IDs match `registry_loader` packet IDs sent
during login, builds the vanilla `OverworldBiomeBuilder` climate hypercubes,
and indexes them in a 7D quantized integer R-tree with warm-start caching.
""".

-export_type([
    rtree_leaf/0,
    rtree_node/0
]).

-export([
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    biome_id/1,
    biome_name/1,
    biome_count/0,
    biome_temperature/1,
    biome_carvers/1,
    biome_features/1,
    biome_features/2,
    biome_has_precipitation/1,
    biome_creature_spawners/1,
    biome_in_tag/2,
    biomes_in_tag/1,
    cold_enough_to_snow/4,
    quantize/1,
    sample_biome_id/2,
    sample_biome_id/7,
    sample_biome_id_cached/8,
    sample_biome_at/4,
    populate_chunk_biomes/2,
    build_section_biome_lookup/1,
    get_biome_at_block/4,
    overworld_leaves/0,
    bruteforce_biome_id/7,
    min_distance_sq_for_biome/7
]).

-define(PT_KEY, {wg_biome_source, table}).
-define(DEFAULT_BIOME_DIR, "registry/worldgen/biome").
-define(DEFAULT_BIOME_PARAMS_PATH, "registry/worldgen/multi_noise_biome_source_parameter_list/overworld.json").
-define(DEFAULT_BIOME_TAGS_DIR, "registry/tags/worldgen/biome").
-define(MAX_CHILDREN, 6).

-type rtree_leaf() :: {
    leaf,
    integer(), integer(),
    integer(), integer(),
    integer(), integer(),
    integer(), integer(),
    integer(), integer(),
    integer(), integer(),
    non_neg_integer(),
    non_neg_integer()
}.

-type rtree_node() ::
    rtree_leaf()
    | {
        branch,
        integer(), integer(),
        integer(), integer(),
        integer(), integer(),
        integer(), integer(),
        integer(), integer(),
        integer(), integer(),
        non_neg_integer(), non_neg_integer(),
        tuple()
    }.

-type biome_meta() :: {float(), none | frozen, float()}.

%%====================================================================
%% Lifecycle & Registry Lookups
%%====================================================================

-doc "Initialize biome registry and Overworld climate R-tree using default paths.".
-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-doc """
Initialize biome registry and Overworld climate R-tree with optional overrides:
`#{biome_dir => Dir, biome_params_path => Path}`.
""".
-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    BiomeDir = resolve_dir(biome_dir, ?DEFAULT_BIOME_DIR, Opts),
    ParamsPath = resolve_dir(biome_params_path, ?DEFAULT_BIOME_PARAMS_PATH, Opts),
    BiomeTagsDir = resolve_dir(biome_tags_dir, ?DEFAULT_BIOME_TAGS_DIR, Opts),
    case persistent_term:get(?PT_KEY, undefined) of
        #{biome_dir := BiomeDir, params_path := ParamsPath, biome_tags_dir := BiomeTagsDir} ->
            ok;
        _ ->
            try
                ok = validate_biome_params(ParamsPath),
                {NameToId, IdToName, BiomeTemps, BiomeCarvers, BiomeFeatures, BiomePrecip, BiomeSpawners} =
                    load_biomes(BiomeDir),
                BiomeTags = load_biome_tags(BiomeTagsDir, NameToId),
                Leaves = build_overworld_leaves(NameToId),
                Tree = build_rtree(Leaves),
                Table = #{
                    biome_dir => BiomeDir,
                    params_path => ParamsPath,
                    biome_tags_dir => BiomeTagsDir,
                    name_to_id => NameToId,
                    id_to_name => IdToName,
                    biome_temps => BiomeTemps,
                    biome_carvers => BiomeCarvers,
                    biome_features => BiomeFeatures,
                    biome_precip => BiomePrecip,
                    biome_spawners => BiomeSpawners,
                    biome_tags => BiomeTags,
                    overworld_tree => Tree,
                    overworld_leaves => Leaves
                },
                persistent_term:put(?PT_KEY, Table),
                ok
            catch
                throw:{invalid_biome_config, Reason} ->
                    {error, Reason}
            end
    end.

-doc "Check whether `wg_biome_source` has been initialized.".
-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-doc "Ensure `wg_biome_source` is initialized, initializing with defaults if needed.".
-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-doc "Resolve a biome identifier binary (e.g. `<<\"minecraft:plains\">>`) or atom to its 0-based registry ID.".
-spec biome_id(binary() | atom()) -> non_neg_integer().
biome_id(Name) when is_atom(Name) ->
    biome_id(atom_to_binary(Name, utf8));
biome_id(Name) when is_binary(Name) ->
    #{name_to_id := Map} = get_table(),
    case maps:find(Name, Map) of
        {ok, Id} -> Id;
        error -> error({unknown_biome, Name})
    end.

-doc "Return the biome identifier binary for a 0-based biome registry ID.".
-spec biome_name(non_neg_integer()) -> binary().
biome_name(Id) when is_integer(Id), Id >= 0 ->
    #{id_to_name := IdToName} = get_table(),
    if
        Id < tuple_size(IdToName) -> element(Id + 1, IdToName);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return total number of registered biomes.".
-spec biome_count() -> non_neg_integer().
biome_count() ->
    #{id_to_name := IdToName} = get_table(),
    tuple_size(IdToName).

-doc "Return `{BaseTemperature, TempModifier, Downfall}` for a biome ID.".
-spec biome_temperature(non_neg_integer()) -> biome_meta().
biome_temperature(Id) when is_integer(Id), Id >= 0 ->
    #{biome_temps := Temps} = get_table(),
    if
        Id < tuple_size(Temps) -> element(Id + 1, Temps);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return configured carver identifier binaries for `BiomeId`.".
-spec biome_carvers(non_neg_integer()) -> [binary()].
biome_carvers(Id) when is_integer(Id), Id >= 0 ->
    #{biome_carvers := Carvers} = get_table(),
    if
        Id < tuple_size(Carvers) -> element(Id + 1, Carvers);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return the 11-step tuple of placed feature lists for `BiomeId`.".
-spec biome_features(non_neg_integer()) -> tuple().
biome_features(Id) when is_integer(Id), Id >= 0 ->
    #{biome_features := Features} = get_table(),
    if
        Id < tuple_size(Features) -> element(Id + 1, Features);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return the placed feature list for `BiomeId` at decoration `Step` (`0..10`).".
-spec biome_features(non_neg_integer(), 0..10) -> [binary()].
biome_features(Id, Step) when is_integer(Id), Id >= 0, is_integer(Step), Step >= 0, Step =< 10 ->
    element(Step + 1, biome_features(Id)).

-doc "Return `true` when `BiomeId` has precipitation enabled.".
-spec biome_has_precipitation(non_neg_integer()) -> boolean().
biome_has_precipitation(Id) when is_integer(Id), Id >= 0 ->
    #{biome_precip := Precip} = get_table(),
    if
        Id < tuple_size(Precip) -> element(Id + 1, Precip);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return creature spawner entries for `BiomeId`.".
-spec biome_creature_spawners(non_neg_integer()) -> [map()].
biome_creature_spawners(Id) when is_integer(Id), Id >= 0 ->
    #{biome_spawners := Spawners} = get_table(),
    if
        Id < tuple_size(Spawners) -> element(Id + 1, Spawners);
        true -> error({unknown_biome_id, Id})
    end.

-doc "Return `true` if `BiomeId` matches biome tag or biome name `TagOrName`.".
-spec biome_in_tag(non_neg_integer(), binary() | [binary()]) -> boolean().
biome_in_tag(BiomeId, List) when is_list(List) ->
    lists:any(fun(Item) -> biome_in_tag(BiomeId, Item) end, List);
biome_in_tag(BiomeId, <<"#", TagName/binary>>) ->
    #{biome_tags := Tags} = get_table(),
    case maps:find(TagName, Tags) of
        {ok, Set} -> maps:is_key(BiomeId, Set);
        error -> false
    end;
biome_in_tag(BiomeId, NameBin) when is_binary(NameBin) ->
    #{name_to_id := NameToId, biome_tags := Tags} = get_table(),
    case maps:find(NameBin, NameToId) of
        {ok, TargetId} ->
            BiomeId =:= TargetId;
        error ->
            case maps:find(NameBin, Tags) of
                {ok, Set} -> maps:is_key(BiomeId, Set);
                error -> false
            end
    end.

-doc "Return the `#{BiomeId => true}` set for biome tag `TagName`.".
-spec biomes_in_tag(binary()) -> #{non_neg_integer() => true}.
biomes_in_tag(<<"#", TagName/binary>>) ->
    biomes_in_tag(TagName);
biomes_in_tag(TagName) when is_binary(TagName) ->
    #{biome_tags := Tags} = get_table(),
    maps:get(TagName, Tags, #{}).

-doc "Return `true` when the biome temperature at `{WorldX, WorldY, WorldZ}` is cold enough to snow (`< 0.15`).".
-spec cold_enough_to_snow(non_neg_integer(), integer(), integer(), integer()) -> boolean().
cold_enough_to_snow(BiomeId, _WorldX, WorldY, _WorldZ) ->
    {BaseTemp, _Mod, _Downfall} = biome_temperature(BiomeId),
    AdjTemp = if
        WorldY > 80 -> BaseTemp - float(WorldY - 80) * 0.00125;
        true -> BaseTemp
    end,
    AdjTemp < 0.15.

-doc "Quantize a floating-point climate value to integer units (`trunc(F * 10000.0)`).".
-spec quantize(number()) -> integer().
quantize(F) when is_number(F) ->
    trunc(float(F) * 10000.0).

%%====================================================================
%% 7D R-Tree Climate Sampling
%%====================================================================

-doc "Sample the nearest Overworld biome ID for a `wg_noise_router:climate_sample()` map.".
-spec sample_biome_id(wg_noise_router:climate_sample(), term()) -> non_neg_integer().
sample_biome_id(#{
    temperature := T,
    vegetation := H,
    continents := C,
    erosion := E,
    depth := D,
    ridges := W
}, _Unused) ->
    sample_biome_id(T, H, C, E, D, W, overworld).

-doc "Sample the nearest Overworld biome ID for 6 climate channel floats.".
-spec sample_biome_id(float(), float(), float(), float(), float(), float(), atom()) -> non_neg_integer().
sample_biome_id(T, H, C, E, D, W, overworld) ->
    {BiomeId, _Leaf} = sample_biome_id_cached(T, H, C, E, D, W, overworld, undefined),
    BiomeId;
sample_biome_id(_T, _H, _C, _E, _D, _W, Dim) ->
    error({unsupported_biome_dimension, Dim}).

-doc """
Sample the nearest Overworld biome ID with warm-start leaf caching.

Tests `LastLeaf` first; if the quantized climate point lies inside `LastLeaf`
(`Dist == 0`), returns `{BiomeId, LastLeaf}` immediately without traversing the
R-tree.
""".
-spec sample_biome_id_cached(
    float(), float(), float(), float(), float(), float(),
    atom(), undefined | rtree_leaf()
) -> {non_neg_integer(), rtree_leaf()}.
sample_biome_id_cached(T, H, C, E, D, W, overworld, LastLeaf) ->
    QT = quantize(T),
    QH = quantize(H),
    QC = quantize(C),
    QE = quantize(E),
    QD = quantize(D),
    QW = quantize(W),
    case LastLeaf of
        {leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, CachedId} = Leaf ->
            case leaf_distance_sq(QT, QH, QC, QE, QD, QW, Leaf) of
                0 ->
                    {CachedId, Leaf};
                CachedDist ->
                    #{overworld_tree := Tree} = get_table(),
                    search_rtree(Tree, QT, QH, QC, QE, QD, QW, CachedDist, Leaf)
            end;
        undefined ->
            #{overworld_tree := Tree} = get_table(),
            {BestLeaf, _BestDist} = search_rtree_init(Tree, QT, QH, QC, QE, QD, QW),
            {leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, BiomeId} = BestLeaf,
            {BiomeId, BestLeaf}
    end;
sample_biome_id_cached(_T, _H, _C, _E, _D, _W, Dim, _LastLeaf) ->
    error({unsupported_biome_dimension, Dim}).

-doc "Sample the Overworld biome ID at world block coordinates `{WorldX, WorldY, WorldZ}`.".
-spec sample_biome_at(#worldgen_records:wg_noise_router{}, integer(), integer(), integer()) ->
    non_neg_integer().
sample_biome_at(#worldgen_records:wg_noise_router{} = Router, WorldX, WorldY, WorldZ) ->
    QX = WorldX bsr 2,
    QY = WorldY bsr 2,
    QZ = WorldZ bsr 2,
    Climate = wg_noise_router:sample_climate(Router, QX * 4, QY * 4, QZ * 4),
    sample_biome_id(Climate, overworld).

%%====================================================================
%% ProtoChunk Biome Stage & Lookups
%%====================================================================

-doc """
Populate `#proto_chunk.biomes` (`4x4x4` quart resolution per section) and
advance `status` to `biomes`.
""".
-spec populate_chunk_biomes(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
populate_chunk_biomes(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = biomes};
populate_chunk_biomes(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        noise_router = #worldgen_records:wg_noise_router{
            temperature = TempAst,
            vegetation = VegAst,
            continents = ContAst,
            erosion = ErosAst,
            depth = DepthAst,
            ridges = RidgesAst
        }
    }
) ->
    ensure_initialized(),
    BaseX = ChunkX * 16,
    BaseZ = ChunkZ * 16,
    MinSec = MinY bsr 4,
    MaxSec = (MinY + Height - 1) bsr 4,
    SecCount = MaxSec - MinSec + 1,
    TotalQuartsY = SecCount * 4,

    YIndepTemp = wg_density:is_y_independent(TempAst),
    YIndepVeg = wg_density:is_y_independent(VegAst),
    YIndepCont = wg_density:is_y_independent(ContAst),
    YIndepEros = wg_density:is_y_independent(ErosAst),
    YIndepDepth = wg_density:is_y_independent(DepthAst),
    YIndepRidges = wg_density:is_y_independent(RidgesAst),

    Cache0 = wg_density:new_cache(),
    %% Sample 16 (QX, QZ) columns across all vertical quarts, returning #{QY => [16 BiomeIds in QZ->QX]}
    {ColResults, _CacheFinal, _LeafFinal} = sample_columns(
        0, BaseX, BaseZ, MinY, TotalQuartsY,
        TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
        YIndepTemp, YIndepVeg, YIndepCont, YIndepEros, YIndepDepth, YIndepRidges,
        Cache0, undefined, []
    ),
    %% ColResults is list of 16 tuples of length TotalQuartsY, ordered by colIdx = QX + (QZ bsl 2)
    ColsTuple = list_to_tuple(lists:reverse(ColResults)),
    BiomesMap = build_sections_biomes(MinSec, MaxSec, MinSec, ColsTuple, #{}),
    ProtoChunk#worldgen_records:proto_chunk{
        status = biomes,
        biomes = BiomesMap
    }.

-doc """
Build an O(1) section biome lookup map `#{SecIdx => integer() | tuple()}` from
`#proto_chunk.biomes` for fast per-block lookups in `wg_surface`.
""".
-spec build_section_biome_lookup(#{integer() => non_neg_integer() | [non_neg_integer()]}) ->
    #{integer() => non_neg_integer() | tuple()}.
build_section_biome_lookup(RawBiomes) ->
    maps:map(
        fun
            (_SecIdx, Id) when is_integer(Id) -> Id;
            (_SecIdx, List) when is_list(List) -> list_to_tuple(List)
        end,
        RawBiomes
    ).

-doc "Look up the biome ID at `{LocalX, WorldY, LocalZ}` from a `build_section_biome_lookup/1` map.".
-spec get_biome_at_block(
    #{integer() => non_neg_integer() | tuple()},
    0..15,
    integer(),
    0..15
) -> non_neg_integer().
get_biome_at_block(BiomeLookup, LocalX, WorldY, LocalZ) ->
    SecIdx = WorldY bsr 4,
    case maps:find(SecIdx, BiomeLookup) of
        error ->
            0;
        {ok, Id} when is_integer(Id) ->
            Id;
        {ok, Tuple} when is_tuple(Tuple) ->
            QX = LocalX bsr 2,
            QY = (WorldY band 15) bsr 2,
            QZ = LocalZ bsr 2,
            Idx = QX + (QZ bsl 2) + (QY bsl 4) + 1,
            case element(Idx, Tuple) of
                BiomeId when is_integer(BiomeId), BiomeId >= 0 -> BiomeId;
                Other -> error({invalid_biome_id, Other})
            end
    end.

-doc "Return the flat list of Overworld climate hypercube leaves (primarily for testing).".
-spec overworld_leaves() -> [rtree_leaf()].
overworld_leaves() ->
    #{overworld_leaves := Leaves} = get_table(),
    Leaves.

-doc "Reference brute-force nearest-hypercube search over all Overworld leaves (for testing).".
-spec bruteforce_biome_id(float(), float(), float(), float(), float(), float(), atom()) ->
    non_neg_integer().
bruteforce_biome_id(T, H, C, E, D, W, overworld) ->
    QT = quantize(T),
    QH = quantize(H),
    QC = quantize(C),
    QE = quantize(E),
    QD = quantize(D),
    QW = quantize(W),
    Leaves = overworld_leaves(),
    {BestId, _BestDist} = lists:foldl(
        fun({leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, BiomeId} = Leaf, {AccId, AccDist}) ->
            Dist = leaf_distance_sq(QT, QH, QC, QE, QD, QW, Leaf),
            if
                Dist < AccDist -> {BiomeId, Dist};
                true -> {AccId, AccDist}
            end
        end,
        {0, 1 bsl 62},
        Leaves
    ),
    BestId.

-doc "Return the minimum squared quantized distance from `{T,H,C,E,D,W}` to any Overworld leaf for `BiomeId` (for testing).".
-spec min_distance_sq_for_biome(float(), float(), float(), float(), float(), float(), non_neg_integer()) ->
    non_neg_integer().
min_distance_sq_for_biome(T, H, C, E, D, W, BiomeId) ->
    QT = quantize(T),
    QH = quantize(H),
    QC = quantize(C),
    QE = quantize(E),
    QD = quantize(D),
    QW = quantize(W),
    lists:foldl(
        fun({leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, Id} = Leaf, Acc) when Id =:= BiomeId ->
                min(Acc, leaf_distance_sq(QT, QH, QC, QE, QD, QW, Leaf));
           (_, Acc) ->
                Acc
        end,
        1 bsl 62,
        overworld_leaves()
    ).

%%====================================================================
%% Column & Section Biome Sampling Helpers
%%====================================================================

sample_columns(
    16, _BaseX, _BaseZ, _MinY, _TotalQuartsY,
    _TempAst, _VegAst, _ContAst, _ErosAst, _DepthAst, _RidgesAst,
    _YT, _YV, _YC, _YE, _YD, _YR,
    Cache, LastLeaf, Acc
) ->
    {Acc, Cache, LastLeaf};
sample_columns(
    ColIdx, BaseX, BaseZ, MinY, TotalQuartsY,
    TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
    YT, YV, YC, YE, YD, YR,
    Cache0, Leaf0, Acc
) ->
    QX = ColIdx band 3,
    QZ = ColIdx bsr 2,
    WX = BaseX + QX * 4,
    WZ = BaseZ + QZ * 4,
    {FixedT, Cache1} = eval_if_y_indep(YT, TempAst, WX, MinY, WZ, Cache0),
    {FixedV, Cache2} = eval_if_y_indep(YV, VegAst, WX, MinY, WZ, Cache1),
    {FixedC, Cache3} = eval_if_y_indep(YC, ContAst, WX, MinY, WZ, Cache2),
    {FixedE, Cache4} = eval_if_y_indep(YE, ErosAst, WX, MinY, WZ, Cache3),
    {FixedD, Cache5} = eval_if_y_indep(YD, DepthAst, WX, MinY, WZ, Cache4),
    {FixedR, Cache6} = eval_if_y_indep(YR, RidgesAst, WX, MinY, WZ, Cache5),
    {ColTuple, Cache7, Leaf1} = sample_col_y(
        0, TotalQuartsY, WX, WZ, MinY,
        TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
        FixedT, FixedV, FixedC, FixedE, FixedD, FixedR,
        Cache6, Leaf0, []
    ),
    sample_columns(
        ColIdx + 1, BaseX, BaseZ, MinY, TotalQuartsY,
        TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
        YT, YV, YC, YE, YD, YR,
        Cache7, Leaf1, [ColTuple | Acc]
    ).

eval_if_y_indep(true, Ast, WX, WY, WZ, Cache) ->
    {Val, Cache1} = wg_density:eval(Ast, WX, WY, WZ, Cache),
    {{fixed, Val}, Cache1};
eval_if_y_indep(false, _Ast, _WX, _WY, _WZ, Cache) ->
    {dynamic, Cache}.

eval_or_fixed({fixed, Val}, _Ast, _WX, _WY, _WZ, Cache) ->
    {Val, Cache};
eval_or_fixed(dynamic, Ast, WX, WY, WZ, Cache) ->
    wg_density:eval(Ast, WX, WY, WZ, Cache).

sample_col_y(
    QY, TotalQuartsY, _WX, _WZ, _MinY,
    _TempAst, _VegAst, _ContAst, _ErosAst, _DepthAst, _RidgesAst,
    _FT, _FV, _FC, _FE, _FD, _FR,
    Cache, Leaf, Acc
) when QY >= TotalQuartsY ->
    {list_to_tuple(lists:reverse(Acc)), Cache, Leaf};
sample_col_y(
    QY, TotalQuartsY, WX, WZ, MinY,
    TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
    FT, FV, FC, FE, FD, FR,
    Cache0, Leaf0, Acc
) ->
    WY = MinY + QY * 4,
    {T, Cache1} = eval_or_fixed(FT, TempAst, WX, WY, WZ, Cache0),
    {V, Cache2} = eval_or_fixed(FV, VegAst, WX, WY, WZ, Cache1),
    {C, Cache3} = eval_or_fixed(FC, ContAst, WX, WY, WZ, Cache2),
    {E, Cache4} = eval_or_fixed(FE, ErosAst, WX, WY, WZ, Cache3),
    {D, Cache5} = eval_or_fixed(FD, DepthAst, WX, WY, WZ, Cache4),
    {R, Cache6} = eval_or_fixed(FR, RidgesAst, WX, WY, WZ, Cache5),
    {BiomeId, Leaf1} = sample_biome_id_cached(T, V, C, E, D, R, overworld, Leaf0),
    sample_col_y(
        QY + 1, TotalQuartsY, WX, WZ, MinY,
        TempAst, VegAst, ContAst, ErosAst, DepthAst, RidgesAst,
        FT, FV, FC, FE, FD, FR,
        Cache6, Leaf1, [BiomeId | Acc]
    ).

build_sections_biomes(SecIdx, MaxSec, _MinSec, _ColsTuple, Acc) when SecIdx > MaxSec ->
    Acc;
build_sections_biomes(SecIdx, MaxSec, MinSec, ColsTuple, Acc) ->
    BaseQY = (SecIdx - MinSec) * 4,
    %% Order: LocalQY (0..3) -> QZ (0..3) -> QX (0..3), i.e., ColIdx = 1..16
    BiomesList = [
        element(BaseQY + LocalQY + 1, element(ColIdx, ColsTuple))
        || LocalQY <- [0, 1, 2, 3],
           ColIdx <- [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    ],
    Entry = collapse_uniform_biomes(BiomesList),
    build_sections_biomes(SecIdx + 1, MaxSec, MinSec, ColsTuple, Acc#{SecIdx => Entry}).

collapse_uniform_biomes([First | Rest] = List) ->
    case all_equal(Rest, First) of
        true -> First;
        false -> List
    end.

all_equal([], _V) -> true;
all_equal([V | Rest], V) -> all_equal(Rest, V);
all_equal(_, _) -> false.

%%====================================================================
%% 7D Quantized R-Tree Construction & Search
%%====================================================================

build_rtree([]) ->
    error(empty_biome_rtree);
build_rtree([Single]) ->
    Single;
build_rtree(Nodes) when length(Nodes) =< ?MAX_CHILDREN ->
    make_branch(Nodes);
build_rtree(Nodes) ->
    {BestAxis, Sorted} = best_split_axis(Nodes),
    _ = BestAxis,
    Groups = chunk_groups(Sorted, group_size(length(Sorted))),
    Parents = [build_rtree(G) || G <- Groups],
    build_rtree(Parents).

group_size(N) ->
    %% Vanilla branching factor 6: chunk into ceil(N / 6) balanced groups
    %% or groups of size max(6, ceil(N / 6^k))
    Step = compute_step(N, ?MAX_CHILDREN),
    Step.

compute_step(N, Factor) when N =< Factor ->
    1;
compute_step(N, Factor) ->
    Next = Factor * ?MAX_CHILDREN,
    case N =< Next of
        true -> (N + ?MAX_CHILDREN - 1) div ?MAX_CHILDREN;
        false -> compute_step(N, Next)
    end.

chunk_groups([], _Size) ->
    [];
chunk_groups(List, Size) ->
    {Chunk, Rest} = split_n(Size, List, []),
    [Chunk | chunk_groups(Rest, Size)].

split_n(0, List, Acc) ->
    {lists:reverse(Acc), List};
split_n(_N, [], Acc) ->
    {lists:reverse(Acc), []};
split_n(N, [H | T], Acc) ->
    split_n(N - 1, T, [H | Acc]).

best_split_axis(Nodes) ->
    GroupSize = group_size(length(Nodes)),
    {BestAxis, BestSorted, _BestCost} = lists:foldl(
        fun(Axis, {BestAxis, BestSorted, BestCost}) ->
            Sorted = sort_by_axis(Axis, Nodes),
            Cost = total_group_cost(Sorted, GroupSize),
            if
                Cost < BestCost -> {Axis, Sorted, Cost};
                true -> {BestAxis, BestSorted, BestCost}
            end
        end,
        {1, sort_by_axis(1, Nodes), 1 bsl 100},
        [1, 2, 3, 4, 5, 6, 7]
    ),
    {BestAxis, BestSorted}.

sort_by_axis(Axis, Nodes) ->
    lists:sort(
        fun(A, B) ->
            axis_mid(Axis, A) =< axis_mid(Axis, B)
        end,
        Nodes
    ).

axis_mid(1, N) -> element(2, N) + element(3, N);
axis_mid(2, N) -> element(4, N) + element(5, N);
axis_mid(3, N) -> element(6, N) + element(7, N);
axis_mid(4, N) -> element(8, N) + element(9, N);
axis_mid(5, N) -> element(10, N) + element(11, N);
axis_mid(6, N) -> element(12, N) + element(13, N);
axis_mid(7, {leaf, _, _, _, _, _, _, _, _, _, _, _, _, O, _}) -> O * 2;
axis_mid(7, {branch, _, _, _, _, _, _, _, _, _, _, _, _, OMin, OMax, _}) -> OMin + OMax.

total_group_cost(Sorted, GroupSize) ->
    Groups = chunk_groups(Sorted, GroupSize),
    lists:foldl(
        fun(G, Acc) ->
            {branch, TMin, TMax, HMin, HMax, CMin, CMax, EMin, EMax, DMin, DMax, WMin, WMax, OMin, OMax, _} = make_branch(G),
            Span = (TMax - TMin) + (HMax - HMin) + (CMax - CMin) +
                   (EMax - EMin) + (DMax - DMin) + (WMax - WMin) + (OMax - OMin),
            Acc + Span
        end,
        0,
        Groups
    ).

make_branch([First | Rest] = Children) ->
    {TMin0, TMax0, HMin0, HMax0, CMin0, CMax0, EMin0, EMax0, DMin0, DMax0, WMin0, WMax0, OMin0, OMax0} = node_bounds(First),
    {TMin, TMax, HMin, HMax, CMin, CMax, EMin, EMax, DMin, DMax, WMin, WMax, OMin, OMax} =
        lists:foldl(
            fun(N, {T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, O0, O1}) ->
                {NT0, NT1, NH0, NH1, NC0, NC1, NE0, NE1, ND0, ND1, NW0, NW1, NO0, NO1} = node_bounds(N),
                {
                    min(T0, NT0), max(T1, NT1),
                    min(H0, NH0), max(H1, NH1),
                    min(C0, NC0), max(C1, NC1),
                    min(E0, NE0), max(E1, NE1),
                    min(D0, ND0), max(D1, ND1),
                    min(W0, NW0), max(W1, NW1),
                    min(O0, NO0), max(O1, NO1)
                }
            end,
            {TMin0, TMax0, HMin0, HMax0, CMin0, CMax0, EMin0, EMax0, DMin0, DMax0, WMin0, WMax0, OMin0, OMax0},
            Rest
        ),
    {branch, TMin, TMax, HMin, HMax, CMin, CMax, EMin, EMax, DMin, DMax, WMin, WMax, OMin, OMax, list_to_tuple(Children)}.

node_bounds({leaf, T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, O, _BiomeId}) ->
    {T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, O, O};
node_bounds({branch, T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, O0, O1, _}) ->
    {T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, O0, O1}.

search_rtree(Tree, T, H, C, E, D, W, BestDist, BestLeaf) ->
    {BestLeaf1, _BestDist1} = visit_node(Tree, T, H, C, E, D, W, BestDist, BestLeaf),
    {leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, BiomeId} = BestLeaf1,
    {BiomeId, BestLeaf1}.

search_rtree_init(Tree, T, H, C, E, D, W) ->
    visit_node(Tree, T, H, C, E, D, W, 1 bsl 62, undefined).

visit_node({leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, _} = Leaf, T, H, C, E, D, W, BestDist, BestLeaf) ->
    Dist = leaf_distance_sq(T, H, C, E, D, W, Leaf),
    if
        Dist < BestDist -> {Leaf, Dist};
        true -> {BestLeaf, BestDist}
    end;
visit_node({branch, _, _, _, _, _, _, _, _, _, _, _, _, _, _, Children}, T, H, C, E, D, W, BestDist, BestLeaf) ->
    visit_children(1, tuple_size(Children), Children, T, H, C, E, D, W, BestDist, BestLeaf).

visit_children(Idx, Size, _Children, _T, _H, _C, _E, _D, _W, BestDist, BestLeaf) when Idx > Size ->
    {BestLeaf, BestDist};
visit_children(Idx, Size, Children, T, H, C, E, D, W, BestDist, BestLeaf) ->
    Child = element(Idx, Children),
    MinDist = node_distance_sq(T, H, C, E, D, W, Child),
    if
        MinDist >= BestDist ->
            visit_children(Idx + 1, Size, Children, T, H, C, E, D, W, BestDist, BestLeaf);
        true ->
            case Child of
                {leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, _} ->
                    if
                        MinDist =:= 0 -> {Child, 0};
                        true -> visit_children(Idx + 1, Size, Children, T, H, C, E, D, W, MinDist, Child)
                    end;
                {branch, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _} ->
                    {BestLeaf1, BestDist1} = visit_node(Child, T, H, C, E, D, W, BestDist, BestLeaf),
                    if
                        BestDist1 =:= 0 -> {BestLeaf1, 0};
                        true -> visit_children(Idx + 1, Size, Children, T, H, C, E, D, W, BestDist1, BestLeaf1)
                    end
            end
    end.

-compile({inline, [axis_dist/3, leaf_distance_sq/7, node_distance_sq/7]}).

axis_dist(V, Min, Max) ->
    if
        V > Max -> V - Max;
        V < Min -> Min - V;
        true -> 0
    end.

leaf_distance_sq(T, H, C, E, D, W, {leaf, T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, OffsetSq, _}) ->
    DT = axis_dist(T, T0, T1),
    DH = axis_dist(H, H0, H1),
    DC = axis_dist(C, C0, C1),
    DE = axis_dist(E, E0, E1),
    DD = axis_dist(D, D0, D1),
    DW = axis_dist(W, W0, W1),
    DT * DT + DH * DH + DC * DC + DE * DE + DD * DD + DW * DW + OffsetSq.

node_distance_sq(T, H, C, E, D, W, {leaf, _, _, _, _, _, _, _, _, _, _, _, _, _, _} = Leaf) ->
    leaf_distance_sq(T, H, C, E, D, W, Leaf);
node_distance_sq(T, H, C, E, D, W, {branch, T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, OMin, _, _}) ->
    DT = axis_dist(T, T0, T1),
    DH = axis_dist(H, H0, H1),
    DC = axis_dist(C, C0, C1),
    DE = axis_dist(E, E0, E1),
    DD = axis_dist(D, D0, D1),
    DW = axis_dist(W, W0, W1),
    DT * DT + DH * DH + DC * DC + DE * DE + DD * DD + DW * DW + OMin.

%%====================================================================
%% Vanilla OverworldBiomeBuilder Climate Tables
%%====================================================================

build_overworld_leaves(NameToId) ->
    Temps = {
        span(-1.0, -0.45),
        span(-0.45, -0.15),
        span(-0.15, 0.2),
        span(0.2, 0.55),
        span(0.55, 1.0)
    },
    Humids = {
        span(-1.0, -0.35),
        span(-0.35, -0.1),
        span(-0.1, 0.1),
        span(0.1, 0.3),
        span(0.3, 1.0)
    },
    Erosions = {
        span(-1.0, -0.78),
        span(-0.78, -0.375),
        span(-0.375, -0.2225),
        span(-0.2225, 0.05),
        span(0.05, 0.45),
        span(0.45, 0.55),
        span(0.55, 1.0)
    },
    Conts = #{
        full => span(-1.0, 1.0),
        mushroom => span(-1.2, -1.05),
        deep_ocean => span(-1.05, -0.455),
        ocean => span(-0.455, -0.19),
        coast => span(-0.19, -0.11),
        inland => span(-0.11, 0.55),
        near_inland => span(-0.11, 0.03),
        mid_inland => span(0.03, 0.3),
        far_inland => span(0.3, 1.0),
        underground_dripstone => span(0.8, 1.0)
    },
    Acc0 = [],
    Acc1 = add_off_coast_biomes(Temps, Conts, NameToId, Acc0),
    Acc2 = add_inland_biomes(Temps, Humids, Erosions, Conts, NameToId, Acc1),
    Acc3 = add_underground_biomes(Temps, Humids, Erosions, Conts, NameToId, Acc2),
    lists:reverse(Acc3).

span(Min, Max) when Min =< Max ->
    {quantize(Min), quantize(Max)};
span(Min, Max) ->
    error({invalid_span, Min, Max}).

span_union({MinA, MaxA}, {MinB, MaxB}) ->
    {min(MinA, MinB), max(MaxA, MaxB)}.

add_surface_biome(T, H, C, E, W, Offset, BiomeBin, NameToId, Acc) ->
    BiomeId = maps:get(BiomeBin, NameToId),
    OffsetQ = quantize(Offset),
    OffsetSq = OffsetQ * OffsetQ,
    D0 = {0, 0},
    D1 = {10000, 10000},
    L0 = make_leaf(T, H, C, E, D0, W, OffsetSq, BiomeId),
    L1 = make_leaf(T, H, C, E, D1, W, OffsetSq, BiomeId),
    [L1, L0 | Acc].

add_underground_biome(T, H, C, E, D, W, Offset, BiomeBin, NameToId, Acc) ->
    BiomeId = maps:get(BiomeBin, NameToId),
    OffsetQ = quantize(Offset),
    OffsetSq = OffsetQ * OffsetQ,
    [make_leaf(T, H, C, E, D, W, OffsetSq, BiomeId) | Acc].

make_leaf({T0, T1}, {H0, H1}, {C0, C1}, {E0, E1}, {D0, D1}, {W0, W1}, OffsetSq, BiomeId) ->
    {leaf, T0, T1, H0, H1, C0, C1, E0, E1, D0, D1, W0, W1, OffsetSq, BiomeId}.

add_off_coast_biomes(Temps, Conts, NameToId, Acc0) ->
    Full = span(-1.0, 1.0),
    Mushroom = maps:get(mushroom, Conts),
    DeepOcean = maps:get(deep_ocean, Conts),
    Ocean = maps:get(ocean, Conts),
    Acc1 = add_surface_biome(Full, Full, Mushroom, Full, Full, 0.0, <<"minecraft:mushroom_fields">>, NameToId, Acc0),
    Oceans = {
        {<<"minecraft:deep_frozen_ocean">>, <<"minecraft:deep_cold_ocean">>, <<"minecraft:deep_ocean">>, <<"minecraft:deep_lukewarm_ocean">>, <<"minecraft:warm_ocean">>},
        {<<"minecraft:frozen_ocean">>, <<"minecraft:cold_ocean">>, <<"minecraft:ocean">>, <<"minecraft:lukewarm_ocean">>, <<"minecraft:warm_ocean">>}
    },
    lists:foldl(
        fun(TI, AccIn) ->
            T = element(TI, Temps),
            DeepB = element(TI, element(1, Oceans)),
            ShallowB = element(TI, element(2, Oceans)),
            A1 = add_surface_biome(T, Full, DeepOcean, Full, Full, 0.0, DeepB, NameToId, AccIn),
            add_surface_biome(T, Full, Ocean, Full, Full, 0.0, ShallowB, NameToId, A1)
        end,
        Acc1,
        [1, 2, 3, 4, 5]
    ).

add_inland_biomes(Temps, Humids, Erosions, Conts, NameToId, Acc0) ->
    Slices = [
        {mid, span(-1.0, -0.93333334)},
        {high, span(-0.93333334, -0.76666665)},
        {peaks, span(-0.76666665, -0.56666666)},
        {high, span(-0.56666666, -0.4)},
        {mid, span(-0.4, -0.26666668)},
        {low, span(-0.26666668, -0.05)},
        {valleys, span(-0.05, 0.05)},
        {low, span(0.05, 0.26666668)},
        {mid, span(0.26666668, 0.4)},
        {high, span(0.4, 0.56666666)},
        {peaks, span(0.56666666, 0.76666665)},
        {high, span(0.76666665, 0.93333334)},
        {mid, span(0.93333334, 1.0)}
    ],
    lists:foldl(
        fun({Kind, W}, AccIn) ->
            case Kind of
                peaks -> add_peaks(Temps, Humids, Erosions, Conts, W, NameToId, AccIn);
                high -> add_high_slice(Temps, Humids, Erosions, Conts, W, NameToId, AccIn);
                mid -> add_mid_slice(Temps, Humids, Erosions, Conts, W, NameToId, AccIn);
                low -> add_low_slice(Temps, Humids, Erosions, Conts, W, NameToId, AccIn);
                valleys -> add_valleys(Temps, Humids, Erosions, Conts, W, NameToId, AccIn)
            end
        end,
        Acc0,
        Slices
    ).

add_peaks(Temps, Humids, Erosions, Conts, W, NameToId, Acc0) ->
    Coast = maps:get(coast, Conts),
    NearInland = maps:get(near_inland, Conts),
    MidInland = maps:get(mid_inland, Conts),
    FarInland = maps:get(far_inland, Conts),
    Inland = maps:get(inland, Conts),
    E0 = element(1, Erosions),
    E1 = element(2, Erosions),
    E2 = element(3, Erosions),
    E3 = element(4, Erosions),
    E4 = element(5, Erosions),
    E5 = element(6, Erosions),
    E6 = element(7, Erosions),
    CoastToMid = span_union(Coast, MidInland),
    NearToFar = span_union(NearInland, FarInland),
    MidToFar = span_union(MidInland, FarInland),
    for_th(
        fun(TI, HI, Acc) ->
            T = element(TI, Temps),
            H = element(HI, Humids),
            Regular = pick_middle_biome(TI, HI, W),
            RegularOrBadlands = pick_middle_or_badlands(TI, HI, W),
            Plateau = pick_plateau_biome(TI, HI, W),
            Slope = pick_slope_biome(TI, HI, W),
            Peak = pick_peak_biome(TI, HI, W),
            Shattered = pick_shattered_biome(TI, HI, W),
            ShatteredCoast = pick_shattered_coast(TI, HI, W),

            A1 = add_surface_biome(T, H, span_union(Coast, NearInland), E0, W, 0.0, Slope, NameToId, Acc),
            A2 = add_surface_biome(T, H, MidToFar, E0, W, 0.0, Peak, NameToId, A1),
            A3 = add_surface_biome(T, H, Coast, E1, W, 0.0, <<"minecraft:stony_shore">>, NameToId, A2),
            A4 = add_surface_biome(T, H, NearToFar, E1, W, 0.0, Slope, NameToId, A3),
            A5 = add_surface_biome(T, H, CoastToMid, span_union(E2, E3), W, 0.0, RegularOrBadlands, NameToId, A4),
            A6 = add_surface_biome(T, H, FarInland, E2, W, 0.0, Plateau, NameToId, A5),
            A7 = add_surface_biome(T, H, FarInland, E3, W, 0.0, RegularOrBadlands, NameToId, A6),
            A8 = add_surface_biome(T, H, Coast, E4, W, 0.0, Regular, NameToId, A7),
            A9 = add_surface_biome(T, H, Inland, E4, W, 0.0, Regular, NameToId, A8),
            A10 = add_surface_biome(T, H, Coast, E5, W, 0.0, ShatteredCoast, NameToId, A9),
            A11 = add_surface_biome(T, H, NearToFar, E5, W, 0.0, Shattered, NameToId, A10),
            add_surface_biome(T, H, span_union(Coast, FarInland), E6, W, 0.0, Regular, NameToId, A11)
        end,
        Acc0
    ).

add_high_slice(Temps, Humids, Erosions, Conts, W, NameToId, Acc0) ->
    Coast = maps:get(coast, Conts),
    NearInland = maps:get(near_inland, Conts),
    MidInland = maps:get(mid_inland, Conts),
    FarInland = maps:get(far_inland, Conts),
    Inland = maps:get(inland, Conts),
    E0 = element(1, Erosions),
    E1 = element(2, Erosions),
    E2 = element(3, Erosions),
    E3 = element(4, Erosions),
    E4 = element(5, Erosions),
    E5 = element(6, Erosions),
    E6 = element(7, Erosions),
    CoastToMid = span_union(Coast, MidInland),
    NearToFar = span_union(NearInland, FarInland),
    MidToFar = span_union(MidInland, FarInland),
    for_th(
        fun(TI, HI, Acc) ->
            T = element(TI, Temps),
            H = element(HI, Humids),
            Regular = pick_middle_biome(TI, HI, W),
            RegularOrBadlands = pick_middle_or_badlands(TI, HI, W),
            Plateau = pick_plateau_biome(TI, HI, W),
            Slope = pick_slope_biome(TI, HI, W),
            Shattered = pick_shattered_biome(TI, HI, W),
            ShatteredCoast = pick_shattered_coast(TI, HI, W),
            Swamp = pick_swamp_biome(TI),

            A1 = add_surface_biome(T, H, Coast, span_union(E0, E1), W, 0.0, Regular, NameToId, Acc),
            A2 = add_surface_biome(T, H, NearInland, E0, W, 0.0, Slope, NameToId, A1),
            A3 = add_surface_biome(T, H, MidToFar, E0, W, 0.0, Slope, NameToId, A2),
            A4 = add_surface_biome(T, H, NearInland, E1, W, 0.0, Plateau, NameToId, A3),
            A5 = add_surface_biome(T, H, MidToFar, E1, W, 0.0, Plateau, NameToId, A4),
            A6 = add_surface_biome(T, H, CoastToMid, span_union(E2, E3), W, 0.0, Regular, NameToId, A5),
            A7 = add_surface_biome(T, H, FarInland, E2, W, 0.0, Plateau, NameToId, A6),
            A8 = add_surface_biome(T, H, FarInland, E3, W, 0.0, RegularOrBadlands, NameToId, A7),
            A9 = add_surface_biome(T, H, span_union(Coast, Inland), E4, W, 0.0, Regular, NameToId, A8),
            A10 = add_surface_biome(T, H, Coast, E5, W, 0.0, ShatteredCoast, NameToId, A9),
            A11 = add_surface_biome(T, H, NearToFar, E5, W, 0.0, Shattered, NameToId, A10),
            A12 = add_surface_biome(T, H, Coast, E6, W, 0.0, Regular, NameToId, A11),
            add_surface_biome(T, H, NearToFar, E6, W, 0.0, Swamp, NameToId, A12)
        end,
        Acc0
    ).

add_mid_slice(Temps, Humids, Erosions, Conts, W, NameToId, Acc0) ->
    Coast = maps:get(coast, Conts),
    NearInland = maps:get(near_inland, Conts),
    MidInland = maps:get(mid_inland, Conts),
    FarInland = maps:get(far_inland, Conts),
    Inland = maps:get(inland, Conts),
    E0 = element(1, Erosions),
    E1 = element(2, Erosions),
    E2 = element(3, Erosions),
    E3 = element(4, Erosions),
    E4 = element(5, Erosions),
    E5 = element(6, Erosions),
    E6 = element(7, Erosions),
    NearToFar = span_union(NearInland, FarInland),
    MidToFar = span_union(MidInland, FarInland),
    for_th(
        fun(TI, HI, Acc) ->
            T = element(TI, Temps),
            H = element(HI, Humids),
            Regular = pick_middle_biome(TI, HI, W),
            RegularOrBadlands = pick_middle_or_badlands(TI, HI, W),
            Badlands = pick_badlands_biome(HI, W),
            Plateau = pick_plateau_biome(TI, HI, W),
            Shattered = pick_shattered_biome(TI, HI, W),
            ShatteredOrWindswept = case TI >= 4 andalso HI =< 2 of
                true -> <<"minecraft:windswept_savanna">>;
                false -> Shattered
            end,
            Beach = pick_beach_biome(TI, HI),
            Swamp = pick_swamp_biome(TI),

            A1 = add_surface_biome(T, H, Coast, span_union(E0, E2), W, 0.0, <<"minecraft:stony_shore">>, NameToId, Acc),
            A2 = add_surface_biome(T, H, NearToFar, E0, W, 0.0, Plateau, NameToId, A1),
            A3 = add_surface_biome(T, H, span_union(NearInland, MidInland), E1, W, 0.0, RegularOrBadlands, NameToId, A2),
            A4 = add_surface_biome(T, H, FarInland, E1, W, 0.0, Plateau, NameToId, A3),
            A5 = add_surface_biome(T, H, NearInland, E2, W, 0.0, Regular, NameToId, A4),
            A6 = add_surface_biome(T, H, MidInland, E2, W, 0.0, RegularOrBadlands, NameToId, A5),
            A7 = add_surface_biome(T, H, FarInland, E2, W, 0.0, Plateau, NameToId, A6),
            A8 = add_surface_biome(T, H, span_union(Coast, NearInland), E3, W, 0.0, Regular, NameToId, A7),
            A9 = add_surface_biome(T, H, MidToFar, E3, W, 0.0, RegularOrBadlands, NameToId, A8),
            A10 = case is_badlands_temp(TI) andalso elem_max(W) < 0 of
                true -> add_surface_biome(T, H, FarInland, E3, W, 0.0, Badlands, NameToId, A9);
                false -> A9
            end,
            A11 = add_surface_biome(T, H, span_union(Coast, Inland), E4, W, 0.0, Regular, NameToId, A10),
            A12 = add_surface_biome(T, H, Coast, E5, W, 0.0, Beach, NameToId, A11),
            A13 = add_surface_biome(T, H, NearToFar, E5, W, 0.0, ShatteredOrWindswept, NameToId, A12),
            A14 = add_surface_biome(T, H, Coast, E6, W, 0.0, Beach, NameToId, A13),
            add_surface_biome(T, H, NearToFar, E6, W, 0.0, Swamp, NameToId, A14)
        end,
        Acc0
    ).

add_low_slice(Temps, Humids, Erosions, Conts, W, NameToId, Acc0) ->
    Coast = maps:get(coast, Conts),
    NearInland = maps:get(near_inland, Conts),
    MidInland = maps:get(mid_inland, Conts),
    FarInland = maps:get(far_inland, Conts),
    Inland = maps:get(inland, Conts),
    E0 = element(1, Erosions),
    E1 = element(2, Erosions),
    E2 = element(3, Erosions),
    E3 = element(4, Erosions),
    E4 = element(5, Erosions),
    E5 = element(6, Erosions),
    E6 = element(7, Erosions),
    NearToFar = span_union(NearInland, FarInland),
    for_th(
        fun(TI, HI, Acc) ->
            T = element(TI, Temps),
            H = element(HI, Humids),
            Regular = pick_middle_biome(TI, HI, W),
            RegularOrBadlands = pick_middle_or_badlands(TI, HI, W),
            Beach = pick_beach_biome(TI, HI),
            Swamp = pick_swamp_biome(TI),
            ShatteredOrWindswept = case TI >= 4 andalso HI =< 2 of
                true -> <<"minecraft:windswept_savanna">>;
                false -> Regular
            end,

            A1 = add_surface_biome(T, H, Coast, span_union(E0, E2), W, 0.0, <<"minecraft:stony_shore">>, NameToId, Acc),
            A2 = add_surface_biome(T, H, NearToFar, span_union(E0, E1), W, 0.0, RegularOrBadlands, NameToId, A1),
            A3 = add_surface_biome(T, H, NearInland, E2, W, 0.0, Regular, NameToId, A2),
            A4 = add_surface_biome(T, H, span_union(MidInland, FarInland), E2, W, 0.0, RegularOrBadlands, NameToId, A3),
            A5 = add_surface_biome(T, H, Coast, span_union(E3, E4), W, 0.0, Beach, NameToId, A4),
            A6 = add_surface_biome(T, H, Inland, span_union(E3, E4), W, 0.0, Regular, NameToId, A5),
            A7 = add_surface_biome(T, H, Coast, E5, W, 0.0, Beach, NameToId, A6),
            A8 = add_surface_biome(T, H, NearToFar, E5, W, 0.0, ShatteredOrWindswept, NameToId, A7),
            A9 = add_surface_biome(T, H, Coast, E6, W, 0.0, Beach, NameToId, A8),
            add_surface_biome(T, H, NearToFar, E6, W, 0.0, Swamp, NameToId, A9)
        end,
        Acc0
    ).

add_valleys(Temps, Humids, Erosions, Conts, W, NameToId, Acc0) ->
    Coast = maps:get(coast, Conts),
    NearInland = maps:get(near_inland, Conts),
    MidInland = maps:get(mid_inland, Conts),
    FarInland = maps:get(far_inland, Conts),
    E0 = element(1, Erosions),
    E1 = element(2, Erosions),
    E2 = element(3, Erosions),
    E5 = element(6, Erosions),
    E6 = element(7, Erosions),
    NearToFar = span_union(NearInland, FarInland),
    for_th(
        fun(TI, HI, Acc) ->
            T = element(TI, Temps),
            H = element(HI, Humids),
            River = pick_river_biome(TI),
            Swamp = pick_swamp_biome(TI),
            A1 = add_surface_biome(T, H, Coast, span_union(E0, E1), W, 0.0, River, NameToId, Acc),
            A2 = add_surface_biome(T, H, NearInland, span_union(E0, E5), W, 0.0, River, NameToId, A1),
            A3 = add_surface_biome(T, H, span_union(MidInland, FarInland), span_union(E0, E5), W, 0.0, River, NameToId, A2),
            A4 = add_surface_biome(T, H, Coast, span_union(E2, E5), W, 0.0, pick_beach_biome(TI, HI), NameToId, A3),
            A5 = add_surface_biome(T, H, Coast, E6, W, 0.0, River, NameToId, A4),
            add_surface_biome(T, H, NearToFar, E6, W, 0.0, Swamp, NameToId, A5)
        end,
        Acc0
    ).

add_underground_biomes(Temps, Humids, Erosions, Conts, NameToId, Acc0) ->
    Full = span(-1.0, 1.0),
    DepthCave = span(0.2, 0.9),
    DepthDeepDark = {11000, 11000},
    HLush = span(0.7, 1.0),
    CDeep = maps:get(underground_dripstone, Conts),
    EDeepDark = span_union(element(1, Erosions), element(2, Erosions)),
    %% Sulfur caves: warm/hot + arid underground
    T5 = element(5, Temps),
    H1 = element(1, Humids),
    Acc1 = add_underground_biome(Full, Full, CDeep, Full, DepthCave, Full, 0.0, <<"minecraft:dripstone_caves">>, NameToId, Acc0),
    Acc2 = add_underground_biome(Full, HLush, Full, Full, DepthCave, Full, 0.0, <<"minecraft:lush_caves">>, NameToId, Acc1),
    Acc3 = add_underground_biome(T5, H1, Full, Full, DepthCave, Full, 0.0, <<"minecraft:sulfur_caves">>, NameToId, Acc2),
    add_underground_biome(Full, Full, Full, EDeepDark, DepthDeepDark, Full, 0.0, <<"minecraft:deep_dark">>, NameToId, Acc3).

for_th(Fun, Acc0) ->
    lists:foldl(
        fun(TI, AccOuter) ->
            lists:foldl(
                fun(HI, AccInner) -> Fun(TI, HI, AccInner) end,
                AccOuter,
                [1, 2, 3, 4, 5]
            )
        end,
        Acc0,
        [1, 2, 3, 4, 5]
    ).

elem_max({_Min, Max}) -> Max.

is_badlands_temp(5) -> true;
is_badlands_temp(_) -> false.

pick_river_biome(1) -> <<"minecraft:frozen_river">>;
pick_river_biome(_) -> <<"minecraft:river">>.

pick_swamp_biome(TI) when TI >= 4 -> <<"minecraft:mangrove_swamp">>;
pick_swamp_biome(_) -> <<"minecraft:swamp">>.

pick_beach_biome(1, _HI) -> <<"minecraft:snowy_beach">>;
pick_beach_biome(5, _HI) -> <<"minecraft:desert">>;
pick_beach_biome(_, _) -> <<"minecraft:beach">>.

pick_middle_or_badlands(5, HI, W) ->
    pick_badlands_biome(HI, W);
pick_middle_or_badlands(TI, HI, W) ->
    pick_middle_biome(TI, HI, W).

pick_badlands_biome(HI, _W) when HI >= 4 ->
    <<"minecraft:wooded_badlands">>;
pick_badlands_biome(_HI, W) ->
    case elem_max(W) < 0 of
        true -> <<"minecraft:badlands">>;
        false -> <<"minecraft:eroded_badlands">>
    end.

pick_slope_biome(TI, HI, W) when TI >= 4 ->
    pick_plateau_biome(TI, HI, W);
pick_slope_biome(TI, HI, _W) when TI =< 2, HI =< 2 ->
    <<"minecraft:snowy_slopes">>;
pick_slope_biome(TI, _HI, _W) when TI =< 2 ->
    <<"minecraft:grove">>;
pick_slope_biome(TI, HI, W) ->
    pick_plateau_biome(TI, HI, W).

pick_peak_biome(TI, _HI, W) when TI =< 3 ->
    case elem_max(W) < 0 of
        true -> <<"minecraft:jagged_peaks">>;
        false -> <<"minecraft:frozen_peaks">>
    end;
pick_peak_biome(4, _HI, _W) ->
    <<"minecraft:stony_peaks">>;
pick_peak_biome(5, HI, W) ->
    pick_badlands_biome(HI, W).

pick_shattered_coast(TI, HI, W) ->
    case elem_max(W) < 0 of
        true -> pick_middle_biome(TI, HI, W);
        false -> pick_shattered_biome(TI, HI, W)
    end.

pick_middle_biome(TI, HI, W) ->
    Base = middle_biome(TI, HI),
    case elem_max(W) < 0 of
        true ->
            Base;
        false ->
            case middle_biome_variant(TI, HI) of
                none -> Base;
                Variant -> Variant
            end
    end.

pick_plateau_biome(TI, HI, W) ->
    Base = plateau_biome(TI, HI),
    case elem_max(W) < 0 of
        true ->
            Base;
        false ->
            case plateau_biome_variant(TI, HI) of
                none -> Base;
                Variant -> Variant
            end
    end.

pick_shattered_biome(TI, HI, W) ->
    case shattered_biome(TI, HI) of
        none -> pick_middle_biome(TI, HI, W);
        Biome -> Biome
    end.

middle_biome(1, 1) -> <<"minecraft:snowy_plains">>;
middle_biome(1, 2) -> <<"minecraft:snowy_plains">>;
middle_biome(1, 3) -> <<"minecraft:snowy_plains">>;
middle_biome(1, 4) -> <<"minecraft:snowy_taiga">>;
middle_biome(1, 5) -> <<"minecraft:taiga">>;
middle_biome(2, 1) -> <<"minecraft:plains">>;
middle_biome(2, 2) -> <<"minecraft:plains">>;
middle_biome(2, 3) -> <<"minecraft:forest">>;
middle_biome(2, 4) -> <<"minecraft:taiga">>;
middle_biome(2, 5) -> <<"minecraft:old_growth_spruce_taiga">>;
middle_biome(3, 1) -> <<"minecraft:flower_forest">>;
middle_biome(3, 2) -> <<"minecraft:plains">>;
middle_biome(3, 3) -> <<"minecraft:forest">>;
middle_biome(3, 4) -> <<"minecraft:birch_forest">>;
middle_biome(3, 5) -> <<"minecraft:dark_forest">>;
middle_biome(4, 1) -> <<"minecraft:savanna">>;
middle_biome(4, 2) -> <<"minecraft:savanna">>;
middle_biome(4, 3) -> <<"minecraft:forest">>;
middle_biome(4, 4) -> <<"minecraft:jungle">>;
middle_biome(4, 5) -> <<"minecraft:jungle">>;
middle_biome(5, _) -> <<"minecraft:desert">>.

middle_biome_variant(1, 1) -> <<"minecraft:ice_spikes">>;
middle_biome_variant(1, 3) -> <<"minecraft:snowy_taiga">>;
middle_biome_variant(2, 5) -> <<"minecraft:old_growth_pine_taiga">>;
middle_biome_variant(3, 1) -> <<"minecraft:sunflower_plains">>;
middle_biome_variant(3, 4) -> <<"minecraft:old_growth_birch_forest">>;
middle_biome_variant(4, 3) -> <<"minecraft:plains">>;
middle_biome_variant(4, 4) -> <<"minecraft:sparse_jungle">>;
middle_biome_variant(4, 5) -> <<"minecraft:bamboo_jungle">>;
middle_biome_variant(_, _) -> none.

plateau_biome(1, 1) -> <<"minecraft:snowy_plains">>;
plateau_biome(1, 2) -> <<"minecraft:snowy_plains">>;
plateau_biome(1, 3) -> <<"minecraft:snowy_plains">>;
plateau_biome(1, 4) -> <<"minecraft:snowy_taiga">>;
plateau_biome(1, 5) -> <<"minecraft:snowy_taiga">>;
plateau_biome(2, 1) -> <<"minecraft:meadow">>;
plateau_biome(2, 2) -> <<"minecraft:meadow">>;
plateau_biome(2, 3) -> <<"minecraft:forest">>;
plateau_biome(2, 4) -> <<"minecraft:taiga">>;
plateau_biome(2, 5) -> <<"minecraft:old_growth_spruce_taiga">>;
plateau_biome(3, 1) -> <<"minecraft:meadow">>;
plateau_biome(3, 2) -> <<"minecraft:meadow">>;
plateau_biome(3, 3) -> <<"minecraft:meadow">>;
plateau_biome(3, 4) -> <<"minecraft:meadow">>;
plateau_biome(3, 5) -> <<"minecraft:pale_garden">>;
plateau_biome(4, 1) -> <<"minecraft:savanna_plateau">>;
plateau_biome(4, 2) -> <<"minecraft:savanna_plateau">>;
plateau_biome(4, 3) -> <<"minecraft:forest">>;
plateau_biome(4, 4) -> <<"minecraft:forest">>;
plateau_biome(4, 5) -> <<"minecraft:jungle">>;
plateau_biome(5, 1) -> <<"minecraft:badlands">>;
plateau_biome(5, 2) -> <<"minecraft:badlands">>;
plateau_biome(5, 3) -> <<"minecraft:badlands">>;
plateau_biome(5, 4) -> <<"minecraft:wooded_badlands">>;
plateau_biome(5, 5) -> <<"minecraft:wooded_badlands">>.

plateau_biome_variant(1, 1) -> <<"minecraft:ice_spikes">>;
plateau_biome_variant(2, 1) -> <<"minecraft:cherry_grove">>;
plateau_biome_variant(2, 3) -> <<"minecraft:meadow">>;
plateau_biome_variant(2, 4) -> <<"minecraft:meadow">>;
plateau_biome_variant(2, 5) -> <<"minecraft:old_growth_pine_taiga">>;
plateau_biome_variant(3, 1) -> <<"minecraft:cherry_grove">>;
plateau_biome_variant(3, 2) -> <<"minecraft:cherry_grove">>;
plateau_biome_variant(3, 3) -> <<"minecraft:forest">>;
plateau_biome_variant(3, 4) -> <<"minecraft:birch_forest">>;
plateau_biome_variant(5, 1) -> <<"minecraft:eroded_badlands">>;
plateau_biome_variant(5, 2) -> <<"minecraft:eroded_badlands">>;
plateau_biome_variant(_, _) -> none.

shattered_biome(1, 1) -> <<"minecraft:windswept_gravelly_hills">>;
shattered_biome(1, 2) -> <<"minecraft:windswept_gravelly_hills">>;
shattered_biome(1, 3) -> <<"minecraft:windswept_hills">>;
shattered_biome(1, 4) -> <<"minecraft:windswept_forest">>;
shattered_biome(1, 5) -> <<"minecraft:windswept_forest">>;
shattered_biome(2, 1) -> <<"minecraft:windswept_gravelly_hills">>;
shattered_biome(2, 2) -> <<"minecraft:windswept_gravelly_hills">>;
shattered_biome(2, 3) -> <<"minecraft:windswept_hills">>;
shattered_biome(2, 4) -> <<"minecraft:windswept_forest">>;
shattered_biome(2, 5) -> <<"minecraft:windswept_forest">>;
shattered_biome(3, 1) -> <<"minecraft:windswept_hills">>;
shattered_biome(3, 2) -> <<"minecraft:windswept_hills">>;
shattered_biome(3, 3) -> <<"minecraft:windswept_hills">>;
shattered_biome(3, 4) -> <<"minecraft:windswept_forest">>;
shattered_biome(3, 5) -> <<"minecraft:windswept_forest">>;
shattered_biome(_, _) -> none.

%%====================================================================
%% Loading & Persistence Helpers
%%====================================================================

get_table() ->
    case persistent_term:get(?PT_KEY, undefined) of
        undefined -> error(wg_biome_source_not_initialized);
        Table -> Table
    end.

resolve_dir(Key, Default, Opts) ->
    case maps:find(Key, Opts) of
        {ok, Val} when is_list(Val); is_binary(Val) -> Val;
        _ -> Default
    end.

validate_biome_params(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            try json:decode(Bin) of
                #{<<"preset">> := <<"minecraft:overworld">>} -> ok;
                Other -> throw({invalid_biome_config, {invalid_biome_params_json, Path, Other}})
            catch
                Class:Reason ->
                    throw({invalid_biome_config, {biome_params_decode_failed, Path, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_biome_config, {read_biome_params_failed, Path, Reason}})
    end.

load_biomes(Dir) ->
    case file:list_dir(Dir) of
        {ok, Files} ->
            JsonFiles = lists:sort([F || F <- Files, filename:extension(F) =:= ".json"]),
            {NameToId, NamesRev, TempsRev, CarversRev, FeaturesRev, PrecipRev, SpawnersRev, _NextId} =
                lists:foldl(
                    fun(File, {MapAcc, NameAcc, TempAcc, CarvAcc, FeatAcc, PrecAcc, SpawnAcc, Idx}) ->
                        FilePath = filename:join(Dir, File),
                        {Meta, Carvers, Features, Precip, Spawners} = load_biome_meta(FilePath),
                        Root = filename:rootname(File),
                        NameBin = binary:copy(unicode:characters_to_binary("minecraft:" ++ Root)),
                        {
                            MapAcc#{NameBin => Idx},
                            [NameBin | NameAcc],
                            [Meta | TempAcc],
                            [Carvers | CarvAcc],
                            [Features | FeatAcc],
                            [Precip | PrecAcc],
                            [Spawners | SpawnAcc],
                            Idx + 1
                        }
                    end,
                    {#{}, [], [], [], [], [], [], 0},
                    JsonFiles
                ),
            {
                NameToId,
                list_to_tuple(lists:reverse(NamesRev)),
                list_to_tuple(lists:reverse(TempsRev)),
                list_to_tuple(lists:reverse(CarversRev)),
                list_to_tuple(lists:reverse(FeaturesRev)),
                list_to_tuple(lists:reverse(PrecipRev)),
                list_to_tuple(lists:reverse(SpawnersRev))
            };
        {error, Reason} ->
            throw({invalid_biome_config, {read_biome_dir_failed, Dir, Reason}})
    end.

load_biome_meta(FilePath) ->
    case file:read_file(FilePath) of
        {ok, Bin} ->
            try json:decode(Bin) of
                #{<<"temperature">> := Temp} = Map when is_number(Temp) ->
                    Downfall = case maps:get(<<"downfall">>, Map, 0.5) of
                        D when is_number(D) -> float(D);
                        _ -> 0.5
                    end,
                    Mod = case maps:get(<<"temperature_modifier">>, Map, <<"none">>) of
                        <<"frozen">> -> frozen;
                        _ -> none
                    end,
                    Carvers = parse_biome_carvers(maps:get(<<"carvers">>, Map, [])),
                    Features = parse_biome_features(maps:get(<<"features">>, Map, [])),
                    Precip = maps:get(<<"has_precipitation">>, Map, true) =:= true,
                    Spawners = parse_biome_creature_spawners(maps:get(<<"spawners">>, Map, #{})),
                    {{float(Temp), Mod, Downfall}, Carvers, Features, Precip, Spawners};
                Other ->
                    throw({invalid_biome_config, {invalid_biome_json, FilePath, Other}})
            catch
                throw:{invalid_biome_config, _} = Err ->
                    throw(Err);
                Class:Reason ->
                    throw({invalid_biome_config, {biome_json_decode_failed, FilePath, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_biome_config, {read_biome_file_failed, FilePath, Reason}})
    end.

parse_biome_carvers(Bin) when is_binary(Bin) ->
    [binary:copy(Bin)];
parse_biome_carvers(List) when is_list(List) ->
    [binary:copy(B) || B <- List, is_binary(B)];
parse_biome_carvers(Map) when is_map(Map) ->
    Air = maps:get(<<"air">>, Map, []),
    Liquid = maps:get(<<"liquid">>, Map, []),
    parse_biome_carvers(Air) ++ parse_biome_carvers(Liquid);
parse_biome_carvers(_) ->
    [].

parse_biome_features(List) when is_list(List) ->
    Steps = [parse_feature_step(Step) || Step <- List],
    Padded = pad_feature_steps(Steps, 11),
    list_to_tuple(Padded);
parse_biome_features(_) ->
    list_to_tuple(lists:duplicate(11, [])).

parse_feature_step(List) when is_list(List) ->
    [binary:copy(B) || B <- List, is_binary(B)];
parse_feature_step(Bin) when is_binary(Bin) ->
    [binary:copy(Bin)];
parse_feature_step(_) ->
    [].

pad_feature_steps(Steps, TargetLen) when length(Steps) >= TargetLen ->
    lists:sublist(Steps, TargetLen);
pad_feature_steps(Steps, TargetLen) ->
    Steps ++ lists:duplicate(TargetLen - length(Steps), []).

parse_biome_creature_spawners(#{<<"creature">> := Creatures}) when is_list(Creatures) ->
    [
        #{
            type => binary:copy(maps:get(<<"type">>, C, <<"minecraft:sheep">>)),
            weight => maps:get(<<"weight">>, C, 1),
            min_count => maps:get(<<"minCount">>, C, 1),
            max_count => maps:get(<<"maxCount">>, C, 1)
        }
        || C <- Creatures, is_map(C), is_binary(maps:get(<<"type">>, C, undefined))
    ];
parse_biome_creature_spawners(_) ->
    [].

load_biome_tags(TagsDir, NameToId) ->
    case filelib:is_dir(TagsDir) of
        false ->
            #{};
        true ->
            Files = find_tag_json_files(TagsDir),
            RawMap = lists:foldl(
                fun(FilePath, Acc) ->
                    case parse_biome_tag_file(FilePath, TagsDir) of
                        {ok, TagName, Values} -> Acc#{TagName => Values};
                        error -> Acc
                    end
                end,
                #{},
                Files
            ),
            maps:fold(
                fun(TagName, _Values, Acc) ->
                    Acc#{TagName => resolve_biome_tag(TagName, RawMap, NameToId, #{})}
                end,
                #{},
                RawMap
            )
    end.

find_tag_json_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:flatmap(
                fun(Entry) ->
                    Path = filename:join(Dir, Entry),
                    case filelib:is_dir(Path) of
                        true -> find_tag_json_files(Path);
                        false ->
                            case filename:extension(Entry) of
                                ".json" -> [Path];
                                _ -> []
                            end
                    end
                end,
                lists:sort(Entries)
            );
        {error, _} ->
            []
    end.

parse_biome_tag_file(FilePath, BaseDir) ->
    Rel = rel_tag_path(FilePath, BaseDir),
    Root = filename:rootname(Rel),
    Norm = [case C of $\\ -> $/; _ -> C end || C <- Root],
    case unicode:characters_to_binary("minecraft:" ++ Norm) of
        TagName when is_binary(TagName) ->
            case file:read_file(FilePath) of
                {ok, Bin} ->
                    try json:decode(Bin) of
                        #{<<"values">> := Values} when is_list(Values) ->
                            Parsed = lists:filtermap(
                                fun
                                    (V) when is_binary(V) -> {true, binary:copy(V)};
                                    (#{<<"id">> := V}) when is_binary(V) -> {true, binary:copy(V)};
                                    (_) -> false
                                end,
                                Values
                            ),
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

rel_tag_path(Path, BaseDir) ->
    strip_tag_prefix(filename:split(BaseDir), filename:split(Path)).

strip_tag_prefix([H | T1], [H | T2]) ->
    strip_tag_prefix(T1, T2);
strip_tag_prefix(_, Rest) ->
    filename:join(Rest).

resolve_biome_tag(TagName, RawMap, NameToId, Visited) ->
    case maps:is_key(TagName, Visited) of
        true ->
            #{};
        false ->
            Visited1 = Visited#{TagName => true},
            Values = maps:get(TagName, RawMap, []),
            lists:foldl(
                fun(<<"#", RefTag/binary>>, Acc) ->
                       SubSet = resolve_biome_tag(RefTag, RawMap, NameToId, Visited1),
                       maps:merge(Acc, SubSet);
                   (BiomeBin, Acc) ->
                       case maps:find(BiomeBin, NameToId) of
                           {ok, Id} -> Acc#{Id => true};
                           error -> Acc
                       end
                end,
                #{},
                Values
            )
    end.
