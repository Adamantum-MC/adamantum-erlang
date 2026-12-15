%% Populates {wg_config, settings} once at startup (before listen
%% accepts connections) so worker processes read config in O(1)
%% without copying or triggering global persistent_term GC sweeps.

-module(wg_config).
-compile({no_auto_import, [get/0]}).

-export([
    start_link/0,
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    get/0,
    seed/0,
    max_workers/0,
    overworld/0,
    default_max_workers/0,
    seed_config/0,
    seed_config/1,
    noise_params/0,
    noise_params/1,
    noise_backend/0
]).

-define(PT_KEY, {wg_config, settings}).
-define(DEFAULT_OVERWORLD_PATH, "registry/worldgen/noise_settings/overworld.json").
-define(DEFAULT_NOISE_DIR, "registry/worldgen/noise").
-define(DEFAULT_DENSITY_FUNCTION_DIR, "registry/worldgen/density_function").

-type overworld_map() :: #{
    min_y := integer(),
    height := pos_integer(),
    size_horizontal := pos_integer(),
    size_vertical := pos_integer(),
    cell_width := pos_integer(),
    cell_height := pos_integer(),
    sea_level := integer(),
    aquifers_enabled := boolean(),
    ore_veins_enabled := boolean(),
    legacy_random_source := boolean(),
    disable_mob_generation := boolean(),
    default_block := binary(),
    default_fluid := binary(),
    default_fluid_properties := #{binary() => binary()}
}.

-type config_map() :: #{
    seed := integer(),
    max_workers := pos_integer(),
    overworld := overworld_map(),
    noise_params := #{binary() => #worldgen_records:wg_noise_params{}},
    noise_backend := module(),
    seed_configs := #{atom() => #worldgen_records:wg_seed_config{}}
}.

-doc """
Supervisor entry point for boot-once initialization.

Returns `ignore` on success so `sup` proceeds synchronously without keeping
an idle process alive.
""".
-spec start_link() -> ignore | {error, term()}.
start_link() ->
    case init() of
        ok -> ignore;
        {error, Reason} -> {error, Reason}
    end.

-doc "Default worker cap leaving one scheduler responsive for player ticks and I/O.".
-spec default_max_workers() -> pos_integer().
default_max_workers() ->
    case erlang:system_info(schedulers_online) - 1 of
        N when is_integer(N), N >= 1 -> N;
        _ -> 1
    end.

-doc "Initialize worldgen configuration using application environment defaults.".
-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-doc """
Initialize worldgen configuration with optional overrides:

```erlang
#{seed => integer(),
  max_workers => pos_integer(),
  overworld_settings_path => file:filename_all(),
  noise_dir => file:filename_all(),
  density_function_dir => file:filename_all(),
  noise_backend => module(),
  tags_dir => file:filename_all()}.
```
""".
-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    try
        Seed = resolve_seed(Opts),
        MaxWorkers = resolve_max_workers(Opts),
        NoiseBackend = resolve_noise_backend(Opts),
        OverworldPath = resolve_overworld_path(Opts),
        NoiseDir = resolve_noise_dir(Opts),
        DensityDir = resolve_density_dir(Opts),
        {OverworldRaw, NoiseRouterJson, SurfaceRuleJson} = load_overworld_settings_or_throw(OverworldPath),
        Overworld = validate_overworld_settings(OverworldRaw),
        NoiseParams = load_noise_params_or_throw(NoiseDir),
        DensityRegistry = load_density_registry_or_throw(DensityDir),
        BlockOpts = case Opts of
       #{tags_dir := TagsDir} ->
           #{tags_dir => TagsDir};
       #{} ->
           #{}
   end,
        ok = wg_blocks:init(BlockOpts),
        BiomeOpts = extract_biome_opts(Opts),
        ok = init_biome_source_or_throw(BiomeOpts),
        ok = init_phase5_6_registries_or_throw(Opts),
        #{legacy_random_source := LegacyRandom, min_y := MinY, height := Height} = Overworld,
        {NoiseRouter, PosFactory, Noises} = build_noise_router_or_throw(
            Seed, LegacyRandom, NoiseParams, DensityRegistry, NoiseRouterJson
        ),
        SurfaceRule = compile_surface_rule_or_throw(
            SurfaceRuleJson, Noises, PosFactory, MinY, Height
        ),
        OverworldSeedConfig = build_seed_config(
            overworld, Seed, Overworld, NoiseParams, NoiseRouter, SurfaceRule
        ),
        Config = #{
            seed => Seed,
            max_workers => MaxWorkers,
            overworld => Overworld,
            noise_params => NoiseParams,
            noise_backend => NoiseBackend,
            seed_configs => #{overworld => OverworldSeedConfig}
        },
        case persistent_term:get(?PT_KEY, undefined) of
            Config ->
                ok;
            _ ->
                persistent_term:put(?PT_KEY, Config),
                ok
        end
    catch
        throw:{invalid_config, InvalidReason} ->
            {error, InvalidReason}
    end.

