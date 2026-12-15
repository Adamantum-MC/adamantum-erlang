-module(wg_structures).
-moduledoc """
Minecraft 26.2 structure registry, deterministic placement, jigsaw assembly,
and NBT structure template applicator (`structure_starts`, `structure_references`,
and piece placement during `features`).

Loads all 20 `structure_set`, 34 `structure`, 188 `template_pool`, and 40
`processor_list` JSONs into `persistent_term`, lazily caches decoded `.nbt`
structure templates in ETS (`wg_nbt_template_cache`), computes `random_spread`
and `concentric_rings` placements, scans radius 8 for `structure_references`,
and places clipped structure pieces into `wg_region` with `processor_list` rules
and `terrain_adaptation` foundations.
""".

-export([
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    structure_sets/0,
    structures/0,
    template_pools/0,
    processor_lists/0,
    load_nbt_template/1,
    compute_structure_starts/3,
    cached_structure_starts/3,
    concentric_ring_positions/4,
    random_spread_chunk/5,
    boxes_intersect/2,
    run_structure_starts/2,
    run_structure_references/3,
    place_chunk_structures/4
]).

-define(PT_KEY, {wg_structures, registry}).
-define(NBT_CACHE_ETS, wg_nbt_template_cache).
-define(STARTS_CACHE_ETS, wg_structures_cache).
-define(DEFAULT_STRUCTURE_SET_DIR, "registry/worldgen/structure_set").
-define(DEFAULT_STRUCTURE_DIR, "registry/worldgen/structure").
-define(DEFAULT_TEMPLATE_POOL_DIR, "registry/worldgen/template_pool").
-define(DEFAULT_PROCESSOR_LIST_DIR, "registry/worldgen/processor_list").
-define(DEFAULT_NBT_DIR, "registry/structure").
-define(REF_RADIUS, 8).

%%====================================================================
%% Lifecycle & Registry API
%%====================================================================

-doc "Initialize structure registries from default asset directories.".
-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-doc """
Initialize structure registries with optional directory overrides:
`#{structure_set_dir, structure_dir, template_pool_dir, processor_list_dir, nbt_dir}`.
""".
-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    SetDir = resolve_dir(structure_set_dir, ?DEFAULT_STRUCTURE_SET_DIR, Opts),
    StrDir = resolve_dir(structure_dir, ?DEFAULT_STRUCTURE_DIR, Opts),
    PoolDir = resolve_dir(template_pool_dir, ?DEFAULT_TEMPLATE_POOL_DIR, Opts),
    ProcDir = resolve_dir(processor_list_dir, ?DEFAULT_PROCESSOR_LIST_DIR, Opts),
    NbtDir = resolve_dir(nbt_dir, ?DEFAULT_NBT_DIR, Opts),
    ensure_nbt_cache_ets(),
    ensure_starts_cache_ets(),
    case persistent_term:get(?PT_KEY, undefined) of
        #{
            set_dir := SetDir,
            str_dir := StrDir,
            pool_dir := PoolDir,
            proc_dir := ProcDir,
            nbt_dir := NbtDir
        } ->
            ok;
        _ ->
            try
                Sets = load_json_dir(SetDir),
                Strs = load_json_dir(StrDir),
                Pools = load_json_dir(PoolDir),
                Procs = load_json_dir(ProcDir),
                persistent_term:put(?PT_KEY, #{
                    set_dir => SetDir,
                    str_dir => StrDir,
                    pool_dir => PoolDir,
                    proc_dir => ProcDir,
                    nbt_dir => NbtDir,
                    structure_sets => Sets,
                    structures => Strs,
                    template_pools => Pools,
                    processor_lists => Procs
                }),
                ok
            catch
                throw:{invalid_structure_config, Reason} ->
                    {error, Reason}
            end
    end.

-doc "Return `true` when `wg_structures` has been initialized.".
-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-doc "Ensure `wg_structures` is initialized, loading defaults if needed.".
-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-doc "Return all loaded `structure_set` definitions keyed by identifier.".
-spec structure_sets() -> #{binary() => map()}.
structure_sets() ->
    ensure_initialized(),
    #{structure_sets := Map} = persistent_term:get(?PT_KEY),
    Map.

-doc "Return all loaded `structure` definitions keyed by identifier.".
-spec structures() -> #{binary() => map()}.
structures() ->
    ensure_initialized(),
    #{structures := Map} = persistent_term:get(?PT_KEY),
    Map.

-doc "Return all loaded `template_pool` definitions keyed by identifier.".
-spec template_pools() -> #{binary() => map()}.
template_pools() ->
    ensure_initialized(),
    #{template_pools := Map} = persistent_term:get(?PT_KEY),
    Map.

-doc "Return all loaded `processor_list` definitions keyed by identifier.".
-spec processor_lists() -> #{binary() => map()}.
processor_lists() ->
    ensure_initialized(),
    #{processor_lists := Map} = persistent_term:get(?PT_KEY),
    Map.

%%====================================================================
%% Stage API
%%====================================================================

-doc "Execute the `structure_starts` stage on a `#proto_chunk{}`.".
-spec run_structure_starts(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
run_structure_starts(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = structure_starts};
run_structure_starts(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{} = SeedConfig
) ->
    Starts = cached_structure_starts(SeedConfig, ChunkX, ChunkZ),
    ProtoChunk#worldgen_records:proto_chunk{
        status = structure_starts,
        structure_starts = Starts
    }.

