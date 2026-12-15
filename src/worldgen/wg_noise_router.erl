-module(wg_noise_router).
-moduledoc """
Minecraft 26.2 `NoiseRouter` compiler and channel sampler.

Instantiates all 63 `NormalNoise` instances from `#wg_noise_params{}` using
vanilla positional hashing (`from_hash_of/2`) and compiles all 15
`noise_router` density channels through a shared `wg_density:compile_ctx()`
so shared `cache_once` / `cache_2d` / `flat_cache` subtrees deduplicate
their cache IDs across channels.
""".

-export_type([
    channel/0,
    climate_sample/0
]).

-export([
    build/5,
    build_with_env/5,
    sample_channel/5,
    sample_channel/6,
    sample_climate/4
]).

-type channel() ::
    barrier
    | fluid_level_floodedness
    | fluid_level_spread
    | lava
    | temperature
    | vegetation
    | continents
    | erosion
    | depth
    | ridges
    | preliminary_surface_level
    | final_density
    | vein_toggle
    | vein_ridged
    | vein_gap.

-type climate_sample() :: #{
    temperature := float(),
    vegetation := float(),
    continents := float(),
    erosion := float(),
    depth := float(),
    ridges := float()
}.

-doc """
Build a `#wg_noise_router{}` from seed, `legacy_random_source`, loaded
`#wg_noise_params{}`, loaded `wg_density` registry, and the `noise_router`
JSON map from `noise_settings/*.json`.
""".
-spec build(
    integer(),
    boolean(),
    #{binary() => #worldgen_records:wg_noise_params{}},
    wg_density:density_registry(),
    map()
) -> #worldgen_records:wg_noise_router{}.
build(Seed, LegacyRandomSource, NoiseParams, DensityRegistry, NoiseRouterJson) ->
    {Router, _PosFactory, _Noises} = build_with_env(
        Seed, LegacyRandomSource, NoiseParams, DensityRegistry, NoiseRouterJson
    ),
    Router.

-doc """
Build a `#wg_noise_router{}` and also return `{PosFactory, Noises}` so
downstream compilers (such as `wg_surface`) reuse the exact same seeded
63 `NormalNoise` instances without re-instantiating them.
""".
-spec build_with_env(
    integer(),
    boolean(),
    #{binary() => #worldgen_records:wg_noise_params{}},
    wg_density:density_registry(),
    map()
) -> {
    #worldgen_records:wg_noise_router{},
    wg_random:positional_factory(),
    #{binary() => wg_normal_noise:normal_noise()}
}.
build_with_env(Seed, LegacyRandomSource, NoiseParams, DensityRegistry, NoiseRouterJson)
  when is_integer(Seed), is_boolean(LegacyRandomSource),
       is_map(NoiseParams), is_map(DensityRegistry), is_map(NoiseRouterJson) ->
    RootRng = case LegacyRandomSource of
        true -> wg_random:legacy_from_seed(Seed);
        false -> wg_random:from_seed(Seed)
    end,
    {PosFactory, _} = wg_random:fork_positional(RootRng),
    Noises = instantiate_noises(Seed, LegacyRandomSource, PosFactory, NoiseParams),
    Ctx0 = wg_density:new_compile_ctx(#{
        noises => Noises,
        registry => DensityRegistry,
        pos_factory => PosFactory,
        seed => Seed,
        legacy_random_source => LegacyRandomSource
    }),
    {Barrier, Ctx1} = compile_channel(<<"barrier">>, NoiseRouterJson, Ctx0),
    {Floodedness, Ctx2} = compile_channel(<<"fluid_level_floodedness">>, NoiseRouterJson, Ctx1),
    {Spread, Ctx3} = compile_channel(<<"fluid_level_spread">>, NoiseRouterJson, Ctx2),
    {Lava, Ctx4} = compile_channel(<<"lava">>, NoiseRouterJson, Ctx3),
    {Temperature, Ctx5} = compile_channel(<<"temperature">>, NoiseRouterJson, Ctx4),
    {Vegetation, Ctx6} = compile_channel(<<"vegetation">>, NoiseRouterJson, Ctx5),
    {Continents, Ctx7} = compile_channel(<<"continents">>, NoiseRouterJson, Ctx6),
    {Erosion, Ctx8} = compile_channel(<<"erosion">>, NoiseRouterJson, Ctx7),
    {Depth, Ctx9} = compile_channel(<<"depth">>, NoiseRouterJson, Ctx8),
    {Ridges, Ctx10} = compile_channel(<<"ridges">>, NoiseRouterJson, Ctx9),
    {PrelimSurface, Ctx11} = compile_channel(<<"preliminary_surface_level">>, NoiseRouterJson, Ctx10),
    {FinalDensity, Ctx12} = compile_channel(<<"final_density">>, NoiseRouterJson, Ctx11),
    {VeinToggle, Ctx13} = compile_channel(<<"vein_toggle">>, NoiseRouterJson, Ctx12),
    {VeinRidged, Ctx14} = compile_channel(<<"vein_ridged">>, NoiseRouterJson, Ctx13),
    {VeinGap, _Ctx15} = compile_channel(<<"vein_gap">>, NoiseRouterJson, Ctx14),
    Router = #worldgen_records:wg_noise_router{
        seed = Seed,
        legacy_random_source = LegacyRandomSource,
        barrier = Barrier,
        fluid_level_floodedness = Floodedness,
        fluid_level_spread = Spread,
        lava = Lava,
        temperature = Temperature,
        vegetation = Vegetation,
        continents = Continents,
        erosion = Erosion,
        depth = Depth,
        ridges = Ridges,
        preliminary_surface_level = PrelimSurface,
        final_density = FinalDensity,
        vein_toggle = VeinToggle,
        vein_ridged = VeinRidged,
        vein_gap = VeinGap
    },
    {Router, PosFactory, Noises}.