-doc "Check whether worldgen config has been initialized.".
-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-doc "Ensure worldgen config is initialized, calling `init/0` if needed.".
-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-doc "Return the full worldgen configuration map.".
-spec get() -> config_map().
get() ->
    case persistent_term:get(?PT_KEY, undefined) of
        undefined -> error(wg_config_not_initialized);
        Config -> Config
    end.

-doc "Return the configured world seed.".
-spec seed() -> integer().
seed() ->
    #{seed := Seed} = get(),
    Seed.

-doc "Return the configured maximum concurrent generation workers.".
-spec max_workers() -> pos_integer().
max_workers() ->
    #{max_workers := MaxWorkers} = get(),
    MaxWorkers.

-doc "Return the overworld `noise_settings` metadata map.".
-spec overworld() -> overworld_map().
overworld() ->
    #{overworld := Overworld} = get(),
    Overworld.

-doc "Return the `#wg_seed_config{}` for the overworld dimension.".
-spec seed_config() -> #worldgen_records:wg_seed_config{}.
seed_config() ->
    seed_config(overworld).

-doc "Return the `#wg_seed_config{}` for the requested dimension.".
-spec seed_config(atom()) -> #worldgen_records:wg_seed_config{}.
seed_config(Dimension) ->
    #{seed_configs := SeedConfigs} = get(),
    case SeedConfigs of
       #{Dimension := SeedConfig} ->
           SeedConfig;
       #{} ->
           error({unknown_dimension, Dimension})
   end.

-doc """
Return all loaded `#wg_noise_params{}` keyed by `<<"minecraft:...">>`.
""".
-spec noise_params() -> #{binary() => #worldgen_records:wg_noise_params{}}.
noise_params() ->
    #{noise_params := NoiseParams} = get(),
    NoiseParams.

-doc "Return a single `#wg_noise_params{}` by name or raise an error.".
-spec noise_params(binary()) -> #worldgen_records:wg_noise_params{}.
noise_params(Name) when is_binary(Name) ->
    Params = noise_params(),
    case Params of
       #{Name := Entry} ->
           Entry;
       #{} ->
           error({unknown_noise_params, Name})
   end.

-doc "Return the configured noise/density backend module.".
-spec noise_backend() -> module().
noise_backend() ->
    #{noise_backend := NoiseBackend} = get(),
    NoiseBackend.

%%====================================================================
%% Internal helpers
%%====================================================================

resolve_seed(Opts) ->
    Seed = case Opts of
       #{seed := Val} ->
           Val;
       #{} ->
           application:get_env(adamantum, world_seed, 0)
   end,
    case Seed of
        N when is_integer(N) -> N;
        _ -> throw({invalid_config, {invalid_seed, Seed}})
    end.

resolve_max_workers(Opts) ->
    MaxWorkers = case Opts of
       #{max_workers := Val} ->
           Val;
       #{} ->
           application:get_env(adamantum, wg_max_workers, default_max_workers())
   end,
    case MaxWorkers of
        N when is_integer(N), N >= 1 -> N;
        _ -> throw({invalid_config, {invalid_max_workers, MaxWorkers}})
    end.