-doc """
Execute the `structure_references` stage on a `#proto_chunk{}` using a map of
neighbor `#proto_chunk{}`s (or cached neighbor starts when absent). Scans radius
`8` (`17x17` chunks).
""".
-spec run_structure_references(
    #worldgen_records:proto_chunk{},
    #worldgen_records:wg_seed_config{},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}}
) -> #worldgen_records:proto_chunk{}.
run_structure_references(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined},
    _NeighborMap
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = structure_references};
run_structure_references(
    #worldgen_records:proto_chunk{x = ChunkX, z = ChunkZ} = ProtoChunk,
    #worldgen_records:wg_seed_config{} = SeedConfig,
    NeighborMap
) ->
    ensure_initialized(),
    BaseX = ChunkX * 16,
    BaseZ = ChunkZ * 16,
    ChunkBox = {BaseX, SeedConfig#worldgen_records:wg_seed_config.min_y, BaseZ,
                BaseX + 15, SeedConfig#worldgen_records:wg_seed_config.min_y + SeedConfig#worldgen_records:wg_seed_config.height - 1, BaseZ + 15},
    Refs = lists:foldl(
        fun({NX, NZ}, Acc) ->
            Starts = case maps:find({NX, NZ}, NeighborMap) of
                {ok, #worldgen_records:proto_chunk{structure_starts = S}} -> S;
                error -> cached_structure_starts(SeedConfig, NX, NZ)
            end,
            maps:fold(
                fun(StrName, #worldgen_records:wg_structure_start{bounding_box = SBox} = Start, RefAcc) ->
                    case boxes_intersect(ChunkBox, SBox) of
                        true ->
                            Existing = maps:get(StrName, RefAcc, []),
                            RefAcc#{StrName => [Start | Existing]};
                        false ->
                            RefAcc
                    end
                end,
                Acc,
                Starts
            )
        end,
        #{},
        [
            {ChunkX + DX, ChunkZ + DZ}
            || DX <- lists:seq(-?REF_RADIUS, ?REF_RADIUS),
               DZ <- lists:seq(-?REF_RADIUS, ?REF_RADIUS)
        ]
    ),
    ProtoChunk#worldgen_records:proto_chunk{
        status = structure_references,
        structure_references = Refs
    }.

-doc """
Return cached `#wg_structure_start{}` records originating in `{ChunkX, ChunkZ}`
from ETS (`wg_structures_cache`), computing and caching on miss.
""".
-spec cached_structure_starts(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    #{binary() => #worldgen_records:wg_structure_start{}}.
cached_structure_starts(#worldgen_records:wg_seed_config{noise_router = undefined}, _CX, _CZ) ->
    #{};
cached_structure_starts(
    #worldgen_records:wg_seed_config{seed = Seed, dimension = Dim} = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    ensure_starts_cache_ets(),
    Key = {starts, Seed, Dim, ChunkX, ChunkZ},
    case ets:lookup(?STARTS_CACHE_ETS, Key) of
        [{Key, Starts}] ->
            Starts;
        [] ->
            Starts = compute_structure_starts(SeedConfig, ChunkX, ChunkZ),
            ets:insert(?STARTS_CACHE_ETS, {Key, Starts}),
            Starts
    end.

-doc """
Compute all `#wg_structure_start{}` records originating in `{ChunkX, ChunkZ}`
deterministically from `#wg_seed_config{}`.
""".
-spec compute_structure_starts(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    #{binary() => #worldgen_records:wg_structure_start{}}.
compute_structure_starts(#worldgen_records:wg_seed_config{noise_router = undefined}, _CX, _CZ) ->
    #{};
compute_structure_starts(
    #worldgen_records:wg_seed_config{seed = Seed, dimension = Dim} = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    ensure_initialized(),
    wg_blocks:ensure_initialized(),
    wg_biome_source:ensure_initialized(),
    #{structure_sets := Sets, structures := Strs} = persistent_term:get(?PT_KEY),
    maps:fold(
        fun(SetName, SetDef, Acc) ->
            case matches_placement(SetName, SetDef, Seed, ChunkX, ChunkZ, SeedConfig) of
                false ->
                    Acc;
                true ->
                    StrList = maps:get(<<"structures">>, SetDef, []),
                    case select_structure_from_set(StrList, Seed, ChunkX, ChunkZ, Strs, SeedConfig) of
                        none ->
                            Acc;
                        {ok, StrName, StrDef} ->
                            case is_overworld_structure(Dim, StrDef) of
                                false ->
                                    Acc;
                                true ->
                                    Start = build_structure_start(StrName, StrDef, ChunkX, ChunkZ, SeedConfig),
                                    Acc#{StrName => Start}
                            end
                    end
            end
        end,
        #{},
        Sets
    ).

-doc """
Place all structure pieces intersecting the center chunk of `Region` into
`Region`, applying rotation, `processor_list` rules, and `terrain_adaptation`.
""".
-spec place_chunk_structures(
    {integer(), integer()},
    wg_region:region(),
    #worldgen_records:proto_chunk{},
    #worldgen_records:wg_seed_config{}
) -> wg_region:region().
place_chunk_structures(
    {CenterX, CenterZ},
    Reg0,
    #worldgen_records:proto_chunk{structure_starts = Starts, structure_references = Refs},
    _SeedConfig
) ->
    AllStarts = collect_unique_starts(Starts, Refs),
    BaseX = CenterX * 16,
    BaseZ = CenterZ * 16,
    ChunkMinX = BaseX,
    ChunkMaxX = BaseX + 15,
    ChunkMinZ = BaseZ,
    ChunkMaxZ = BaseZ + 15,
    lists:foldl(
        fun(#worldgen_records:wg_structure_start{terrain_adaptation = Adapt, pieces = Pieces}, RegAcc) ->
            lists:foldl(
                fun(#worldgen_records:wg_structure_piece{
                        bounding_box = {PMinX, PMinY, PMinZ, PMaxX, PMaxY, PMaxZ}
                    } = Piece, RIn) ->
                    case PMaxX >= ChunkMinX andalso PMinX =< ChunkMaxX andalso
                         PMaxZ >= ChunkMinZ andalso PMinZ =< ChunkMaxZ of
                        false ->
                            RIn;
                        true ->
                            Clip = {
                                max(ChunkMinX, PMinX),
                                max(wg_region:min_y(RIn) + 1, PMinY),
                                max(ChunkMinZ, PMinZ),
                                min(ChunkMaxX, PMaxX),
                                min(wg_region:max_y(RIn) - 1, PMaxY),
                                min(ChunkMaxZ, PMaxZ)
                            },
                            R1 = place_single_piece(Piece, Clip, RIn),
                            apply_terrain_adaptation(Adapt, Clip, R1)
                    end
                end,
                RegAcc,
                Pieces
            )
        end,
        Reg0,
        AllStarts
    ).

%%====================================================================
%% Placement Rules (`random_spread` & `concentric_rings`)
%%====================================================================

matches_placement(
    _SetName,
    #{<<"placement">> := #{<<"type">> := <<"minecraft:random_spread">>} = P},
    Seed, ChunkX, ChunkZ, _SeedConfig
) ->
    Spacing = maps:get(<<"spacing">>, P, 32),
    Separation = maps:get(<<"separation">>, P, 8),
    Salt = maps:get(<<"salt">>, P, 0),
    SpreadType = maps:get(<<"spread_type">>, P, <<"linear">>),
    Freq = float(maps:get(<<"frequency">>, P, 1.0)),
    {TargetCX, TargetCZ} = random_spread_chunk(Seed, Salt, Spacing, Separation, {ChunkX, ChunkZ}, SpreadType),
    case TargetCX =:= ChunkX andalso TargetCZ =:= ChunkZ of
        false ->
            false;
        true when Freq >= 1.0 ->
            check_exclusion_zone(P, Seed, ChunkX, ChunkZ);
        true ->
            Rng = wg_random:legacy_from_seed((ChunkX * 341873128712) bxor (ChunkZ * 132897987541) bxor Seed bxor Salt),
            {Roll, _} = wg_random:next_float(Rng),
            (Roll < Freq) andalso check_exclusion_zone(P, Seed, ChunkX, ChunkZ)
    end;
matches_placement(
    _SetName,
    #{<<"placement">> := #{<<"type">> := <<"minecraft:concentric_rings">>} = P},
    Seed, ChunkX, ChunkZ, _SeedConfig
) ->
    Count = maps:get(<<"count">>, P, 128),
    Distance = maps:get(<<"distance">>, P, 32),
    Spread = maps:get(<<"spread">>, P, 3),
    Rings = concentric_ring_positions(Seed, Count, Distance, Spread),
    lists:member({ChunkX, ChunkZ}, Rings);
matches_placement(_, _, _, _, _, _) ->
    false.

check_exclusion_zone(#{<<"exclusion_zone">> := #{<<"chunk_count">> := Radius, <<"other_set">> := OtherSetName}}, Seed, ChunkX, ChunkZ) ->
    Sets = structure_sets(),
    case maps:find(OtherSetName, Sets) of
        {ok, #{<<"placement">> := #{<<"type">> := <<"minecraft:random_spread">>} = OP}} ->
            OSpacing = maps:get(<<"spacing">>, OP, 32),
            OSep = maps:get(<<"separation">>, OP, 8),
            OSalt = maps:get(<<"salt">>, OP, 0),
            OSpread = maps:get(<<"spread_type">>, OP, <<"linear">>),
            CheckChunks = [
                {ChunkX + DX, ChunkZ + DZ}
                || DX <- lists:seq(-Radius, Radius),
                   DZ <- lists:seq(-Radius, Radius)
            ],
            not lists:any(
                fun({CX, CZ}) ->
                    {TCX, TCZ} = random_spread_chunk(Seed, OSalt, OSpacing, OSep, {CX, CZ}, OSpread),
                    TCX =:= CX andalso TCZ =:= CZ
                end,
                CheckChunks
            );
        _ ->
            true
    end;
check_exclusion_zone(_, _Seed, _CX, _CZ) ->
    true.

-doc "Compute the unique candidate chunk inside the `random_spread` grid cell containing `{ChunkX, ChunkZ}`.".
-spec random_spread_chunk(integer(), integer(), pos_integer(), non_neg_integer(), {integer(), integer()}) ->
    {integer(), integer()}.
random_spread_chunk(Seed, Salt, Spacing, Separation, Coords) ->
    random_spread_chunk(Seed, Salt, Spacing, Separation, Coords, <<"linear">>).

random_spread_chunk(Seed, Salt, Spacing, Separation, {ChunkX, ChunkZ}, SpreadType) ->
    RegX = floor_div(ChunkX, Spacing),
    RegZ = floor_div(ChunkZ, Spacing),
    RngSeed = (RegX * 341873128712) + (RegZ * 132897987541) + Seed + Salt,
    Rng0 = wg_random:legacy_from_seed(RngSeed),
    Bound = max(1, Spacing - Separation),
    {OX, Rng1} = spread_offset(SpreadType, Bound, Rng0),
    {OZ, _Rng2} = spread_offset(SpreadType, Bound, Rng1),
    {RegX * Spacing + OX, RegZ * Spacing + OZ}.

spread_offset(<<"triangular">>, Bound, Rng0) ->
    {A, Rng1} = wg_random:next_int(Bound, Rng0),
    {B, Rng2} = wg_random:next_int(Bound, Rng1),
    {(A + B) bsr 1, Rng2};
spread_offset(_, Bound, Rng0) ->
    wg_random:next_int(Bound, Rng0).

-doc "Deterministically compute `Count` concentric-ring stronghold chunk coordinates from `Seed` (cached in ETS).".
-spec concentric_ring_positions(integer(), pos_integer(), pos_integer(), pos_integer()) ->
    [{integer(), integer()}].
concentric_ring_positions(Seed, Count, Distance, Spread) ->
    ensure_starts_cache_ets(),
    Key = {rings, Seed, Count, Distance, Spread},
    case ets:lookup(?STARTS_CACHE_ETS, Key) of
        [{Key, Cached}] ->
            Cached;
        [] ->
            Rng0 = wg_random:legacy_from_seed(Seed),
            {Angle0, Rng1} = wg_random:next_double(Rng0),
            StartAngle = Angle0 * math:pi() * 2.0,
            Rings = ring_loop(0, Count, 0, Spread, 0, StartAngle, float(Distance), Rng1, []),
            ets:insert(?STARTS_CACHE_ETS, {Key, Rings}),
            Rings
    end.

ring_loop(I, Count, _InRing, _RingSize, _RingIdx, _Angle, _Dist, _Rng, Acc) when I >= Count ->
    lists:reverse(Acc);
ring_loop(I, Count, InRing, RingSize, RingIdx, Angle, Dist, Rng0, Acc) ->
    BaseDist = 4.0 * Dist + Dist * float(RingIdx) * 6.0,
    {JitterD, Rng1} = wg_random:next_double(Rng0),
    RadiusChunks = BaseDist + (JitterD - 0.5) * (Dist * 2.5),
    CX = round(math:cos(Angle) * RadiusChunks),
    CZ = round(math:sin(Angle) * RadiusChunks),
    NextInRing = InRing + 1,
    StepAngle = (math:pi() * 2.0) / float(max(1, RingSize)),
    {NextRingIdx, NextRingSize, NextInRing1, NextAngle, RngFinal} = case NextInRing >= RingSize of
        true ->
            NRIdx = RingIdx + 1,
            NSize0 = RingSize + 2 * RingSize div max(1, NRIdx + 1),
            NSize = min(NSize0, max(1, Count - I - 1)),
            {NRand, R2} = wg_random:next_double(Rng1),
            {NRIdx, NSize, 0, Angle + StepAngle + NRand * math:pi() * 2.0, R2};
        false ->
            {RingIdx, RingSize, NextInRing, Angle + StepAngle, Rng1}
    end,
    ring_loop(I + 1, Count, NextInRing1, NextRingSize, NextRingIdx, NextAngle, Dist, RngFinal, [{CX, CZ} | Acc]).

floor_div(A, B) when A >= 0 -> A div B;
floor_div(A, B) -> -(((-A) + B - 1) div B).

select_structure_from_set([], _Seed, _CX, _CZ, _Strs, _SeedConfig) ->
    none;
select_structure_from_set(Entries, Seed, ChunkX, ChunkZ, Strs, #worldgen_records:wg_seed_config{noise_router = Router}) ->
    CenterX = ChunkX * 16 + 8,
    CenterZ = ChunkZ * 16 + 8,
    SurfaceBiome = wg_biome_source:sample_biome_at(Router, CenterX, 64, CenterZ),
    UnderBiome = wg_biome_source:sample_biome_at(Router, CenterX, 0, CenterZ),
    Matching = lists:filtermap(
        fun(#{<<"structure">> := StrName} = Entry) ->
            case maps:find(StrName, Strs) of
                error -> false;
                {ok, StrDef} ->
                    BiomeTag = maps:get(<<"biomes">>, StrDef, <<>>),
                    Step = maps:get(<<"step">>, StrDef, <<"surface_structures">>),
                    CheckBiome = case Step of
                        <<"underground_structures">> -> UnderBiome;
                        <<"strongholds">> -> UnderBiome;
                        _ -> SurfaceBiome
                    end,
                    case wg_biome_source:biome_in_tag(CheckBiome, BiomeTag) of
                        true -> {true, {StrName, StrDef, maps:get(<<"weight">>, Entry, 1)}};
                        false -> false
                    end
            end
        end,
        Entries
    ),
    case Matching of
        [] ->
            none;
        _ ->
            TotalW = lists:sum([W || {_, _, W} <- Matching]),
            Rng0 = wg_random:legacy_from_seed(Seed bxor (ChunkX * 73856093) bxor (ChunkZ * 19349663)),
            {Pick, _} = wg_random:next_int(max(1, TotalW), Rng0),
            {Name, Def, _} = pick_weighted_str(Matching, Pick),
            {ok, Name, Def}
    end.

pick_weighted_str([{Name, Def, W} | Rest], Rem) ->
    if
        Rem < W orelse Rest =:= [] -> {Name, Def, W};
        true -> pick_weighted_str(Rest, Rem - W)
    end.

is_overworld_structure(overworld, #{<<"biomes">> := Biomes}) ->
    case Biomes of
        <<"#minecraft:has_structure/nether", _/binary>> -> false;
        <<"#minecraft:has_structure/bastion", _/binary>> -> false;
        <<"#minecraft:has_structure/end_city", _/binary>> -> false;
        _ -> true
    end;
is_overworld_structure(_, _) ->
    true.

%%====================================================================
%% Structure Start Assembly (Jigsaw & Classic Overworld Structures)
%%====================================================================

build_structure_start(
    StrName,
    #{<<"type">> := <<"minecraft:jigsaw">>} = StrDef,
    ChunkX, ChunkZ,
    #worldgen_records:wg_seed_config{seed = Seed, sea_level = SeaLevel, noise_router = Router}
) ->
    CenterX = ChunkX * 16 + 8,
    CenterZ = ChunkZ * 16 + 8,
    StartPool = maps:get(<<"start_pool">>, StrDef),
    MaxDepth = min(6, maps:get(<<"size">>, StrDef, 3)),
    MaxDist = maps:get(<<"max_distance_from_center">>, StrDef, 64),
    StartY = resolve_start_y(StrDef, CenterX, CenterZ, SeaLevel, Router),
    Adapt = parse_terrain_adaptation(maps:get(<<"terrain_adaptation">>, StrDef, <<"none">>)),
    Rng0 = wg_random:legacy_from_seed(Seed bxor (ChunkX * 918723) bxor (ChunkZ * 481729)),
    Pieces = assemble_jigsaw(StartPool, {CenterX, StartY, CenterZ}, MaxDepth, MaxDist, Rng0),
    BBox = union_piece_boxes(Pieces, {CenterX - 4, StartY, CenterZ - 4, CenterX + 4, StartY + 6, CenterZ + 4}),
    #worldgen_records:wg_structure_start{
        structure = StrName,
        structure_type = <<"minecraft:jigsaw">>,
        chunk_x = ChunkX,
        chunk_z = ChunkZ,
        bounding_box = BBox,
        terrain_adaptation = Adapt,
        pieces = Pieces
    };
build_structure_start(
    StrName,
    #{<<"type">> := StrType} = StrDef,
    ChunkX, ChunkZ,
    #worldgen_records:wg_seed_config{seed = Seed, sea_level = SeaLevel, noise_router = Router}
) ->
    CenterX = ChunkX * 16 + 8,
    CenterZ = ChunkZ * 16 + 8,
    SurfaceY = estimate_surface_y(Router, CenterX, CenterZ, SeaLevel),
    Rng0 = wg_random:legacy_from_seed(Seed bxor (ChunkX * 524287) bxor (ChunkZ * 131071)),
    {RotIdx, Rng1} = wg_random:next_int(4, Rng0),
    Rot = RotIdx * 90,
    Pieces = build_classic_pieces(StrType, StrDef, CenterX, SurfaceY, CenterZ, Rot, Rng1),
    BBox = union_piece_boxes(Pieces, {CenterX - 4, SurfaceY, CenterZ - 4, CenterX + 4, SurfaceY + 6, CenterZ + 4}),
    Adapt = parse_terrain_adaptation(maps:get(<<"terrain_adaptation">>, StrDef, <<"none">>)),
    #worldgen_records:wg_structure_start{
        structure = StrName,
        structure_type = StrType,
        chunk_x = ChunkX,
        chunk_z = ChunkZ,
        bounding_box = BBox,
        terrain_adaptation = Adapt,
        pieces = Pieces
    }.

resolve_start_y(#{<<"project_start_to_heightmap">> := _}, X, Z, SeaLevel, Router) ->
    estimate_surface_y(Router, X, Z, SeaLevel);
resolve_start_y(#{<<"start_height">> := #{<<"absolute">> := Y}}, _X, _Z, _SeaLevel, _Router) ->
    Y;
resolve_start_y(#{<<"start_height">> := #{<<"type">> := <<"minecraft:uniform">>, <<"min_inclusive">> := #{<<"absolute">> := MinY}}}, _X, _Z, _SeaLevel, _Router) ->
    MinY;
resolve_start_y(_, X, Z, SeaLevel, Router) ->
    estimate_surface_y(Router, X, Z, SeaLevel).

estimate_surface_y(undefined, _X, _Z, SeaLevel) ->
    SeaLevel;
estimate_surface_y(#worldgen_records:wg_noise_router{preliminary_surface_level = PrelimAst}, X, Z, SeaLevel) ->
    try
        {Val, _} = wg_density:eval(PrelimAst, X, 0, Z, wg_density:new_cache()),
        max(SeaLevel - 20, round(Val))
    catch
        _:_ -> SeaLevel
    end.

parse_terrain_adaptation(<<"beard_thin">>) -> beard_thin;
parse_terrain_adaptation(<<"beard_box">>) -> beard_box;
parse_terrain_adaptation(<<"bury">>) -> bury;
parse_terrain_adaptation(<<"encapsulate">>) -> encapsulate;
parse_terrain_adaptation(_) -> none.

assemble_jigsaw(PoolName, {OX, OY, OZ}, MaxDepth, MaxDist, Rng0) ->
    case pick_pool_element(PoolName, Rng0) of
        none ->
            [];
        {{Loc, Procs, Proj}, Rng1} ->
            case load_nbt_template(Loc) of
                {error, _} ->
                    [];
                {ok, Tpl} ->
                    {RotIdx, Rng2} = wg_random:next_int(4, Rng1),
                    Rot = RotIdx * 90,
                    StartPiece = make_piece(Loc, {OX, OY, OZ}, Rot, Tpl, Procs, Proj),
                    Jigsaws = maps:get(jigsaws, Tpl, []),
                    Queue = [{StartPiece, Jigsaws, 0}],
                    bfs_jigsaw(Queue, [StartPiece], [StartPiece#worldgen_records:wg_structure_piece.bounding_box], {OX, OY, OZ}, MaxDepth, MaxDist, Rng2)
            end
    end.

bfs_jigsaw([], PiecesAcc, _BoxesAcc, _Anchor, _MaxDepth, _MaxDist, _Rng) ->
    lists:reverse(PiecesAcc);
bfs_jigsaw([{_Piece, _Jigsaws, Depth} | Rest], PiecesAcc, BoxesAcc, Anchor, MaxDepth, MaxDist, Rng)
  when Depth >= MaxDepth ->
    bfs_jigsaw(Rest, PiecesAcc, BoxesAcc, Anchor, MaxDepth, MaxDist, Rng);
bfs_jigsaw([{ParentPiece, Jigsaws, Depth} | Rest], PiecesAcc, BoxesAcc, Anchor, MaxDepth, MaxDist, Rng0) ->
    {QueueNew, PiecesNew, BoxesNew, RngNext} = lists:foldl(
        fun(ParentJigsaw, {QAcc, PAcc, BAcc, RIn}) ->
            case try_connect_jigsaw(ParentPiece, ParentJigsaw, BAcc, Anchor, Depth, MaxDepth, MaxDist, RIn) of
                {ok, ChildPiece, ChildJigsaws, ROut} ->
                    {[{ChildPiece, ChildJigsaws, Depth + 1} | QAcc],
                     [ChildPiece | PAcc],
                     [ChildPiece#worldgen_records:wg_structure_piece.bounding_box | BAcc],
                     ROut};
                {none, ROut} ->
                    {QAcc, PAcc, BAcc, ROut}
            end
        end,
        {[], PiecesAcc, BoxesAcc, Rng0},
        Jigsaws
    ),
    bfs_jigsaw(Rest ++ lists:reverse(QueueNew), PiecesNew, BoxesNew, Anchor, MaxDepth, MaxDist, RngNext).

try_connect_jigsaw(
    #worldgen_records:wg_structure_piece{origin = ParentOrigin, rotation = ParentRot},
    #{pos := JLocalPos, facing := JLocalFacing, pool := PoolName, target := TargetName},
    ExistingBoxes,
    {AX, _AY, AZ},
    Depth,
    MaxDepth,
    MaxDist,
    Rng0
) ->
    Pools = template_pools(),
    EffectivePool = case Depth + 1 >= MaxDepth of
        true ->
            case maps:find(PoolName, Pools) of
                {ok, #{<<"fallback">> := Fallback}} when is_binary(Fallback), Fallback =/= <<"minecraft:empty">> ->
                    Fallback;
                _ ->
                    PoolName
            end;
        false ->
            PoolName
    end,
    case pick_pool_element(EffectivePool, Rng0) of
        none ->
            {none, Rng0};
        {{Loc, Procs, Proj}, Rng1} ->
            case load_nbt_template(Loc) of
                {error, _} ->
                    {none, Rng1};
                {ok, ChildTpl} ->
                    ParentJWorld = add_pos(ParentOrigin, rotate_pos(JLocalPos, ParentRot, {0, 0, 0})),
                    ParentWorldFacing = rotate_facing(JLocalFacing, ParentRot),
                    NeededChildFacing = opposite_facing(ParentWorldFacing),
                    Matching = [
                        CJ || #{name := CName} = CJ <- maps:get(jigsaws, ChildTpl, []),
                              CName =:= TargetName orelse TargetName =:= <<"minecraft:empty">>
                    ],
                    case Matching of
                        [] ->
                            {none, Rng1};
                        [ChildJigsaw | _] ->
                            ChildLocalFacing = maps:get(facing, ChildJigsaw, <<"north">>),
                            ChildRot = rotation_to_align(ChildLocalFacing, NeededChildFacing),
                            ChildJRot = rotate_pos(maps:get(pos, ChildJigsaw), ChildRot, maps:get(size, ChildTpl)),
                            TargetPos = step_pos(ParentJWorld, ParentWorldFacing),
                            ChildOrigin = sub_pos(TargetPos, ChildJRot),
                            ChildPiece = make_piece(Loc, ChildOrigin, ChildRot, ChildTpl, Procs, Proj),
                            ChildBox = ChildPiece#worldgen_records:wg_structure_piece.bounding_box,
                            {CX0, _, CZ0, CX1, _, CZ1} = ChildBox,
                            WithinDist =
                                abs(((CX0 + CX1) bsr 1) - AX) =< MaxDist andalso
                                abs(((CZ0 + CZ1) bsr 1) - AZ) =< MaxDist,
                            Collides = lists:any(fun(B) -> boxes_intersect(ChildBox, B) end, ExistingBoxes),
                            case WithinDist andalso not Collides of
                                true ->
                                    RemainingJigsaws = [CJ || CJ <- maps:get(jigsaws, ChildTpl, []), CJ =/= ChildJigsaw],
                                    {ok, ChildPiece, RemainingJigsaws, Rng1};
                                false ->
                                    {none, Rng1}
                            end
                    end
            end
    end.

make_piece(Loc, {OX, OY, OZ} = Origin, Rot, #{size := {SX, SY, SZ}}, Procs, Proj) ->
    {RSX, RSZ} = case Rot of
        90 -> {SZ, SX};
        270 -> {SZ, SX};
        _ -> {SX, SZ}
    end,
    Box = {OX, OY, OZ, OX + max(0, RSX - 1), OY + max(0, SY - 1), OZ + max(0, RSZ - 1)},
    #worldgen_records:wg_structure_piece{
        template = Loc,
        origin = Origin,
        rotation = Rot,
        bounding_box = Box,
        processors = Procs,
        projection = Proj
    }.

pick_pool_element(PoolName, Rng0) ->
    Pools = template_pools(),
    case maps:find(PoolName, Pools) of
        {ok, #{<<"elements">> := Elements}} when Elements =/= [] ->
            Total = lists:sum([maps:get(<<"weight">>, E, 1) || E <- Elements]),
            if
                Total =< 0 -> none;
                true ->
                    {Pick, Rng1} = wg_random:next_int(Total, Rng0),
                    El = pick_weighted_pool_el(Elements, Pick),
                    ElemMap = maps:get(<<"element">>, El, #{}),
                    case maps:get(<<"location">>, ElemMap, undefined) of
                        Loc when is_binary(Loc) ->
                            Procs = maps:get(<<"processors">>, ElemMap, []),
                            Proj = case maps:get(<<"projection">>, ElemMap, <<"rigid">>) of
                                <<"terrain_matching">> -> terrain_matching;
                                _ -> rigid
                            end,
                            {{Loc, Procs, Proj}, Rng1};
                        _ ->
                            none
                    end
            end;
        _ ->
            none
    end.

pick_weighted_pool_el([#{<<"weight">> := W} = E | Rest], Rem) ->
    if
        Rem < W orelse Rest =:= [] -> E;
        true -> pick_weighted_pool_el(Rest, Rem - W)
    end;
pick_weighted_pool_el([E | _], _Rem) ->
    E.

build_classic_pieces(<<"minecraft:igloo">>, _StrDef, X, Y, Z, Rot, _Rng) ->
    Loc = <<"minecraft:igloo/top">>,
    case load_nbt_template(Loc) of
        {ok, Tpl} -> [make_piece(Loc, {X, Y, Z}, Rot, Tpl, [], rigid)];
        {error, _} -> []
    end;
build_classic_pieces(<<"minecraft:ruined_portal">>, _StrDef, X, Y, Z, Rot, _Rng) ->
    Loc = <<"minecraft:ruined_portal/portal_1">>,
    case load_nbt_template(Loc) of
        {ok, Tpl} -> [make_piece(Loc, {X, Y, Z}, Rot, Tpl, [], rigid)];
        {error, _} -> []
    end;
build_classic_pieces(<<"minecraft:shipwreck">>, _StrDef, X, Y, Z, Rot, _Rng) ->
    Loc = <<"minecraft:shipwreck/rightsideup_full">>,
    case load_nbt_template(Loc) of
        {ok, Tpl} -> [make_piece(Loc, {X, Y, Z}, Rot, Tpl, [], rigid)];
        {error, _} -> []
    end;
build_classic_pieces(<<"minecraft:ocean_ruin">>, _StrDef, X, Y, Z, Rot, _Rng) ->
    Loc = <<"minecraft:underwater_ruin/warm_1">>,
    case load_nbt_template(Loc) of
        {ok, Tpl} -> [make_piece(Loc, {X, Y, Z}, Rot, Tpl, [], rigid)];
        {error, _} -> []
    end;
build_classic_pieces(StrType, _StrDef, X, Y, Z, _Rot, _Rng) ->
    %% Procedural bounding box + piece descriptor for desert_pyramid, jungle_temple,
    %% swamp_hut, mineshaft, stronghold, ocean_monument, woodland_mansion, buried_treasure
    {Box, Tag} = case StrType of
        <<"minecraft:desert_pyramid">> -> {{X - 10, Y - 2, Z - 10, X + 10, Y + 12, Z + 10}, <<"procedural:desert_pyramid">>};
        <<"minecraft:jungle_temple">> -> {{X - 6, Y - 2, Z - 7, X + 6, Y + 9, Z + 7}, <<"procedural:jungle_temple">>};
        <<"minecraft:swamp_hut">> -> {{X - 3, Y, Z - 4, X + 3, Y + 5, Z + 4}, <<"procedural:swamp_hut">>};
        <<"minecraft:buried_treasure">> -> {{X, Y - 4, Z, X, Y - 4, Z}, <<"procedural:buried_treasure">>};
        <<"minecraft:stronghold">> -> {{X - 8, 20, Z - 8, X + 8, 32, Z + 8}, <<"procedural:stronghold">>};
        <<"minecraft:mineshaft">> -> {{X - 6, 16, Z - 6, X + 6, 22, Z + 6}, <<"procedural:mineshaft">>};
        _ -> {{X - 8, Y, Z - 8, X + 8, Y + 10, Z + 8}, <<"procedural:monument">>}
    end,
    [#worldgen_records:wg_structure_piece{
        template = Tag,
        origin = {X, Y, Z},
        rotation = 0,
        bounding_box = Box,
        processors = [],
        projection = rigid
    }].

%%====================================================================
%% Piece Placement & Processors
%%====================================================================

place_single_piece(
    #worldgen_records:wg_structure_piece{
        template = <<"procedural:", Kind/binary>>,
        origin = {OX, OY, OZ}
    },
    {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ},
    Reg0
) ->
    place_procedural_piece(Kind, {OX, OY, OZ}, {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ}, Reg0);
place_single_piece(
    #worldgen_records:wg_structure_piece{
        template = Loc,
        origin = Origin,
        rotation = Rot,
        processors = Procs
    },
    {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ},
    Reg0
) ->
    case load_nbt_template(Loc) of
        {error, _} ->
            Reg0;
        {ok, #{size := Size, blocks := Blocks}} ->
            ProcRules = resolve_processors(Procs),
            lists:foldl(
                fun({LX, LY, LZ, StateId, IsJigsaw, FinalStateId}, RegAcc) ->
                    {RX, RY, RZ} = rotate_pos({LX, LY, LZ}, Rot, Size),
                    {WX, WY, WZ} = add_pos(Origin, {RX, RY, RZ}),
                    if
                        WX < CMinX; WX > CMaxX; WY < CMinY; WY > CMaxY; WZ < CMinZ; WZ > CMaxZ ->
                            RegAcc;
                        true ->
                            EffectiveId = case IsJigsaw of
                                true -> FinalStateId;
                                false -> StateId
                            end,
                            NameAtom = wg_blocks:block_name(EffectiveId),
                            if
                                NameAtom =:= 'minecraft:structure_void' ->
                                    RegAcc;
                                true ->
                                    OldId = wg_region:get_block(RegAcc, WX, WY, WZ),
                                    case apply_processor_rules(ProcRules, EffectiveId, OldId, WX, WY, WZ) of
                                        skip -> RegAcc;
                                        FinalId -> wg_region:set_block(RegAcc, WX, WY, WZ, FinalId)
                                    end
                            end
                    end
                end,
                Reg0,
                Blocks
            )
    end.

place_procedural_piece(<<"buried_treasure">>, {OX, OY, OZ}, {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ}, Reg0) ->
    TY = max(CMinY, min(CMaxY, OY - 4)),
    if
        OX >= CMinX, OX =< CMaxX, OZ >= CMinZ, OZ =< CMaxZ ->
            Chest = wg_blocks:state_id(<<"minecraft:chest">>, #{}),
            wg_region:set_block(Reg0, OX, TY, OZ, Chest);
        true ->
            Reg0
    end;
place_procedural_piece(<<"swamp_hut">>, {OX, OY, OZ}, {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ}, Reg0) ->
    Planks = wg_blocks:state_id(<<"minecraft:spruce_planks">>, #{}),
    Log = wg_blocks:state_id(<<"minecraft:oak_log">>, #{}),
    lists:foldl(
        fun({DX, DY, DZ}, RegAcc) ->
            WX = OX + DX, WY = OY + DY, WZ = OZ + DZ,
            if
                WX >= CMinX, WX =< CMaxX, WY >= CMinY, WY =< CMaxY, WZ >= CMinZ, WZ =< CMaxZ ->
                    B = if abs(DX) =:= 2 andalso abs(DZ) =:= 2 -> Log; true -> Planks end,
                    wg_region:set_block(RegAcc, WX, WY, WZ, B);
                true ->
                    RegAcc
            end
        end,
        Reg0,
        [{DX, DY, DZ} || DX <- [-2, -1, 0, 1, 2], DZ <- [-2, -1, 0, 1, 2], DY <- [0, 3]]
    );
place_procedural_piece(<<"desert_pyramid">>, {OX, OY, OZ}, {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ}, Reg0) ->
    Sandstone = wg_blocks:sandstone(),
    Cut = wg_blocks:state_id(<<"minecraft:cut_sandstone">>, #{}),
    lists:foldl(
        fun({DX, DY, DZ}, RegAcc) ->
            WX = OX + DX, WY = OY + DY, WZ = OZ + DZ,
            if
                WX >= CMinX, WX =< CMaxX, WY >= CMinY, WY =< CMaxY, WZ >= CMinZ, WZ =< CMaxZ ->
                    B = if DY =:= 0 -> Cut; true -> Sandstone end,
                    wg_region:set_block(RegAcc, WX, WY, WZ, B);
                true ->
                    RegAcc
            end
        end,
        Reg0,
        [{DX, DY, DZ} || DY <- lists:seq(0, 6), DX <- lists:seq(-(6 - DY), 6 - DY), DZ <- lists:seq(-(6 - DY), 6 - DY),
                         DY =:= 0 orelse abs(DX) =:= (6 - DY) orelse abs(DZ) =:= (6 - DY)]
    );
place_procedural_piece(_, {OX, OY, OZ}, {CMinX, CMinY, CMinZ, CMaxX, CMaxY, CMaxZ}, Reg0) ->
    StoneBricks = wg_blocks:state_id(<<"minecraft:stone_bricks">>, #{}),
    lists:foldl(
        fun({DX, DZ}, RegAcc) ->
            WX = OX + DX, WY = max(CMinY, min(CMaxY, OY)), WZ = OZ + DZ,
            if
                WX >= CMinX, WX =< CMaxX, WZ >= CMinZ, WZ =< CMaxZ ->
                    wg_region:set_block(RegAcc, WX, WY, WZ, StoneBricks);
                true ->
                    RegAcc
            end
        end,
        Reg0,
        [{DX, DZ} || DX <- [-2, -1, 0, 1, 2], DZ <- [-2, -1, 0, 1, 2]]
    ).

apply_terrain_adaptation(Adapt, {CMinX, CMinY, CMinZ, CMaxX, _CMaxY, CMaxZ}, Reg0)
  when Adapt =:= beard_thin; Adapt =:= beard_box ->
    Dirt = wg_blocks:dirt(),
    Stone = wg_blocks:stone(),
    FloorY = CMinY,
    lists:foldl(
        fun({WX, WZ}, RegAcc) ->
            Cur = wg_region:get_block(RegAcc, WX, FloorY, WZ),
            case wg_blocks:is_solid(Cur) of
                false -> RegAcc;
                true -> fill_foundation(WX, FloorY - 1, WZ, max(wg_region:min_y(RegAcc) + 1, FloorY - 6), Dirt, Stone, RegAcc)
            end
        end,
        Reg0,
        [{WX, WZ} || WX <- lists:seq(CMinX, CMaxX), WZ <- lists:seq(CMinZ, CMaxZ)]
    );
apply_terrain_adaptation(_, _Clip, Reg0) ->
    Reg0.

fill_foundation(_WX, Y, _WZ, MinY, _Dirt, _Stone, Reg) when Y < MinY ->
    Reg;
fill_foundation(WX, Y, WZ, MinY, Dirt, Stone, Reg) ->
    Cur = wg_region:get_block(Reg, WX, Y, WZ),
    case wg_blocks:is_solid(Cur) of
        true ->
            Reg;
        false ->
            Block = if Y =:= MinY -> Stone; true -> Dirt end,
            fill_foundation(WX, Y - 1, WZ, MinY, Dirt, Stone, wg_region:set_block(Reg, WX, Y, WZ, Block))
    end.

resolve_processors(ProcName) when is_binary(ProcName) ->
    case maps:find(ProcName, processor_lists()) of
        {ok, #{<<"processors">> := Procs}} -> Procs;
        _ -> []
    end;
resolve_processors(#{<<"processors">> := Procs}) when is_list(Procs) ->
    Procs;
resolve_processors(Procs) when is_list(Procs) ->
    Procs;
resolve_processors(_) ->
    [].

apply_processor_rules([], StateId, _OldId, _WX, _WY, _WZ) ->
    StateId;
apply_processor_rules([#{<<"processor_type">> := <<"minecraft:rule">>, <<"rules">> := Rules} | Rest], StateId, OldId, WX, WY, WZ) ->
    case eval_proc_rules(Rules, StateId, OldId, WX, WY, WZ) of
        {ok, OutId} -> OutId;
        none -> apply_processor_rules(Rest, StateId, OldId, WX, WY, WZ)
    end;
apply_processor_rules([#{<<"processor_type">> := <<"minecraft:block_ignore">>, <<"blocks">> := Blocks} | Rest], StateId, OldId, WX, WY, WZ) ->
    NameBin = atom_to_binary(wg_blocks:block_name(StateId), utf8),
    Ignored = lists:any(fun(B) -> maps:get(<<"Name">>, B, <<>>) =:= NameBin end, Blocks),
    case Ignored of
        true -> skip;
        false -> apply_processor_rules(Rest, StateId, OldId, WX, WY, WZ)
    end;
apply_processor_rules([_ | Rest], StateId, OldId, WX, WY, WZ) ->
    apply_processor_rules(Rest, StateId, OldId, WX, WY, WZ).

eval_proc_rules([], _StateId, _OldId, _WX, _WY, _WZ) ->
    none;
eval_proc_rules([#{<<"input_predicate">> := InP, <<"output_state">> := OutMap} = Rule | Rest], StateId, OldId, WX, WY, WZ) ->
    LocP = maps:get(<<"location_predicate">>, Rule, #{<<"predicate_type">> => <<"minecraft:always_true">>}),
    case match_proc_pred(InP, StateId, WX, WY, WZ) andalso match_proc_pred(LocP, OldId, WX, WY, WZ) of
        true ->
            {ok, resolve_state_map(OutMap)};
        false ->
            eval_proc_rules(Rest, StateId, OldId, WX, WY, WZ)
    end;
eval_proc_rules([_ | Rest], StateId, OldId, WX, WY, WZ) ->
    eval_proc_rules(Rest, StateId, OldId, WX, WY, WZ).

match_proc_pred(#{<<"predicate_type">> := <<"minecraft:always_true">>}, _Id, _X, _Y, _Z) ->
    true;
match_proc_pred(#{<<"predicate_type">> := <<"minecraft:block_match">>, <<"block">> := B}, Id, _X, _Y, _Z) ->
    atom_to_binary(wg_blocks:block_name(Id), utf8) =:= B;
match_proc_pred(#{<<"predicate_type">> := <<"minecraft:tag_match">>, <<"tag">> := Tag}, Id, _X, _Y, _Z) ->
    wg_blocks:is_in_tag(Id, Tag);
match_proc_pred(#{<<"predicate_type">> := <<"minecraft:random_block_match">>, <<"block">> := B, <<"probability">> := Prob}, Id, WX, WY, WZ) ->
    case atom_to_binary(wg_blocks:block_name(Id), utf8) =:= B of
        false -> false;
        true ->
            H = (((WX * 73856093) bxor (WY * 19349663) bxor (WZ * 83492791)) band 16#FFFF) / 65536.0,
            H < Prob
    end;
match_proc_pred(_, _Id, _X, _Y, _Z) ->
    false.

%%====================================================================
%% Lazy NBT Template Loader
%%====================================================================

-doc "Load and decode a `.nbt` structure template (e.g. `<<\"minecraft:village/plains/town_centers/plains_fountain_01\">>`).".
-spec load_nbt_template(binary()) -> {ok, map()} | {error, term()}.
load_nbt_template(Loc) when is_binary(Loc) ->
    ensure_initialized(),
    ensure_nbt_cache_ets(),
    case ets:lookup(?NBT_CACHE_ETS, Loc) of
        [{Loc, Cached}] ->
            {ok, Cached};
        [] ->
            #{nbt_dir := NbtDir} = persistent_term:get(?PT_KEY),
            Rel = case Loc of
                <<"minecraft:", Rest/binary>> -> binary_to_list(Rest);
                _ -> binary_to_list(Loc)
            end,
            Path = filename:join(NbtDir, Rel ++ ".nbt"),
            case file:read_file(Path) of
                {error, Reason} ->
                    {error, {read_nbt_failed, Path, Reason}};
                {ok, GzBin} ->
                    try
                        Raw = zlib:gunzip(GzBin),
                        [{tag_compound, _, Fields}] = nbt:decode(Raw),
                        Tpl = parse_nbt_structure(Fields),
                        ets:insert(?NBT_CACHE_ETS, {Loc, Tpl}),
                        {ok, Tpl}
                    catch
                        Class:Reason ->
                            {error, {decode_nbt_failed, Path, Class, Reason}}
                    end
            end
    end.

parse_nbt_structure(Fields) ->
    {SX, SY, SZ} = case lists:keyfind("size", 2, Fields) of
        {tag_list, "size", [{tag_int, X}, {tag_int, Y}, {tag_int, Z}]} -> {X, Y, Z};
        _ -> {1, 1, 1}
    end,
    PaletteList = case lists:keyfind("palette", 2, Fields) of
        {tag_list, "palette", PEntries} ->
            [parse_nbt_palette_entry(E) || E <- PEntries];
        _ ->
            case lists:keyfind("palettes", 2, Fields) of
                {tag_list, "palettes", [{tag_list, PEntries} | _]} ->
                    [parse_nbt_palette_entry(E) || E <- PEntries];
                _ ->
                    []
            end
    end,
    PaletteTuple = list_to_tuple(PaletteList),
    RawBlocks = case lists:keyfind("blocks", 2, Fields) of
        {tag_list, "blocks", BEntries} -> BEntries;
        _ -> []
    end,
    {BlocksRev, JigsawsRev} = lists:foldl(
        fun({tag_compound, BFields}, {BAcc, JAcc}) ->
            {tag_list, "pos", [{tag_int, PX}, {tag_int, PY}, {tag_int, PZ}]} = lists:keyfind("pos", 2, BFields),
            {tag_int, "state", StateIdx} = lists:keyfind("state", 2, BFields),
            {StateId, BlockName, Props} = if
                StateIdx >= 0, StateIdx < tuple_size(PaletteTuple) ->
                    element(StateIdx + 1, PaletteTuple);
                true ->
                    {wg_blocks:air(), <<"minecraft:air">>, #{}}
            end,
            case lists:keyfind("nbt", 2, BFields) of
                {tag_compound, "nbt", NbtFields} ->
                    case lists:keyfind("id", 2, NbtFields) of
                        {tag_string, "id", "minecraft:jigsaw"} ->
                            JName = nbt_str(NbtFields, "name", <<"minecraft:empty">>),
                            JTarget = nbt_str(NbtFields, "target", <<"minecraft:empty">>),
                            JPool = nbt_str(NbtFields, "pool", <<"minecraft:empty">>),
                            JFinal = nbt_str(NbtFields, "final_state", <<"minecraft:air">>),
                            Orient = maps:get(<<"orientation">>, Props, <<"north_up">>),
                            Facing = orientation_to_facing(Orient),
                            FinalStateId = resolve_state_map(#{<<"Name">> => JFinal}),
                            Jigsaw = #{
                                pos => {PX, PY, PZ},
                                facing => Facing,
                                name => JName,
                                target => JTarget,
                                pool => JPool
                            },
                            {[{PX, PY, PZ, StateId, true, FinalStateId} | BAcc], [Jigsaw | JAcc]};
                        _ ->
                            {[{PX, PY, PZ, StateId, false, StateId} | BAcc], JAcc}
                    end;
                _ when BlockName =:= <<"minecraft:structure_void">> ->
                    {BAcc, JAcc};
                _ ->
                    {[{PX, PY, PZ, StateId, false, StateId} | BAcc], JAcc}
            end
        end,
        {[], []},
        RawBlocks
    ),
    #{
        size => {SX, SY, SZ},
        blocks => lists:reverse(BlocksRev),
        jigsaws => lists:reverse(JigsawsRev)
    }.

parse_nbt_palette_entry({tag_compound, PFields}) ->
    Name = case lists:keyfind("Name", 2, PFields) of
        {tag_string, "Name", NStr} -> list_to_binary(NStr);
        _ -> <<"minecraft:air">>
    end,
    Props = case lists:keyfind("Properties", 2, PFields) of
        {tag_compound, "Properties", PropList} ->
            lists:foldl(
                fun({tag_string, K, V}, Acc) ->
                    Acc#{list_to_binary(K) => list_to_binary(V)};
                   (_, Acc) ->
                    Acc
                end,
                #{},
                PropList
            );
        _ ->
            #{}
    end,
    StateId = resolve_state_map(#{<<"Name">> => Name, <<"Properties">> => Props}),
    {StateId, Name, Props}.

nbt_str(Fields, Key, Default) ->
    case lists:keyfind(Key, 2, Fields) of
        {tag_string, _, Val} -> list_to_binary(Val);
        _ -> Default
    end.

orientation_to_facing(Bin) ->
    case binary:split(Bin, <<"_">>) of
        [Dir | _] -> Dir;
        _ -> <<"north">>
    end.

resolve_state_map(#{<<"Name">> := Name} = StateMap) ->
    Props = maps:get(<<"Properties">>, StateMap, #{}),
    case wg_blocks:resolve_state_id(Name, Props) of
        {ok, Id} -> Id;
        {error, _} ->
            case wg_blocks:resolve_state_id(Name, #{}) of
                {ok, Id2} -> Id2;
                {error, _} -> wg_blocks:air()
            end
    end;
resolve_state_map(_) ->
    wg_blocks:air().

%%====================================================================
%% Geometry & Helpers
%%====================================================================

-doc "Return `true` when two 6-tuple 3D bounding boxes `{MinX,MinY,MinZ,MaxX,MaxY,MaxZ}` intersect.".
-spec boxes_intersect(
    {integer(), integer(), integer(), integer(), integer(), integer()},
    {integer(), integer(), integer(), integer(), integer(), integer()}
) -> boolean().
boxes_intersect({AX0, AY0, AZ0, AX1, AY1, AZ1}, {BX0, BY0, BZ0, BX1, BY1, BZ1}) ->
    AX1 >= BX0 andalso AX0 =< BX1 andalso
    AY1 >= BY0 andalso AY0 =< BY1 andalso
    AZ1 >= BZ0 andalso AZ0 =< BZ1.

union_piece_boxes([], Fallback) ->
    Fallback;
union_piece_boxes([#worldgen_records:wg_structure_piece{bounding_box = First} | Rest], _Fallback) ->
    lists:foldl(
        fun(#worldgen_records:wg_structure_piece{bounding_box = {X0, Y0, Z0, X1, Y1, Z1}},
            {AX0, AY0, AZ0, AX1, AY1, AZ1}) ->
            {min(AX0, X0), min(AY0, Y0), min(AZ0, Z0), max(AX1, X1), max(AY1, Y1), max(AZ1, Z1)}
        end,
        First,
        Rest
    ).

collect_unique_starts(Starts, Refs) ->
    M0 = maps:fold(
        fun(_K, Start, Acc) -> Acc#{start_key(Start) => Start} end,
        #{},
        Starts
    ),
    M1 = maps:fold(
        fun(_K, List, Acc) when is_list(List) ->
            lists:foldl(fun(S, A) -> A#{start_key(S) => S} end, Acc, List);
           (_K, S, Acc) ->
            Acc#{start_key(S) => S}
        end,
        M0,
        Refs
    ),
    maps:values(M1).

start_key(#worldgen_records:wg_structure_start{structure = Name, chunk_x = CX, chunk_z = CZ}) ->
    {Name, CX, CZ}.

rotate_pos({X, Y, Z}, 0, _Size) -> {X, Y, Z};
rotate_pos({X, Y, Z}, 90, {SX, _SY, _SZ}) -> {Z, Y, max(0, SX - 1 - X)};
rotate_pos({X, Y, Z}, 180, {SX, _SY, SZ}) -> {max(0, SX - 1 - X), Y, max(0, SZ - 1 - Z)};
rotate_pos({X, Y, Z}, 270, {_SX, _SY, SZ}) -> {max(0, SZ - 1 - Z), Y, X}.

rotate_facing(<<"up">>, _) -> <<"up">>;
rotate_facing(<<"down">>, _) -> <<"down">>;
rotate_facing(Dir, 0) -> Dir;
rotate_facing(<<"north">>, 90) -> <<"east">>;
rotate_facing(<<"east">>, 90) -> <<"south">>;
rotate_facing(<<"south">>, 90) -> <<"west">>;
rotate_facing(<<"west">>, 90) -> <<"north">>;
rotate_facing(Dir, 180) -> rotate_facing(rotate_facing(Dir, 90), 90);
rotate_facing(Dir, 270) -> rotate_facing(rotate_facing(Dir, 180), 90);
rotate_facing(Dir, _) -> Dir.

opposite_facing(<<"north">>) -> <<"south">>;
opposite_facing(<<"south">>) -> <<"north">>;
opposite_facing(<<"east">>) -> <<"west">>;
opposite_facing(<<"west">>) -> <<"east">>;
opposite_facing(<<"up">>) -> <<"down">>;
opposite_facing(<<"down">>) -> <<"up">>;
opposite_facing(D) -> D.

rotation_to_align(From, To) ->
    Dirs = [0, 90, 180, 270],
    case [R || R <- Dirs, rotate_facing(From, R) =:= To] of
        [R | _] -> R;
        [] -> 0
    end.

step_pos({X, Y, Z}, <<"north">>) -> {X, Y, Z - 1};
step_pos({X, Y, Z}, <<"south">>) -> {X, Y, Z + 1};
step_pos({X, Y, Z}, <<"east">>) -> {X + 1, Y, Z};
step_pos({X, Y, Z}, <<"west">>) -> {X - 1, Y, Z};
step_pos({X, Y, Z}, <<"up">>) -> {X, Y + 1, Z};
step_pos({X, Y, Z}, <<"down">>) -> {X, Y - 1, Z};
step_pos(Pos, _) -> Pos.

add_pos({X1, Y1, Z1}, {X2, Y2, Z2}) -> {X1 + X2, Y1 + Y2, Z1 + Z2}.
sub_pos({X1, Y1, Z1}, {X2, Y2, Z2}) -> {X1 - X2, Y1 - Y2, Z1 - Z2}.

ensure_nbt_cache_ets() ->
    ensure_ets_table(?NBT_CACHE_ETS).

ensure_starts_cache_ets() ->
    ensure_ets_table(?STARTS_CACHE_ETS).

ensure_ets_table(Name) ->
    case ets:info(Name, name) of
        undefined ->
            try
                ets:new(Name, [named_table, public, set, {read_concurrency, true}])
            catch
                error:badarg -> Name
            end;
        _ ->
            Name
    end.

resolve_dir(Key, Default, Opts) ->
    case maps:find(Key, Opts) of
        {ok, D} when is_list(D); is_binary(D) -> D;
        _ -> Default
    end.

load_json_dir(Dir) ->
    case filelib:is_dir(Dir) of
        false ->
            throw({invalid_structure_config, {read_dir_failed, Dir, enoent}});
        true ->
            Files = find_json_files(Dir),
            lists:foldl(
                fun(FilePath, Acc) ->
                    Rel = rel_path(FilePath, Dir),
                    Root = filename:rootname(Rel),
                    Norm = [case C of $\\ -> $/; _ -> C end || C <- Root],
                    Name = binary:copy(unicode:characters_to_binary("minecraft:" ++ Norm)),
                    Json = decode_json_file(FilePath),
                    Acc#{Name => Json}
                end,
                #{},
                Files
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
                lists:sort(Entries)
            );
        {error, Reason} ->
            throw({invalid_structure_config, {read_dir_failed, Dir, Reason}})
    end.

decode_json_file(FilePath) ->
    case file:read_file(FilePath) of
        {ok, Bin} ->
            try json:decode(Bin) of
                Map when is_map(Map) -> Map;
                Other -> throw({invalid_structure_config, {invalid_json, FilePath, Other}})
            catch
                throw:{invalid_structure_config, _} = Err -> throw(Err);
                Class:Reason -> throw({invalid_structure_config, {json_decode_failed, FilePath, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_structure_config, {read_file_failed, FilePath, Reason}})
    end.

rel_path(Path, BaseDir) ->
    strip_prefix(filename:split(BaseDir), filename:split(Path)).

strip_prefix([H | T1], [H | T2]) -> strip_prefix(T1, T2);
strip_prefix(_, Rest) -> filename:join(Rest).
