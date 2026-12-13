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
    max(1, erlang:system_info(schedulers_online) - 1).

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
        Overworld = load_overworld_settings_or_throw(OverworldPath),
        ok = validate_overworld_settings(Overworld),
        NoiseParams = load_noise_params_or_throw(NoiseDir),
        BlockOpts = case Opts of
       #{tags_dir := TagsDir} ->
           #{tags_dir => TagsDir};
       #{} ->
           #{}
   end,
        ok = wg_blocks:init(BlockOpts),
        OverworldSeedConfig = build_seed_config(overworld, Seed, Overworld, NoiseParams),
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

-doc "Return the full worldgen configuration map.".
-spec get() -> map().
get() ->
    case persistent_term:get(?PT_KEY, undefined) of
        undefined -> error(wg_config_not_initialized);
        Config -> Config
    end.

-doc "Return the configured world seed.".
-spec seed() -> integer().
seed() ->
    maps:get(seed, get()).

-doc "Return the configured maximum concurrent generation workers.".
-spec max_workers() -> pos_integer().
max_workers() ->
    maps:get(max_workers, get()).

-doc "Return the overworld `noise_settings` metadata map.".
-spec overworld() -> map().
overworld() ->
    maps:get(overworld, get()).

-doc "Return the `#wg_seed_config{}` for the overworld dimension.".
-spec seed_config() -> #worldgen_records:wg_seed_config{}.
seed_config() ->
    seed_config(overworld).

-doc "Return the `#wg_seed_config{}` for the requested dimension.".
-spec seed_config(atom()) -> #worldgen_records:wg_seed_config{}.
seed_config(Dimension) ->
    SeedConfigs = maps:get(seed_configs, get()),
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
    maps:get(noise_params, get()).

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
    maps:get(noise_backend, get()).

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
    case is_integer(Seed) of
        true -> Seed;
        false -> throw({invalid_config, {invalid_seed, Seed}})
    end.

resolve_max_workers(Opts) ->
    MaxWorkers = case Opts of
       #{max_workers := Val} ->
           Val;
       #{} ->
           application:get_env(adamantum, wg_max_workers, default_max_workers())
   end,
    case is_integer(MaxWorkers) andalso MaxWorkers >= 1 of
        true -> MaxWorkers;
        false -> throw({invalid_config, {invalid_max_workers, MaxWorkers}})
    end.

resolve_noise_backend(Opts) ->
    Backend = case Opts of
       #{noise_backend := Mod} ->
           Mod;
       #{} ->
           application:get_env(adamantum, wg_noise_backend, wg_noise_chunk)
   end,
    case is_atom(Backend) of
        false ->
            throw({invalid_config, {invalid_noise_backend, Backend}});
        true ->
            case code:ensure_loaded(Backend) of
                {module, Backend} ->
                    case erlang:function_exported(Backend, evaluate_chunk, 3) of
                        true -> Backend;
                        false -> throw({invalid_config, {invalid_noise_backend, Backend}})
                    end;
                {error, Reason} ->
                    throw({invalid_config, {invalid_noise_backend, Backend, Reason}})
            end
    end.

resolve_overworld_path(Opts) ->
    case Opts of
       #{overworld_settings_path := Path} ->
           Path;
       #{} ->
           application:get_env(adamantum, wg_overworld_settings_path, ?DEFAULT_OVERWORLD_PATH)
   end.

resolve_noise_dir(Opts) ->
    case Opts of
       #{noise_dir := Dir} ->
           Dir;
       #{} ->
           application:get_env(adamantum, wg_noise_dir, ?DEFAULT_NOISE_DIR)
   end.

load_overworld_settings_or_throw(Path) ->
    case load_overworld_settings(Path) of
        {ok, Overworld} -> Overworld;
        {error, Reason} -> throw({invalid_config, Reason})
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

extract_overworld_settings(Json) ->
    Noise = maps:get(<<"noise">>, Json),
    SizeH = maps:get(<<"size_horizontal">>, Noise),
    SizeV = maps:get(<<"size_vertical">>, Noise),
    DefaultBlockMap = maps:get(<<"default_block">>, Json),
    DefaultFluidMap = maps:get(<<"default_fluid">>, Json),
    FluidPropsRaw = maps:get(<<"Properties">>, DefaultFluidMap, #{}),
    FluidProps = maps:fold(
        fun(K, V, Acc) ->
            Acc#{binary:copy(K) => binary:copy(V)}
        end,
        #{},
        FluidPropsRaw
    ),
    {ok, #{
        min_y => maps:get(<<"min_y">>, Noise),
        height => maps:get(<<"height">>, Noise),
        size_horizontal => SizeH,
        size_vertical => SizeV,
        cell_width => SizeH * 4,
        cell_height => SizeV * 4,
        sea_level => maps:get(<<"sea_level">>, Json),
        aquifers_enabled => maps:get(<<"aquifers_enabled">>, Json),
        ore_veins_enabled => maps:get(<<"ore_veins_enabled">>, Json),
        legacy_random_source => maps:get(<<"legacy_random_source">>, Json),
        disable_mob_generation => maps:get(<<"disable_mob_generation">>, Json),
        default_block => binary:copy(maps:get(<<"Name">>, DefaultBlockMap)),
        default_fluid => binary:copy(maps:get(<<"Name">>, DefaultFluidMap)),
        default_fluid_properties => FluidProps
    }}.

validate_overworld_settings(#{
    min_y := MinY,
    height := Height,
    size_horizontal := SizeH,
    size_vertical := SizeV,
    cell_width := CellW,
    cell_height := CellH
}) ->
    Valid =
        is_integer(MinY) andalso (MinY rem 16 =:= 0) andalso
        is_integer(Height) andalso (Height > 0) andalso (Height rem 16 =:= 0) andalso
        is_integer(SizeH) andalso (SizeH > 0) andalso
        is_integer(SizeV) andalso (SizeV > 0) andalso
        (CellW > 0) andalso (16 rem CellW =:= 0) andalso
        (CellH > 0) andalso (Height rem CellH =:= 0),
    case Valid of
        true ->
            ok;
        false ->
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
    Key = binary:copy(unicode:characters_to_binary("minecraft:" ++ normalize_slashes(Root))),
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

normalize_slashes(Str) ->
    [case C of $\\ -> $/; _ -> C end || C <- Str].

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
}, NoiseParams) ->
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
        noise_params = NoiseParams
    }.

resolve_block_or_throw(Name, Props) ->
    case wg_blocks:resolve_state_id(Name, Props) of
        {ok, StateId} ->
            StateId;
        {error, Reason} ->
            throw({invalid_config, {unknown_block_state, Name, Props, Reason}})
    end.