resolve_noise_backend(Opts) ->
    Backend = case Opts of
       #{noise_backend := Mod} ->
           Mod;
       #{} ->
           application:get_env(adamantum, wg_noise_backend, wg_noise_chunk)
   end,
    case Backend of
        BackendMod when is_atom(BackendMod) ->
            case code:ensure_loaded(BackendMod) of
                {module, BackendMod} ->
                    case erlang:function_exported(BackendMod, evaluate_chunk, 3) of
                        true -> BackendMod;
                        false -> throw({invalid_config, {invalid_noise_backend, BackendMod}})
                    end;
                {error, Reason} ->
                    throw({invalid_config, {invalid_noise_backend, BackendMod, Reason}})
            end;
        _ ->
            throw({invalid_config, {invalid_noise_backend, Backend}})
    end.

resolve_overworld_path(Opts) ->
    Path = case Opts of
       #{overworld_settings_path := P} ->
           P;
       #{} ->
           application:get_env(adamantum, wg_overworld_settings_path, ?DEFAULT_OVERWORLD_PATH)
   end,
    case Path of
        P0 when is_list(P0); is_binary(P0) -> P0;
        _ -> throw({invalid_config, {invalid_overworld_settings_path, Path}})
    end.

resolve_noise_dir(Opts) ->
    Dir = case Opts of
       #{noise_dir := D} ->
           D;
       #{} ->
           application:get_env(adamantum, wg_noise_dir, ?DEFAULT_NOISE_DIR)
   end,
    case Dir of
        D0 when is_list(D0); is_binary(D0) -> D0;
        _ -> throw({invalid_config, {invalid_noise_dir, Dir}})
    end.

resolve_density_dir(Opts) ->
    Dir = case Opts of
       #{density_function_dir := D} ->
           D;
       #{} ->
           application:get_env(adamantum, wg_density_function_dir, ?DEFAULT_DENSITY_FUNCTION_DIR)
   end,
    case Dir of
        D0 when is_list(D0); is_binary(D0) -> D0;
        _ -> throw({invalid_config, {invalid_density_function_dir, Dir}})
    end.

load_overworld_settings_or_throw(Path) ->
    case load_overworld_settings(Path) of
        {ok, Overworld, NoiseRouterJson, SurfaceRuleJson} ->
            {Overworld, NoiseRouterJson, SurfaceRuleJson};
        {error, Reason} ->
            throw({invalid_config, Reason})
    end.

load_density_registry_or_throw(DensityDir) ->
    try
        wg_density:load_registry(DensityDir)
    catch
        error:Reason ->
            throw({invalid_config, Reason})
    end.

extract_biome_opts(Opts) ->
    B0 = case Opts of
        #{biome_dir := BD} -> #{biome_dir => BD};
        #{} -> #{}
    end,
    B1 = case Opts of
        #{biome_params_path := BP} -> B0#{biome_params_path => BP};
        #{} -> B0
    end,
    case Opts of
        #{biome_tags_dir := BT} -> B1#{biome_tags_dir => BT};
        #{} -> B1
    end.

init_biome_source_or_throw(BiomeOpts) ->
    case wg_biome_source:init(BiomeOpts) of
        ok -> ok;
        {error, Reason} -> throw({invalid_config, Reason})
    end.

init_phase5_6_registries_or_throw(Opts) ->
    case wg_carvers:init(Opts) of
        ok -> ok;
        {error, CReason} -> throw({invalid_config, CReason})
    end,
    case wg_features:init(Opts) of
        ok -> ok;
        {error, FReason} -> throw({invalid_config, FReason})
    end,
    case wg_structures:init(Opts) of
        ok -> ok;
        {error, SReason} -> throw({invalid_config, SReason})
    end.

build_noise_router_or_throw(Seed, LegacyRandom, NoiseParams, DensityRegistry, NoiseRouterJson) ->
    try
        wg_noise_router:build_with_env(Seed, LegacyRandom, NoiseParams, DensityRegistry, NoiseRouterJson)
    catch
        error:Reason ->
            throw({invalid_config, Reason})
    end.

compile_surface_rule_or_throw(SurfaceRuleJson, Noises, PosFactory, MinY, Height) ->
    try
        wg_surface:compile(SurfaceRuleJson, #{
            noises => Noises,
            pos_factory => PosFactory,
            min_y => MinY,
            height => Height
        })
    catch
        error:Reason ->
            throw({invalid_config, Reason})
    end.

