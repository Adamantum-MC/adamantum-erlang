-module(wg_noise_nif).
-moduledoc """
Optional C99 NIF accelerator conforming to `wg_noise_backend`.

Loads `priv/wg_noise_nif.so` on module load (falling back transparently to
pure-Erlang `wg_noise_chunk:evaluate_chunk/3` if the shared library is absent).
Caches compiled router resources per `{Seed, LegacyRandom, RouterHash}` in ETS
(`wg_noise_nif_routers`) and executes grid evaluation on a dirty CPU scheduler.
""".
-behaviour(wg_noise_backend).

-on_load(init_nif/0).

-export([
    evaluate_chunk/3,
    is_nif_loaded/0,
    compile_router_nif/1,
    eval_chunk_nif/10
]).

-define(PT_LOADED_KEY, {wg_noise_nif, loaded}).
-define(ROUTER_ETS, wg_noise_nif_routers).

%%====================================================================
%% NIF Initialization
%%====================================================================

-doc false.
-spec init_nif() -> ok.
init_nif() ->
    SoBase = find_so_path(),
    case erlang:load_nif(SoBase, 0) of
        ok ->
            persistent_term:put(?PT_LOADED_KEY, true),
            ok;
        {error, {reload, _}} ->
            persistent_term:put(?PT_LOADED_KEY, true),
            ok;
        {error, _Reason} ->
            persistent_term:put(?PT_LOADED_KEY, false),
            ok
    end.

-doc "Return `true` when the native C NIF library `priv/wg_noise_nif.so` is loaded.".
-spec is_nif_loaded() -> boolean().
is_nif_loaded() ->
    persistent_term:get(?PT_LOADED_KEY, false) =:= true.

%%====================================================================
%% wg_noise_backend Callback
%%====================================================================

-doc "Evaluate chunk density grid and aquifer/ore-vein inputs using the native C NIF (or fallback).".
-spec evaluate_chunk(#worldgen_records:wg_seed_config{}, integer(), integer()) ->
    {#worldgen_records:wg_density_grid{}, #worldgen_records:wg_aquifer_inputs{}}.
evaluate_chunk(
    #worldgen_records:wg_seed_config{noise_router = undefined} = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    wg_noise_chunk:evaluate_chunk(SeedConfig, ChunkX, ChunkZ);
evaluate_chunk(
    #worldgen_records:wg_seed_config{
        min_y = MinY,
        height = Height,
        cell_width = CellW,
        cell_height = CellH,
        aquifers_enabled = AquifersEnabled,
        ore_veins_enabled = OreVeinsEnabled,
        noise_router = #worldgen_records:wg_noise_router{} = Router
    } = SeedConfig,
    ChunkX,
    ChunkZ
) ->
    case is_nif_loaded() of
        false ->
            wg_noise_chunk:evaluate_chunk(SeedConfig, ChunkX, ChunkZ);
        true ->
            RouterRes = get_or_compile_router(Router),
            {CellXZ, CellY, CornerXZ, CornerY} = wg_noise_backend:grid_dimensions(SeedConfig),
            {
                FinalDensity,
                PrelimSurface,
                Barrier,
                Floodedness,
                Spread,
                Lava,
                VeinToggle,
                VeinRidged,
                VeinGap
            } = eval_chunk_nif(
                RouterRes,
                ChunkX * 16,
                ChunkZ * 16,
                CornerXZ,
                CornerY,
                MinY,
                CellW,
                CellH,
                AquifersEnabled,
                OreVeinsEnabled
            ),
            Grid = #worldgen_records:wg_density_grid{
                chunk_x = ChunkX,
                chunk_z = ChunkZ,
                min_y = MinY,
                height = Height,
                cell_width = CellW,
                cell_height = CellH,
                cell_count_xz = CellXZ,
                cell_count_y = CellY,
                corner_count_xz = CornerXZ,
                corner_count_y = CornerY,
                final_density = FinalDensity,
                preliminary_surface_level = PrelimSurface
            },
            AquiferInputs = #worldgen_records:wg_aquifer_inputs{
                chunk_x = ChunkX,
                chunk_z = ChunkZ,
                barrier = Barrier,
                fluid_level_floodedness = Floodedness,
                fluid_level_spread = Spread,
                lava = Lava,
                vein_toggle = VeinToggle,
                vein_ridged = VeinRidged,
                vein_gap = VeinGap
            },
            {Grid, AquiferInputs}
    end.

%%====================================================================
%% NIF Stubs
%%====================================================================

-doc false.
-spec compile_router_nif(tuple()) -> {ok, reference()}.
compile_router_nif(_RouterTuple) ->
    erlang:nif_error(nif_not_loaded).

-doc false.
-spec eval_chunk_nif(
    reference(),
    integer(), integer(),
    pos_integer(), pos_integer(),
    integer(), pos_integer(), pos_integer(),
    boolean(), boolean()
) -> {binary(), binary(), binary(), binary(), binary(), binary(), binary(), binary(), binary()}.
eval_chunk_nif(_Res, _BaseX, _BaseZ, _CornerXZ, _CornerY, _MinY, _CellW, _CellH, _AqEn, _VeinEn) ->
    erlang:nif_error(nif_not_loaded).

%%====================================================================
%% Internal Helpers
%%====================================================================

