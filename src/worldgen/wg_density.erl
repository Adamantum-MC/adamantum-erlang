-module(wg_density).
-moduledoc """
Minecraft 26.2 density function registry loader, AST compiler, and evaluator.

Loads all JSON definitions under `registry/worldgen/density_function/`,
compiles all 30 Minecraft 26.2 density node types with constant folding,
identity simplification, cycle detection, and cache-ID deduplication, and
evaluates compiled ASTs with per-point (`cache_once`) and column (`cache_2d`
/ `flat_cache`) caching.
""".

-export_type([
    ast/0,
    density_registry/0,
    compile_ctx/0,
    eval_cache/0
]).

-export([
    load_registry/1,
    new_compile_ctx/1,
    compile/2,
    new_cache/0,
    eval/4,
    eval/5,
    is_y_independent/1
]).

-type density_registry() :: #{binary() => term()}.

-type cache_2d_map() :: #{{non_neg_integer(), integer(), integer()} => float()}.
-type point_cache_map() :: #{non_neg_integer() => float()}.

-record #eval_cache{
    last_pos = undefined :: undefined | {integer(), integer(), integer()},
    cache_2d = #{} :: cache_2d_map(),
    point_cache = #{} :: point_cache_map()
}.

-type eval_cache() :: #eval_cache{}.

-type spline_point_val() ::
    {const, float()}
    | {nested, ast(), tuple(), tuple(), tuple()}.

-type ast() ::
    {const, float()}
    | {add, ast(), ast()}
    | {mul, ast(), ast()}
    | {min, ast(), ast()}
    | {max, ast(), ast()}
    | {abs, ast()}
    | {square, ast()}
    | {cube, ast()}
    | {half_negative, ast()}
    | {quarter_negative, ast()}
    | {squeeze, ast()}
    | {invert, ast()}
    | {clamp, ast(), float(), float()}
    | {y_clamped_gradient, integer(), integer(), float(), float()}
    | {range_choice, ast(), float(), float(), ast(), ast()}
    | {interval_select, ast(), tuple(), tuple()}
    | {noise, wg_normal_noise:normal_noise(), float(), float()}
    | {shifted_noise, wg_normal_noise:normal_noise(), ast(), ast(), ast(), float(), float()}
    | {shift_a, wg_normal_noise:normal_noise()}
    | {shift_b, wg_normal_noise:normal_noise()}
    | {old_blended_noise, wg_blended_noise:blended_noise()}
    | {spline, ast(), tuple(), tuple(), tuple()}
    | {find_top_surface, ast(), ast(), ast(), pos_integer()}
    | {flat_cache, non_neg_integer(), ast()}
    | {cache_2d, non_neg_integer(), ast()}
    | {cache_once, non_neg_integer(), ast()}.

-record #compile_ctx{
    noises :: #{binary() => wg_normal_noise:normal_noise()},
    registry :: density_registry(),
    pos_factory :: wg_random:positional_factory(),
    seed :: integer(),
    legacy_random_source :: boolean(),
    cache_ids = #{} :: #{{atom(), ast()} => non_neg_integer()},
    next_cache_id = 0 :: non_neg_integer(),
    compiled_refs = #{} :: #{binary() => ast()}
}.

-type compile_ctx() :: #compile_ctx{}.

%%====================================================================
%% Registry Loading & Compilation Context
%%====================================================================

-doc """
Recursively load all `.json` density functions under `Dir`, keyed by
`<<"minecraft:<rel_path_without_ext>">>`.
""".
-spec load_registry(file:filename_all()) -> density_registry().
load_registry(Dir) ->
    case filelib:is_dir(Dir) of
        false ->
            error({read_density_dir_failed, Dir, enoent});
        true ->
            Files = find_json_files(Dir),
            lists:foldl(
                fun(FilePath, Acc) ->
                    {Key, JsonVal} = load_single_density_file(FilePath, Dir),
                    Acc#{Key => JsonVal}
                end,
                #{},
                Files
            )
    end.

-doc """
Create a compiler context from `#{noises := ..., registry := ..., ...}`.
Optional keys: `pos_factory`, `seed`, `legacy_random_source`.
""".
-spec new_compile_ctx(map()) -> compile_ctx().
new_compile_ctx(Opts) when is_map(Opts) ->
    Noises = case Opts of
        #{noises := N} when is_map(N) -> N;
        _ -> #{}
    end,
    Registry = case Opts of
        #{registry := R} when is_map(R) -> R;
        _ -> #{}
    end,
    Seed = case Opts of
        #{seed := S} when is_integer(S) -> S;
        _ -> 0
    end,
    Legacy = case Opts of
        #{legacy_random_source := L} when is_boolean(L) -> L;
        _ -> false
    end,
    PosFactory = case Opts of
        #{pos_factory := PF} ->
            PF;
        _ ->
            RootRng = case Legacy of
                true -> wg_random:legacy_from_seed(Seed);
                false -> wg_random:from_seed(Seed)
            end,
            {PF, _} = wg_random:fork_positional(RootRng),
            PF
    end,
    #compile_ctx{
        noises = Noises,
        registry = Registry,
        pos_factory = PosFactory,
        seed = Seed,
        legacy_random_source = Legacy
    }.