load_overworld_settings(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            try json:decode(Bin) of
                Json when is_map(Json) ->
                    extract_overworld_settings(Json);
                Other ->
                    {error, {invalid_overworld_json, Other}}
            catch
                Class:Reason ->
                    {error, {json_decode_failed, Class, Reason}}
            end;
        {error, Reason} ->
            {error, {read_overworld_settings_failed, Path, Reason}}
    end.

extract_overworld_settings(#{
    <<"noise">> := #{
        <<"min_y">> := MinY,
        <<"height">> := Height,
        <<"size_horizontal">> := SizeH,
        <<"size_vertical">> := SizeV
    },
    <<"noise_router">> := NoiseRouterJson,
    <<"surface_rule">> := SurfaceRuleJson,
    <<"sea_level">> := SeaLevel,
    <<"aquifers_enabled">> := AquifersEnabled,
    <<"ore_veins_enabled">> := OreVeinsEnabled,
    <<"legacy_random_source">> := LegacyRandom,
    <<"disable_mob_generation">> := DisableMobGen,
    <<"default_block">> := #{<<"Name">> := DefaultBlockName},
    <<"default_fluid">> := #{<<"Name">> := DefaultFluidName} = DefaultFluidMap
})
  when is_integer(MinY), is_integer(Height), is_integer(SizeH), is_integer(SizeV),
       is_map(NoiseRouterJson), is_map(SurfaceRuleJson),
       is_integer(SeaLevel),
       is_boolean(AquifersEnabled), is_boolean(OreVeinsEnabled),
       is_boolean(LegacyRandom), is_boolean(DisableMobGen),
       is_binary(DefaultBlockName), is_binary(DefaultFluidName) ->
    FluidPropsRaw = case maps:get(<<"Properties">>, DefaultFluidMap, #{}) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    FluidProps = maps:fold(
        fun
            (K, V, Acc) when is_binary(K), is_binary(V) ->
                Acc#{binary:copy(K) => binary:copy(V)};
            (_, _, Acc) ->
                Acc
        end,
        #{},
        FluidPropsRaw
    ),
    {ok, #{
        min_y => MinY,
        height => Height,
        size_horizontal => SizeH,
        size_vertical => SizeV,
        cell_width => SizeH * 4,
        cell_height => SizeV * 4,
        sea_level => SeaLevel,
        aquifers_enabled => AquifersEnabled,
        ore_veins_enabled => OreVeinsEnabled,
        legacy_random_source => LegacyRandom,
        disable_mob_generation => DisableMobGen,
        default_block => binary:copy(DefaultBlockName),
        default_fluid => binary:copy(DefaultFluidName),
        default_fluid_properties => FluidProps
    }, NoiseRouterJson, SurfaceRuleJson};
extract_overworld_settings(Json) ->
    {error, {invalid_overworld_json, Json}}.

validate_overworld_settings(#{
    min_y := MinY,
    height := Height,
    size_horizontal := SizeH,
    size_vertical := SizeV,
    cell_width := CellW,
    cell_height := CellH
} = Overworld) ->
    Valid =
        is_integer(MinY) andalso (MinY rem 16 =:= 0) andalso
        is_integer(Height) andalso (Height > 0) andalso (Height rem 16 =:= 0) andalso
        is_integer(SizeH) andalso (SizeH > 0) andalso
        is_integer(SizeV) andalso (SizeV > 0) andalso
        (CellW > 0) andalso (16 rem CellW =:= 0) andalso
        (CellH > 0) andalso (Height rem CellH =:= 0),
    case Valid of
        true when is_integer(Height), Height > 0,
                  is_integer(SizeH), SizeH > 0,
                  is_integer(SizeV), SizeV > 0,
                  is_integer(CellW), CellW > 0,
                  is_integer(CellH), CellH > 0 ->
            Overworld#{
                height => Height,
                size_horizontal => SizeH,
                size_vertical => SizeV,
                cell_width => CellW,
                cell_height => CellH
            };
        _ ->
            throw({invalid_config, {invalid_dimension_settings, #{
                min_y => MinY,
                height => Height,
                size_horizontal => SizeH,
                size_vertical => SizeV,
                cell_width => CellW,
                cell_height => CellH
            }}})
    end.