find_so_path() ->
    case code:priv_dir(adamantum) of
        {error, bad_name} ->
            "priv/wg_noise_nif";
        PrivDir ->
            Candidate = filename:join(PrivDir, "wg_noise_nif"),
            case filelib:is_file(Candidate ++ ".so") of
                true -> Candidate;
                false -> "priv/wg_noise_nif"
            end
    end.

get_or_compile_router(
    #worldgen_records:wg_noise_router{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        final_density = FinalAst,
        preliminary_surface_level = PrelimAst,
        barrier = BarrierAst,
        fluid_level_floodedness = FloodAst,
        fluid_level_spread = SpreadAst,
        lava = LavaAst,
        vein_toggle = VeinToggleAst,
        vein_ridged = VeinRidgedAst,
        vein_gap = VeinGapAst
    }
) ->
    ensure_router_ets(),
    Key = {Seed, LegacyRandom, ast_head_sig(FinalAst), ast_head_sig(PrelimAst)},
    case ets:lookup(?ROUTER_ETS, Key) of
        [{Key, Res}] ->
            Res;
        [] ->
            Tuple = {
                serialize_ast(FinalAst),
                serialize_ast(PrelimAst),
                serialize_ast(BarrierAst),
                serialize_ast(FloodAst),
                serialize_ast(SpreadAst),
                serialize_ast(LavaAst),
                serialize_ast(VeinToggleAst),
                serialize_ast(VeinRidgedAst),
                serialize_ast(VeinGapAst)
            },
            {ok, Res} = compile_router_nif(Tuple),
            ets:insert(?ROUTER_ETS, {Key, Res}),
            Res
    end.

ast_head_sig({const, V}) -> {const, V};
ast_head_sig(T) when is_tuple(T) -> element(1, T);
ast_head_sig(_) -> other.

ensure_router_ets() ->
    case ets:info(?ROUTER_ETS, name) of
        undefined ->
            try
                ets:new(?ROUTER_ETS, [named_table, public, set, {read_concurrency, true}])
            catch
                error:badarg -> ?ROUTER_ETS
            end;
        _ ->
            ?ROUTER_ETS
    end.

serialize_ast({const, V}) ->
    {const, V};
serialize_ast({Op, A, B})
  when Op =:= add; Op =:= mul; Op =:= min; Op =:= max ->
    {Op, serialize_ast(A), serialize_ast(B)};
serialize_ast({Op, A})
  when Op =:= abs; Op =:= square; Op =:= cube;
       Op =:= half_negative; Op =:= quarter_negative;
       Op =:= squeeze; Op =:= invert ->
    {Op, serialize_ast(A)};
serialize_ast({clamp, A, MinV, MaxV}) ->
    {clamp, serialize_ast(A), MinV, MaxV};
serialize_ast({y_clamped_gradient, FromY, ToY, FromV, ToV}) ->
    {y_clamped_gradient, FromY, ToY, FromV, ToV};
serialize_ast({range_choice, InAst, MinInc, MaxExc, InRangeAst, OutRangeAst}) ->
    {range_choice, serialize_ast(InAst), MinInc, MaxExc, serialize_ast(InRangeAst), serialize_ast(OutRangeAst)};
serialize_ast({interval_select, InAst, Thresholds, Functions}) ->
    {interval_select, serialize_ast(InAst), Thresholds,
     list_to_tuple([serialize_ast(F) || F <- tuple_to_list(Functions)])};
serialize_ast({noise, Noise, XZScale, YScale}) ->
    {noise, wg_normal_noise:to_nif_term(Noise), XZScale, YScale};
serialize_ast({shifted_noise, Noise, SX, SY, SZ, XZScale, YScale}) ->
    {shifted_noise, wg_normal_noise:to_nif_term(Noise),
     serialize_ast(SX), serialize_ast(SY), serialize_ast(SZ), XZScale, YScale};
serialize_ast({shift_a, Noise}) ->
    {shift_a, wg_normal_noise:to_nif_term(Noise)};
serialize_ast({shift_b, Noise}) ->
    {shift_b, wg_normal_noise:to_nif_term(Noise)};
serialize_ast({old_blended_noise, Blended}) ->
    {old_blended_noise, wg_blended_noise:to_nif_term(Blended)};
serialize_ast({spline, CoordAst, Locs, Vals, Derivs}) ->
    {spline, serialize_ast(CoordAst), Locs,
     list_to_tuple([serialize_spline_val(V) || V <- tuple_to_list(Vals)]), Derivs};
serialize_ast({find_top_surface, DensityAst, UpperAst, LowerAst, CellH}) ->
    {find_top_surface, serialize_ast(DensityAst), serialize_ast(UpperAst), serialize_ast(LowerAst), CellH};
serialize_ast({CacheKind, Id, InnerAst})
  when CacheKind =:= flat_cache; CacheKind =:= cache_2d; CacheKind =:= cache_once ->
    {CacheKind, Id, serialize_ast(InnerAst)}.

serialize_spline_val({const, V}) ->
    {const, V};
serialize_spline_val({nested, CoordAst, Locs, Vals, Derivs}) ->
    {nested, serialize_ast(CoordAst), Locs,
     list_to_tuple([serialize_spline_val(V) || V <- tuple_to_list(Vals)]), Derivs}.