-doc "Sample a single router channel at `{X, Y, Z}` using a fresh evaluation cache.".
-spec sample_channel(
    #worldgen_records:wg_noise_router{}, channel(), integer(), integer(), integer()
) -> float().
sample_channel(#worldgen_records:wg_noise_router{} = Router, Channel, X, Y, Z) ->
    {Val, _Cache} = sample_channel(Router, Channel, X, Y, Z, wg_density:new_cache()),
    Val.

-doc "Sample a single router channel at `{X, Y, Z}` threading a `wg_density:eval_cache()`.".
-spec sample_channel(
    #worldgen_records:wg_noise_router{},
    channel(),
    integer(),
    integer(),
    integer(),
    wg_density:eval_cache()
) -> {float(), wg_density:eval_cache()}.
sample_channel(#worldgen_records:wg_noise_router{} = Router, Channel, X, Y, Z, Cache) ->
    Ast = channel_ast(Router, Channel),
    wg_density:eval(Ast, X, Y, Z, Cache).

-doc "Sample all 6 biome climate channels at `{X, Y, Z}` sharing a single cache.".
-spec sample_climate(
    #worldgen_records:wg_noise_router{}, integer(), integer(), integer()
) -> climate_sample().
sample_climate(#worldgen_records:wg_noise_router{} = Router, X, Y, Z) ->
    Cache0 = wg_density:new_cache(),
    {Temp, Cache1} = sample_channel(Router, temperature, X, Y, Z, Cache0),
    {Veg, Cache2} = sample_channel(Router, vegetation, X, Y, Z, Cache1),
    {Cont, Cache3} = sample_channel(Router, continents, X, Y, Z, Cache2),
    {Eros, Cache4} = sample_channel(Router, erosion, X, Y, Z, Cache3),
    {Depth, Cache5} = sample_channel(Router, depth, X, Y, Z, Cache4),
    {Ridges, _Cache6} = sample_channel(Router, ridges, X, Y, Z, Cache5),
    #{
        temperature => Temp,
        vegetation => Veg,
        continents => Cont,
        erosion => Eros,
        depth => Depth,
        ridges => Ridges
    }.

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec instantiate_noises(
    integer(),
    boolean(),
    wg_random:positional_factory(),
    #{binary() => #worldgen_records:wg_noise_params{}}
) -> #{binary() => wg_normal_noise:normal_noise()}.
instantiate_noises(Seed, LegacyRandomSource, PosFactory, NoiseParams) ->
    maps:map(
        fun(Name, Params) ->
            case LegacyRandomSource andalso
                 (Name =:= <<"minecraft:temperature">> orelse Name =:= <<"minecraft:vegetation">>) of
                true ->
                    SeedOffset = case Name of
                        <<"minecraft:temperature">> -> 0;
                        <<"minecraft:vegetation">> -> 1
                    end,
                    {Noise, _} = wg_normal_noise:new_legacy(
                        wg_random:legacy_from_seed(Seed + SeedOffset),
                        Params
                    ),
                    Noise;
                false ->
                    NoiseRng = wg_random:from_hash_of(PosFactory, Name),
                    {Noise, _} = wg_normal_noise:new(NoiseRng, Params),
                    Noise
            end
        end,
        NoiseParams
    ).

-spec compile_channel(binary(), map(), wg_density:compile_ctx()) ->
    {wg_density:ast(), wg_density:compile_ctx()}.
compile_channel(ChannelKey, NoiseRouterJson, Ctx) ->
    case maps:find(ChannelKey, NoiseRouterJson) of
        {ok, ChannelJson} ->
            wg_density:compile(ChannelJson, Ctx);
        error ->
            error({missing_noise_router_channel, ChannelKey})
    end.

-spec channel_ast(#worldgen_records:wg_noise_router{}, channel()) -> wg_density:ast().
channel_ast(#worldgen_records:wg_noise_router{barrier = Ast}, barrier) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{fluid_level_floodedness = Ast}, fluid_level_floodedness) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{fluid_level_spread = Ast}, fluid_level_spread) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{lava = Ast}, lava) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{temperature = Ast}, temperature) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{vegetation = Ast}, vegetation) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{continents = Ast}, continents) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{erosion = Ast}, erosion) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{depth = Ast}, depth) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{ridges = Ast}, ridges) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{preliminary_surface_level = Ast}, preliminary_surface_level) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{final_density = Ast}, final_density) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{vein_toggle = Ast}, vein_toggle) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{vein_ridged = Ast}, vein_ridged) -> Ast;
channel_ast(#worldgen_records:wg_noise_router{vein_gap = Ast}, vein_gap) -> Ast.