load_noise_params_or_throw(NoiseDir) ->
    case filelib:is_dir(NoiseDir) of
        false ->
            throw({invalid_config, {read_noise_dir_failed, NoiseDir, enoent}});
        true ->
            Files = find_json_files(NoiseDir),
            lists:foldl(
                fun(FilePath, Acc) ->
                    Entry = load_single_noise_file(FilePath, NoiseDir),
                    Acc#{Entry#worldgen_records:wg_noise_params.name => Entry}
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
            throw({invalid_config, {read_noise_dir_failed, Dir, Reason}})
    end.

load_single_noise_file(FilePath, BaseDir) ->
    RelPath = relative_path(FilePath, BaseDir),
    Root = filename:rootname(RelPath),
    Key = case unicode:characters_to_binary("minecraft:" ++ normalize_slashes(Root)) of
        BinKey when is_binary(BinKey) -> binary:copy(BinKey);
        OtherKey -> throw({invalid_config, {invalid_noise_filename, FilePath, OtherKey}})
    end,
    case file:read_file(FilePath) of
        {ok, Bin} ->
            try json:decode(Bin) of
                #{<<"firstOctave">> := FirstOctave, <<"amplitudes">> := Amps}
                  when is_integer(FirstOctave), is_list(Amps) ->
                    FloatAmps = [to_float(A, FilePath) || A <- Amps],
                    #worldgen_records:wg_noise_params{
                        name = Key,
                        first_octave = FirstOctave,
                        amplitudes = FloatAmps
                    };
                Other ->
                    throw({invalid_config, {invalid_noise_json, FilePath, Other}})
            catch
                throw:{invalid_config, _} = Err ->
                    throw(Err);
                Class:Reason ->
                    throw({invalid_config, {noise_json_decode_failed, FilePath, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_config, {read_noise_file_failed, FilePath, Reason}})
    end.

to_float(N, _FilePath) when is_number(N) ->
    float(N);
to_float(Other, FilePath) ->
    throw({invalid_config, {invalid_noise_amplitude, FilePath, Other}}).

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

build_seed_config(Dimension, Seed, #{
    min_y := MinY,
    height := Height,
    size_horizontal := SizeH,
    size_vertical := SizeV,
    cell_width := CellW,
    cell_height := CellH,
    sea_level := SeaLevel,
    aquifers_enabled := AquifersEnabled,
    ore_veins_enabled := OreVeinsEnabled,
    legacy_random_source := LegacyRandom,
    disable_mob_generation := DisableMobGen,
    default_block := DefaultBlockName,
    default_fluid := DefaultFluidName,
    default_fluid_properties := DefaultFluidProps
}, NoiseParams, NoiseRouter, SurfaceRule) ->
    DefaultBlockId = resolve_block_or_throw(DefaultBlockName, #{}),
    DefaultFluidId = resolve_block_or_throw(DefaultFluidName, DefaultFluidProps),
    #worldgen_records:wg_seed_config{
        dimension = Dimension,
        seed = Seed,
        min_y = MinY,
        height = Height,
        size_horizontal = SizeH,
        size_vertical = SizeV,
        cell_width = CellW,
        cell_height = CellH,
        sea_level = SeaLevel,
        aquifers_enabled = AquifersEnabled,
        ore_veins_enabled = OreVeinsEnabled,
        legacy_random_source = LegacyRandom,
        disable_mob_generation = DisableMobGen,
        default_block = DefaultBlockId,
        default_fluid = DefaultFluidId,
        default_block_name = DefaultBlockName,
        default_fluid_name = DefaultFluidName,
        default_fluid_properties = DefaultFluidProps,
        noise_params = NoiseParams,
        noise_router = NoiseRouter,
        surface_rule = SurfaceRule
    }.

resolve_block_or_throw(Name, Props) ->
    case wg_blocks:resolve_state_id(Name, Props) of
        {ok, StateId} ->
            StateId;
        {error, Reason} ->
            throw({invalid_config, {unknown_block_state, Name, Props, Reason}})
    end.