-doc "Compile a density function JSON term (number, reference, or node map) into an AST.".
-spec compile(term(), compile_ctx()) -> {ast(), compile_ctx()}.
compile(Json, #compile_ctx{} = Ctx) ->
    compile_node(Json, #{}, Ctx).

%%====================================================================
%% Evaluation API
%%====================================================================

-doc "Allocate a fresh runtime evaluation cache.".
-spec new_cache() -> eval_cache().
new_cache() ->
    #eval_cache{}.

-doc "Evaluate an AST at integer block coordinates `{X, Y, Z}` with a temporary cache.".
-spec eval(ast(), integer(), integer(), integer()) -> float().
eval(Ast, X, Y, Z) ->
    {Val, _Cache} = eval(Ast, X, Y, Z, new_cache()),
    Val.

-doc """
Evaluate an AST at integer block coordinates `{X, Y, Z}` threading an
`eval_cache()`. Resets per-point `cache_once` entries when `{X, Y, Z}`
changes while preserving `cache_2d` / `flat_cache` entries.
""".
-spec eval(ast(), integer(), integer(), integer(), eval_cache()) -> {float(), eval_cache()}.
eval(Ast, X, Y, Z, #eval_cache{last_pos = LastPos, cache_2d = Cache2D, point_cache = PointCache0}) ->
    PointCache = case LastPos of
        {X, Y, Z} -> PointCache0;
        _ -> #{}
    end,
    {Val, Cache2D1, PointCache1} = eval_node(Ast, X, Y, Z, Cache2D, PointCache),
    {Val, #eval_cache{
        last_pos = {X, Y, Z},
        cache_2d = Cache2D1,
        point_cache = PointCache1
    }}.

-doc "Return `true` when a compiled density AST evaluates identically for all `Y` at a given `{X, Z}`.".
-spec is_y_independent(ast()) -> boolean().
is_y_independent({const, _}) -> true;
is_y_independent({flat_cache, _, _}) -> true;
is_y_independent({cache_2d, _, _}) -> true;
is_y_independent({shift_a, _}) -> true;
is_y_independent({shift_b, _}) -> true;
is_y_independent({find_top_surface, _, _, _, _}) -> true;
is_y_independent({y_clamped_gradient, _, _, _, _}) -> false;
is_y_independent({old_blended_noise, _}) -> false;
is_y_independent({noise, _, _, YScale}) -> YScale == 0.0;
is_y_independent({shifted_noise, _, SX, SY, SZ, _, YScale}) ->
    YScale == 0.0 andalso is_y_independent(SX) andalso is_y_independent(SY) andalso is_y_independent(SZ);
is_y_independent({add, A, B}) -> is_y_independent(A) andalso is_y_independent(B);
is_y_independent({mul, A, B}) -> is_y_independent(A) andalso is_y_independent(B);
is_y_independent({min, A, B}) -> is_y_independent(A) andalso is_y_independent(B);
is_y_independent({max, A, B}) -> is_y_independent(A) andalso is_y_independent(B);
is_y_independent({abs, A}) -> is_y_independent(A);
is_y_independent({square, A}) -> is_y_independent(A);
is_y_independent({cube, A}) -> is_y_independent(A);
is_y_independent({half_negative, A}) -> is_y_independent(A);
is_y_independent({quarter_negative, A}) -> is_y_independent(A);
is_y_independent({squeeze, A}) -> is_y_independent(A);
is_y_independent({invert, A}) -> is_y_independent(A);
is_y_independent({clamp, A, _, _}) -> is_y_independent(A);
is_y_independent({cache_once, _, A}) -> is_y_independent(A);
is_y_independent({range_choice, In, _, _, A, B}) ->
    is_y_independent(In) andalso is_y_independent(A) andalso is_y_independent(B);
is_y_independent({interval_select, In, _, Funs}) ->
    is_y_independent(In) andalso lists:all(fun is_y_independent/1, tuple_to_list(Funs));
is_y_independent({spline, Coord, _, Vals, _}) ->
    is_y_independent(Coord) andalso lists:all(fun is_spline_val_y_independent/1, tuple_to_list(Vals)).

-spec is_spline_val_y_independent(spline_point_val()) -> boolean().
is_spline_val_y_independent({const, _}) -> true;
is_spline_val_y_independent({nested, Coord, _, Vals, _}) ->
    is_y_independent(Coord) andalso lists:all(fun is_spline_val_y_independent/1, tuple_to_list(Vals)).

%%====================================================================
%% Compiler Internals
%%====================================================================

-spec compile_node(term(), #{binary() => true}, compile_ctx()) -> {ast(), compile_ctx()}.
compile_node(Num, _Visiting, Ctx) when is_number(Num) ->
    {{const, float(Num)}, Ctx};
compile_node(Ref, Visiting, #compile_ctx{compiled_refs = CompiledRefs, registry = Registry} = Ctx)
  when is_binary(Ref) ->
    case maps:find(Ref, CompiledRefs) of
        {ok, Ast} ->
            {Ast, Ctx};
        error ->
            case maps:is_key(Ref, Visiting) of
                true ->
                    error({density_function_cycle, Ref});
                false ->
                    case maps:find(Ref, Registry) of
                        error ->
                            error({unknown_density_function, Ref});
                        {ok, DefJson} ->
                            Visiting1 = Visiting#{Ref => true},
                            {Ast, Ctx1} = compile_node(DefJson, Visiting1, Ctx),
                            #compile_ctx{compiled_refs = Refs1} = Ctx1,
                            {Ast, Ctx1#compile_ctx{compiled_refs = Refs1#{Ref => Ast}}}
                    end
            end
    end;
compile_node(#{<<"type">> := Type} = Node, Visiting, Ctx) when is_binary(Type) ->
    compile_typed_node(Type, Node, Visiting, Ctx);
compile_node(Other, _Visiting, _Ctx) ->
    error({invalid_density_node, Other}).

-spec compile_typed_node(binary(), map(), #{binary() => true}, compile_ctx()) ->
    {ast(), compile_ctx()}.
compile_typed_node(<<"minecraft:constant">>, #{<<"argument">> := V}, _Visiting, Ctx)
  when is_number(V) ->
    {{const, float(V)}, Ctx};

compile_typed_node(<<"minecraft:blend_alpha">>, _Node, _Visiting, Ctx) ->
    {{const, 1.0}, Ctx};

compile_typed_node(<<"minecraft:blend_offset">>, _Node, _Visiting, Ctx) ->
    {{const, 0.0}, Ctx};

compile_typed_node(<<"minecraft:end_islands">>, _Node, _Visiting, Ctx) ->
    {{const, 0.0}, Ctx};

compile_typed_node(<<"minecraft:blend_density">>, #{<<"argument">> := Arg}, Visiting, Ctx) ->
    compile_node(Arg, Visiting, Ctx);

compile_typed_node(<<"minecraft:add">>, #{<<"argument1">> := A1, <<"argument2">> := A2}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(A1, Visiting, Ctx0),
    {Ast2, Ctx2} = compile_node(A2, Visiting, Ctx1),
    {simplify_add(Ast1, Ast2), Ctx2};

compile_typed_node(<<"minecraft:mul">>, #{<<"argument1">> := A1, <<"argument2">> := A2}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(A1, Visiting, Ctx0),
    {Ast2, Ctx2} = compile_node(A2, Visiting, Ctx1),
    {simplify_mul(Ast1, Ast2), Ctx2};

compile_typed_node(<<"minecraft:min">>, #{<<"argument1">> := A1, <<"argument2">> := A2}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(A1, Visiting, Ctx0),
    {Ast2, Ctx2} = compile_node(A2, Visiting, Ctx1),
    Ast = case {Ast1, Ast2} of
        {{const, V1}, {const, V2}} -> {const, min(V1, V2)};
        _ -> {min, Ast1, Ast2}
    end,
    {Ast, Ctx2};

compile_typed_node(<<"minecraft:max">>, #{<<"argument1">> := A1, <<"argument2">> := A2}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(A1, Visiting, Ctx0),
    {Ast2, Ctx2} = compile_node(A2, Visiting, Ctx1),
    Ast = case {Ast1, Ast2} of
        {{const, V1}, {const, V2}} -> {const, max(V1, V2)};
        _ -> {max, Ast1, Ast2}
    end,
    {Ast, Ctx2};

compile_typed_node(<<"minecraft:abs">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, abs(V)};
        _ -> {abs, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:square">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, V * V};
        _ -> {square, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:cube">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, V * V * V};
        _ -> {cube, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:half_negative">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, apply_half_negative(V)};
        _ -> {half_negative, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:quarter_negative">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, apply_quarter_negative(V)};
        _ -> {quarter_negative, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:squeeze">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, apply_squeeze(V)};
        _ -> {squeeze, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:invert">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {Ast1, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, apply_invert(V)};
        _ -> {invert, Ast1}
    end,
    {Ast, Ctx1};

compile_typed_node(<<"minecraft:clamp">>, #{<<"input">> := In, <<"min">> := MinV, <<"max">> := MaxV}, Visiting, Ctx0)
  when is_number(MinV), is_number(MaxV) ->
    MinF = float(MinV),
    MaxF = float(MaxV),
    {Ast1, Ctx1} = compile_node(In, Visiting, Ctx0),
    Ast = case Ast1 of
        {const, V} -> {const, apply_clamp(V, MinF, MaxF)};
        _ -> {clamp, Ast1, MinF, MaxF}
    end,
    {Ast, Ctx1};

compile_typed_node(
    <<"minecraft:y_clamped_gradient">>,
    #{<<"from_y">> := FromY, <<"to_y">> := ToY, <<"from_value">> := FromVal, <<"to_value">> := ToVal},
    _Visiting,
    Ctx
) when is_integer(FromY), is_integer(ToY), is_number(FromVal), is_number(ToVal) ->
    {{y_clamped_gradient, FromY, ToY, float(FromVal), float(ToVal)}, Ctx};

compile_typed_node(
    <<"minecraft:range_choice">>,
    #{
        <<"input">> := In,
        <<"min_inclusive">> := MinInc,
        <<"max_exclusive">> := MaxExc,
        <<"when_in_range">> := InRange,
        <<"when_out_of_range">> := OutRange
    },
    Visiting,
    Ctx0
) when is_number(MinInc), is_number(MaxExc) ->
    MinF = float(MinInc),
    MaxF = float(MaxExc),
    {InAst, Ctx1} = compile_node(In, Visiting, Ctx0),
    {InRangeAst, Ctx2} = compile_node(InRange, Visiting, Ctx1),
    {OutRangeAst, Ctx3} = compile_node(OutRange, Visiting, Ctx2),
    Ast = case InAst of
        {const, V} when V >= MinF, V < MaxF -> InRangeAst;
        {const, _} -> OutRangeAst;
        _ -> {range_choice, InAst, MinF, MaxF, InRangeAst, OutRangeAst}
    end,
    {Ast, Ctx3};

compile_typed_node(
    <<"minecraft:interval_select">>,
    #{<<"input">> := In, <<"thresholds">> := Thresholds, <<"functions">> := Functions},
    Visiting,
    Ctx0
) when is_list(Thresholds), is_list(Functions), length(Functions) =:= length(Thresholds) + 1 ->
    FloatThresholds = [float(T) || T <- Thresholds],
    {InAst, Ctx1} = compile_node(In, Visiting, Ctx0),
    {FuncAsts, Ctx2} = compile_list(Functions, Visiting, Ctx1, []),
    ThresholdTuple = list_to_tuple(FloatThresholds),
    FuncTuple = list_to_tuple(FuncAsts),
    Ast = case InAst of
        {const, V} ->
            Idx = select_interval_idx(V, ThresholdTuple, 1, tuple_size(ThresholdTuple)),
            element(Idx, FuncTuple);
        _ ->
            {interval_select, InAst, ThresholdTuple, FuncTuple}
    end,
    {Ast, Ctx2};

compile_typed_node(
    <<"minecraft:noise">>,
    #{<<"noise">> := NoiseName, <<"xz_scale">> := XZScale, <<"y_scale">> := YScale},
    _Visiting,
    Ctx
) when is_binary(NoiseName), is_number(XZScale), is_number(YScale) ->
    Noise = lookup_noise(NoiseName, Ctx),
    {{noise, Noise, float(XZScale), float(YScale)}, Ctx};

compile_typed_node(
    <<"minecraft:shifted_noise">>,
    #{
        <<"noise">> := NoiseName,
        <<"shift_x">> := ShiftX,
        <<"shift_y">> := ShiftY,
        <<"shift_z">> := ShiftZ,
        <<"xz_scale">> := XZScale,
        <<"y_scale">> := YScale
    },
    Visiting,
    Ctx0
) when is_binary(NoiseName), is_number(XZScale), is_number(YScale) ->
    Noise = lookup_noise(NoiseName, Ctx0),
    {SX, Ctx1} = compile_node(ShiftX, Visiting, Ctx0),
    {SY, Ctx2} = compile_node(ShiftY, Visiting, Ctx1),
    {SZ, Ctx3} = compile_node(ShiftZ, Visiting, Ctx2),
    {{shifted_noise, Noise, SX, SY, SZ, float(XZScale), float(YScale)}, Ctx3};

compile_typed_node(<<"minecraft:shift_a">>, #{<<"argument">> := NoiseName}, _Visiting, Ctx)
  when is_binary(NoiseName) ->
    Noise = lookup_noise(NoiseName, Ctx),
    {{shift_a, Noise}, Ctx};

compile_typed_node(<<"minecraft:shift_b">>, #{<<"argument">> := NoiseName}, _Visiting, Ctx)
  when is_binary(NoiseName) ->
    Noise = lookup_noise(NoiseName, Ctx),
    {{shift_b, Noise}, Ctx};

compile_typed_node(
    <<"minecraft:old_blended_noise">>,
    #{
        <<"xz_scale">> := XZScale,
        <<"y_scale">> := YScale,
        <<"xz_factor">> := XZFactor,
        <<"y_factor">> := YFactor,
        <<"smear_scale_multiplier">> := SmearMult
    },
    _Visiting,
    #compile_ctx{pos_factory = PosFactory, seed = Seed, legacy_random_source = Legacy} = Ctx
) when is_number(XZScale), is_number(YScale), is_number(XZFactor),
       is_number(YFactor), is_number(SmearMult) ->
    TerrainRng = case Legacy of
        true -> wg_random:legacy_from_seed(Seed);
        false -> wg_random:from_hash_of(PosFactory, <<"minecraft:terrain">>)
    end,
    {Blended, _} = wg_blended_noise:new(
        TerrainRng,
        float(XZScale),
        float(YScale),
        float(XZFactor),
        float(YFactor),
        float(SmearMult)
    ),
    {{old_blended_noise, Blended}, Ctx};

compile_typed_node(<<"minecraft:spline">>, #{<<"spline">> := SplineObj}, Visiting, Ctx0)
  when is_map(SplineObj) ->
    compile_spline_obj(SplineObj, Visiting, Ctx0);

compile_typed_node(
    <<"minecraft:find_top_surface">>,
    #{
        <<"density">> := DensityJson,
        <<"upper_bound">> := UpperJson,
        <<"lower_bound">> := LowerJson,
        <<"cell_height">> := CellH
    },
    Visiting,
    Ctx0
) when is_integer(CellH), CellH > 0 ->
    {DensityAst, Ctx1} = compile_node(DensityJson, Visiting, Ctx0),
    {UpperAst, Ctx2} = compile_node(UpperJson, Visiting, Ctx1),
    {LowerAst, Ctx3} = compile_node(LowerJson, Visiting, Ctx2),
    {{find_top_surface, DensityAst, UpperAst, LowerAst, CellH}, Ctx3};

compile_typed_node(<<"minecraft:flat_cache">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {InnerAst, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    wrap_cached(flat_cache, InnerAst, Ctx1);

compile_typed_node(<<"minecraft:cache_2d">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {InnerAst, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    wrap_cached(cache_2d, InnerAst, Ctx1);

compile_typed_node(<<"minecraft:cache_once">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    {InnerAst, Ctx1} = compile_node(Arg, Visiting, Ctx0),
    wrap_cached(cache_once, InnerAst, Ctx1);

compile_typed_node(<<"minecraft:interpolated">>, #{<<"argument">> := Arg}, Visiting, Ctx0) ->
    compile_node(Arg, Visiting, Ctx0);

compile_typed_node(Type, Node, _Visiting, _Ctx) ->
    error({unsupported_density_node, Type, Node}).

-spec compile_list([term()], #{binary() => true}, compile_ctx(), [ast()]) ->
    {[ast()], compile_ctx()}.
compile_list([], _Visiting, Ctx, Acc) ->
    {lists:reverse(Acc), Ctx};
compile_list([Item | Rest], Visiting, Ctx0, Acc) ->
    {Ast, Ctx1} = compile_node(Item, Visiting, Ctx0),
    compile_list(Rest, Visiting, Ctx1, [Ast | Acc]).

-spec compile_spline_obj(map(), #{binary() => true}, compile_ctx()) -> {ast(), compile_ctx()}.
compile_spline_obj(#{<<"coordinate">> := CoordJson, <<"points">> := PointsJson}, Visiting, Ctx0)
  when is_list(PointsJson), length(PointsJson) >= 1 ->
    {CoordAst, Ctx1} = compile_node(CoordJson, Visiting, Ctx0),
    {CompiledPoints, Ctx2} = compile_spline_points(PointsJson, Visiting, Ctx1, []),
    SortedPoints = lists:keysort(1, CompiledPoints),
    Locs = list_to_tuple([Loc || {Loc, _Val, _Deriv} <- SortedPoints]),
    Vals = list_to_tuple([Val || {_Loc, Val, _Deriv} <- SortedPoints]),
    Derivs = list_to_tuple([Deriv || {_Loc, _Val, Deriv} <- SortedPoints]),
    {{spline, CoordAst, Locs, Vals, Derivs}, Ctx2}.

-spec compile_spline_points([term()], #{binary() => true}, compile_ctx(), [{float(), spline_point_val(), float()}]) ->
    {[{float(), spline_point_val(), float()}], compile_ctx()}.
compile_spline_points([], _Visiting, Ctx, Acc) ->
    {lists:reverse(Acc), Ctx};
compile_spline_points(
    [#{<<"location">> := Loc, <<"value">> := ValJson, <<"derivative">> := Deriv} | Rest],
    Visiting,
    Ctx0,
    Acc
) when is_number(Loc), is_number(Deriv) ->
    {CompiledVal, Ctx1} = compile_spline_val(ValJson, Visiting, Ctx0),
    compile_spline_points(Rest, Visiting, Ctx1, [{float(Loc), CompiledVal, float(Deriv)} | Acc]).

-spec compile_spline_val(term(), #{binary() => true}, compile_ctx()) ->
    {spline_point_val(), compile_ctx()}.
compile_spline_val(V, _Visiting, Ctx) when is_number(V) ->
    {{const, float(V)}, Ctx};
compile_spline_val(SplineObj, Visiting, Ctx0) when is_map(SplineObj) ->
    {{spline, CoordAst, Locs, Vals, Derivs}, Ctx1} = compile_spline_obj(SplineObj, Visiting, Ctx0),
    {{nested, CoordAst, Locs, Vals, Derivs}, Ctx1}.

-spec wrap_cached(flat_cache | cache_2d | cache_once, ast(), compile_ctx()) ->
    {ast(), compile_ctx()}.
wrap_cached(_Kind, {const, _} = ConstAst, Ctx) ->
    {ConstAst, Ctx};
wrap_cached(Kind, InnerAst, #compile_ctx{cache_ids = CacheIds, next_cache_id = NextId} = Ctx) ->
    Key = {Kind, InnerAst},
    case maps:find(Key, CacheIds) of
        {ok, ExistingId} ->
            {make_cache_ast(Kind, ExistingId, InnerAst), Ctx};
        error ->
            Ctx1 = Ctx#compile_ctx{
                cache_ids = CacheIds#{Key => NextId},
                next_cache_id = NextId + 1
            },
            {make_cache_ast(Kind, NextId, InnerAst), Ctx1}
    end.

-spec make_cache_ast(flat_cache | cache_2d | cache_once, non_neg_integer(), ast()) -> ast().
make_cache_ast(flat_cache, Id, Inner) -> {flat_cache, Id, Inner};
make_cache_ast(cache_2d, Id, Inner) -> {cache_2d, Id, Inner};
make_cache_ast(cache_once, Id, Inner) -> {cache_once, Id, Inner}.

-spec lookup_noise(binary(), compile_ctx()) -> wg_normal_noise:normal_noise().
lookup_noise(NoiseName, #compile_ctx{noises = Noises}) ->
    case maps:find(NoiseName, Noises) of
        {ok, Noise} -> Noise;
        error -> error({unknown_noise, NoiseName})
    end.

-spec simplify_add(ast(), ast()) -> ast().
simplify_add({const, V1}, {const, V2}) ->
    {const, V1 + V2};
simplify_add({const, Z}, Ast) when Z == 0.0 ->
    Ast;
simplify_add(Ast, {const, Z}) when Z == 0.0 ->
    Ast;
simplify_add(Ast1, Ast2) ->
    {add, Ast1, Ast2}.

-spec simplify_mul(ast(), ast()) -> ast().
simplify_mul({const, V1}, {const, V2}) ->
    {const, V1 * V2};
simplify_mul({const, Z}, _Ast) when Z == 0.0 ->
    {const, 0.0};
simplify_mul(_Ast, {const, Z}) when Z == 0.0 ->
    {const, 0.0};
simplify_mul({const, One}, Ast) when One == 1.0 ->
    Ast;
simplify_mul(Ast, {const, One}) when One == 1.0 ->
    Ast;
simplify_mul(Ast1, Ast2) ->
    {mul, Ast1, Ast2}.

%%====================================================================
%% Evaluator Internals
%%====================================================================

-compile({inline, [
    apply_half_negative/1,
    apply_quarter_negative/1,
    apply_squeeze/1,
    apply_invert/1,
    apply_clamp/3
]}).

-spec eval_node(ast(), integer(), integer(), integer(), cache_2d_map(), point_cache_map()) ->
    {float(), cache_2d_map(), point_cache_map()}.
eval_node({const, V}, _X, _Y, _Z, Cache2D, PointCache) ->
    {V, Cache2D, PointCache};

eval_node({add, A1, A2}, X, Y, Z, Cache2D, PointCache) ->
    {V1, Cache2D1, PointCache1} = eval_node(A1, X, Y, Z, Cache2D, PointCache),
    {V2, Cache2D2, PointCache2} = eval_node(A2, X, Y, Z, Cache2D1, PointCache1),
    {V1 + V2, Cache2D2, PointCache2};

eval_node({mul, A1, A2}, X, Y, Z, Cache2D, PointCache) ->
    {V1, Cache2D1, PointCache1} = eval_node(A1, X, Y, Z, Cache2D, PointCache),
    if
        V1 == 0.0 ->
            {0.0, Cache2D1, PointCache1};
        true ->
            {V2, Cache2D2, PointCache2} = eval_node(A2, X, Y, Z, Cache2D1, PointCache1),
            {V1 * V2, Cache2D2, PointCache2}
    end;

eval_node({min, A1, A2}, X, Y, Z, Cache2D, PointCache) ->
    {V1, Cache2D1, PointCache1} = eval_node(A1, X, Y, Z, Cache2D, PointCache),
    {V2, Cache2D2, PointCache2} = eval_node(A2, X, Y, Z, Cache2D1, PointCache1),
    {min(V1, V2), Cache2D2, PointCache2};

eval_node({max, A1, A2}, X, Y, Z, Cache2D, PointCache) ->
    {V1, Cache2D1, PointCache1} = eval_node(A1, X, Y, Z, Cache2D, PointCache),
    {V2, Cache2D2, PointCache2} = eval_node(A2, X, Y, Z, Cache2D1, PointCache1),
    {max(V1, V2), Cache2D2, PointCache2};

eval_node({abs, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {abs(V), Cache2D1, PointCache1};

eval_node({square, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {V * V, Cache2D1, PointCache1};

eval_node({cube, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {V * V * V, Cache2D1, PointCache1};

eval_node({half_negative, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {apply_half_negative(V), Cache2D1, PointCache1};

eval_node({quarter_negative, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {apply_quarter_negative(V), Cache2D1, PointCache1};

eval_node({squeeze, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {apply_squeeze(V), Cache2D1, PointCache1};

eval_node({invert, A}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {apply_invert(V), Cache2D1, PointCache1};

eval_node({clamp, A, MinV, MaxV}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(A, X, Y, Z, Cache2D, PointCache),
    {apply_clamp(V, MinV, MaxV), Cache2D1, PointCache1};

eval_node({y_clamped_gradient, FromY, ToY, FromVal, ToVal}, _X, Y, _Z, Cache2D, PointCache) ->
    Val =
        if
            FromY =< ToY ->
                if
                    Y =< FromY -> FromVal;
                    Y >= ToY -> ToVal;
                    true -> FromVal + (float(Y - FromY) / float(ToY - FromY)) * (ToVal - FromVal)
                end;
            true ->
                if
                    Y =< ToY -> ToVal;
                    Y >= FromY -> FromVal;
                    true -> FromVal + (float(Y - FromY) / float(ToY - FromY)) * (ToVal - FromVal)
                end
        end,
    {Val, Cache2D, PointCache};

eval_node({range_choice, InAst, MinInc, MaxExc, InRangeAst, OutRangeAst}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(InAst, X, Y, Z, Cache2D, PointCache),
    Branch =
        if
            V >= MinInc, V < MaxExc -> InRangeAst;
            true -> OutRangeAst
        end,
    eval_node(Branch, X, Y, Z, Cache2D1, PointCache1);

eval_node({interval_select, InAst, Thresholds, Functions}, X, Y, Z, Cache2D, PointCache) ->
    {V, Cache2D1, PointCache1} = eval_node(InAst, X, Y, Z, Cache2D, PointCache),
    Idx = select_interval_idx(V, Thresholds, 1, tuple_size(Thresholds)),
    Branch = element(Idx, Functions),
    eval_node(Branch, X, Y, Z, Cache2D1, PointCache1);

eval_node({noise, Noise, XZScale, YScale}, X, Y, Z, Cache2D, PointCache) ->
    Val = wg_normal_noise:sample(Noise, float(X) * XZScale, float(Y) * YScale, float(Z) * XZScale),
    {Val, Cache2D, PointCache};

eval_node({shifted_noise, Noise, SXAst, SYAst, SZAst, XZScale, YScale}, X, Y, Z, Cache2D, PointCache) ->
    {SX, Cache2D1, PointCache1} = eval_node(SXAst, X, Y, Z, Cache2D, PointCache),
    {SY, Cache2D2, PointCache2} = eval_node(SYAst, X, Y, Z, Cache2D1, PointCache1),
    {SZ, Cache2D3, PointCache3} = eval_node(SZAst, X, Y, Z, Cache2D2, PointCache2),
    Val = wg_normal_noise:sample(
        Noise,
        float(X) * XZScale + SX,
        float(Y) * YScale + SY,
        float(Z) * XZScale + SZ
    ),
    {Val, Cache2D3, PointCache3};

eval_node({shift_a, Noise}, X, _Y, Z, Cache2D, PointCache) ->
    Val = wg_normal_noise:sample(Noise, float(X) * 0.25, 0.0, float(Z) * 0.25) * 4.0,
    {Val, Cache2D, PointCache};

eval_node({shift_b, Noise}, X, _Y, Z, Cache2D, PointCache) ->
    Val = wg_normal_noise:sample(Noise, float(Z) * 0.25, float(X) * 0.25, 0.0) * 4.0,
    {Val, Cache2D, PointCache};

eval_node({old_blended_noise, Blended}, X, Y, Z, Cache2D, PointCache) ->
    Val = wg_blended_noise:sample(Blended, float(X), float(Y), float(Z)),
    {Val, Cache2D, PointCache};

eval_node({spline, CoordAst, Locs, Vals, Derivs}, X, Y, Z, Cache2D, PointCache) ->
    eval_spline(CoordAst, Locs, Vals, Derivs, X, Y, Z, Cache2D, PointCache);

eval_node({find_top_surface, DensityAst, UpperAst, LowerAst, CellH}, X, _Y, Z, Cache2D, PointCache) ->
    {UpperVal, Cache2D1, PointCache1} = eval_node(UpperAst, X, 0, Z, Cache2D, PointCache),
    {LowerVal, Cache2D2, PointCache2} = eval_node(LowerAst, X, 0, Z, Cache2D1, PointCache1),
    TopY = floor(UpperVal / float(CellH)) * CellH,
    LowerY = floor(LowerVal),
    {SurfaceY, Cache2D3} = find_top_surface_loop(DensityAst, X, Z, TopY, LowerY, CellH, Cache2D2),
    {SurfaceY, Cache2D3, PointCache2};

eval_node({flat_cache, Id, InnerAst}, X, _Y, Z, Cache2D, PointCache) ->
    QX = (X bsr 2) bsl 2,
    QZ = (Z bsr 2) bsl 2,
    Key = {Id, QX, QZ},
    case maps:find(Key, Cache2D) of
        {ok, Cached} ->
            {Cached, Cache2D, PointCache};
        error ->
            {Val, Cache2D1, _UnusedPointCache} = eval_node(InnerAst, QX, 0, QZ, Cache2D, #{}),
            {Val, Cache2D1#{Key => Val}, PointCache}
    end;

eval_node({cache_2d, Id, InnerAst}, X, Y, Z, Cache2D, PointCache) ->
    Key = {Id, X, Z},
    case maps:find(Key, Cache2D) of
        {ok, Cached} ->
            {Cached, Cache2D, PointCache};
        error ->
            {Val, Cache2D1, _UnusedPointCache} = eval_node(InnerAst, X, Y, Z, Cache2D, #{}),
            {Val, Cache2D1#{Key => Val}, PointCache}
    end;

eval_node({cache_once, Id, InnerAst}, X, Y, Z, Cache2D, PointCache) ->
    case maps:find(Id, PointCache) of
        {ok, Cached} ->
            {Cached, Cache2D, PointCache};
        error ->
            {Val, Cache2D1, PointCache1} = eval_node(InnerAst, X, Y, Z, Cache2D, PointCache),
            {Val, Cache2D1, PointCache1#{Id => Val}}
    end.

-spec find_top_surface_loop(
    ast(), integer(), integer(), integer(), integer(), pos_integer(), cache_2d_map()
) -> {float(), cache_2d_map()}.
find_top_surface_loop(_DensityAst, _X, _Z, CurY, LowerY, _CellH, Cache2D) when CurY < LowerY ->
    {float(LowerY), Cache2D};
find_top_surface_loop(DensityAst, X, Z, CurY, LowerY, CellH, Cache2D) ->
    {Density, Cache2D1, _FreshPointCache} = eval_node(DensityAst, X, CurY, Z, Cache2D, #{}),
    if
        Density > 0.0 ->
            {float(CurY), Cache2D1};
        true ->
            find_top_surface_loop(DensityAst, X, Z, CurY - CellH, LowerY, CellH, Cache2D1)
    end.

-spec eval_spline(
    ast(), tuple(), tuple(), tuple(), integer(), integer(), integer(),
    cache_2d_map(), point_cache_map()
) -> {float(), cache_2d_map(), point_cache_map()}.
eval_spline(CoordAst, Locs, Vals, Derivs, X, Y, Z, Cache2D, PointCache) ->
    {C, Cache2D1, PointCache1} = eval_node(CoordAst, X, Y, Z, Cache2D, PointCache),
    N = tuple_size(Locs),
    FirstLoc = element(1, Locs),
    LastLoc = element(N, Locs),
    if
        C < FirstLoc ->
            {V0, Cache2D2, PointCache2} = eval_spline_point(element(1, Vals), X, Y, Z, Cache2D1, PointCache1),
            D0 = element(1, Derivs),
            {V0 + D0 * (C - FirstLoc), Cache2D2, PointCache2};
        C > LastLoc ->
            {VN, Cache2D2, PointCache2} = eval_spline_point(element(N, Vals), X, Y, Z, Cache2D1, PointCache1),
            DN = element(N, Derivs),
            {VN + DN * (C - LastLoc), Cache2D2, PointCache2};
        N =:= 1 ->
            eval_spline_point(element(1, Vals), X, Y, Z, Cache2D1, PointCache1);
        true ->
            Idx = find_spline_segment(C, Locs, 1, N),
            if
                Idx =:= N ->
                    eval_spline_point(element(N, Vals), X, Y, Z, Cache2D1, PointCache1);
                true ->
                    Loc0 = element(Idx, Locs),
                    Loc1 = element(Idx + 1, Locs),
                    Diff = Loc1 - Loc0,
                    if
                        C == Loc0 orelse Diff == 0.0 ->
                            eval_spline_point(element(Idx, Vals), X, Y, Z, Cache2D1, PointCache1);
                        C == Loc1 ->
                            eval_spline_point(element(Idx + 1, Vals), X, Y, Z, Cache2D1, PointCache1);
                        true ->
                            {V0, Cache2D2, PointCache2} = eval_spline_point(
                                element(Idx, Vals), X, Y, Z, Cache2D1, PointCache1
                            ),
                            {V1, Cache2D3, PointCache3} = eval_spline_point(
                                element(Idx + 1, Vals), X, Y, Z, Cache2D2, PointCache2
                            ),
                            D0 = element(Idx, Derivs),
                            D1 = element(Idx + 1, Derivs),
                            T = (C - Loc0) / Diff,
                            P = D0 * Diff - (V1 - V0),
                            Q = -D1 * Diff + (V1 - V0),
                            Out = (V0 + T * (V1 - V0)) + T * (1.0 - T) * (P + T * (Q - P)),
                            {Out, Cache2D3, PointCache3}
                    end
            end
    end.

-spec eval_spline_point(
    spline_point_val(), integer(), integer(), integer(), cache_2d_map(), point_cache_map()
) -> {float(), cache_2d_map(), point_cache_map()}.
eval_spline_point({const, V}, _X, _Y, _Z, Cache2D, PointCache) ->
    {V, Cache2D, PointCache};
eval_spline_point({nested, CoordAst, Locs, Vals, Derivs}, X, Y, Z, Cache2D, PointCache) ->
    eval_spline(CoordAst, Locs, Vals, Derivs, X, Y, Z, Cache2D, PointCache).

-spec find_spline_segment(float(), tuple(), pos_integer(), pos_integer()) -> pos_integer().
find_spline_segment(C, Locs, Lo, Hi) when Lo < Hi ->
    Mid = (Lo + Hi + 1) bsr 1,
    case element(Mid, Locs) =< C of
        true -> find_spline_segment(C, Locs, Mid, Hi);
        false -> find_spline_segment(C, Locs, Lo, Mid - 1)
    end;
find_spline_segment(_C, _Locs, Lo, _Hi) ->
    Lo.

-spec select_interval_idx(float(), tuple(), pos_integer(), non_neg_integer()) -> pos_integer().
select_interval_idx(_V, _Thresholds, Idx, MaxIdx) when Idx > MaxIdx ->
    Idx;
select_interval_idx(V, Thresholds, Idx, MaxIdx) ->
    case V < element(Idx, Thresholds) of
        true -> Idx;
        false -> select_interval_idx(V, Thresholds, Idx + 1, MaxIdx)
    end.

-spec apply_half_negative(float()) -> float().
apply_half_negative(V) when V > 0.0 -> V;
apply_half_negative(V) -> V * 0.5.

-spec apply_quarter_negative(float()) -> float().
apply_quarter_negative(V) when V > 0.0 -> V;
apply_quarter_negative(V) -> V * 0.25.

-spec apply_squeeze(float()) -> float().
apply_squeeze(V) ->
    C = apply_clamp(V, -1.0, 1.0),
    C / 2.0 - (C * C * C) / 24.0.

-spec apply_invert(float()) -> float().
apply_invert(V) when V == 0.0 -> 0.0;
apply_invert(V) -> 1.0 / V.

-spec apply_clamp(float(), float(), float()) -> float().
apply_clamp(V, MinV, _MaxV) when V < MinV -> MinV;
apply_clamp(V, _MinV, MaxV) when V > MaxV -> MaxV;
apply_clamp(V, _MinV, _MaxV) -> V.

%%====================================================================
%% File Loading Helpers
%%====================================================================

-spec find_json_files(file:filename_all()) -> [file:filename_all()].
find_json_files(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:flatmap(
                fun(Entry) ->
                    Path = filename:join(Dir, Entry),
                    case filelib:is_dir(Path) of
                        true ->
                            find_json_files(Path);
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
            error({read_density_dir_failed, Dir, Reason})
    end.

-spec load_single_density_file(file:filename_all(), file:filename_all()) -> {binary(), term()}.
load_single_density_file(FilePath, BaseDir) ->
    RelPath = relative_path(FilePath, BaseDir),
    Root = filename:rootname(RelPath),
    Key = case unicode:characters_to_binary("minecraft:" ++ normalize_slashes(Root)) of
        BinKey when is_binary(BinKey) -> binary:copy(BinKey);
        OtherKey -> error({invalid_density_filename, FilePath, OtherKey})
    end,
    case file:read_file(FilePath) of
        {ok, Bin} ->
            try json:decode(Bin) of
                Json when is_map(Json); is_number(Json); is_binary(Json) ->
                    {Key, Json};
                Other ->
                    error({invalid_density_json, FilePath, Other})
            catch
                Class:Reason ->
                    error({density_json_decode_failed, FilePath, Class, Reason})
            end;
        {error, Reason} ->
            error({read_density_file_failed, FilePath, Reason})
    end.

-spec relative_path(file:filename_all(), file:filename_all()) -> file:filename_all().
relative_path(Path, BaseDir) ->
    BaseParts = filename:split(BaseDir),
    PathParts = filename:split(Path),
    strip_prefix(BaseParts, PathParts).

-spec strip_prefix([string() | binary()], [string() | binary()]) -> string() | binary().
strip_prefix([H | T1], [H | T2]) ->
    strip_prefix(T1, T2);
strip_prefix(_, Rest) ->
    filename:join(Rest).

-spec normalize_slashes(string() | binary()) -> string().
normalize_slashes(Str) when is_list(Str) ->
    [case C of $\\ -> $/; _ -> C end || C <- Str];
normalize_slashes(Bin) when is_binary(Bin) ->
    normalize_slashes(binary_to_list(Bin)).
