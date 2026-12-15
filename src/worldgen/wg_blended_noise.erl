-module(wg_blended_noise).
-moduledoc """
Vanilla `BlendedNoise` (`minecraft:old_blended_noise`) implementation.

Combines 16 `min_limit`, 16 `max_limit`, and 8 `main` legacy `PerlinNoise`
octaves with vanilla Y-smearing and clamped interpolation scaled by `1 / 128`.
""".

-export_type([blended_noise/0]).
-export([
    new/6,
    sample/4,
    to_nif_term/1
]).

-record #blended_noise{
    min_octaves :: [wg_perlin:improved_noise()],
    max_octaves :: [wg_perlin:improved_noise()],
    main_octaves :: [wg_perlin:improved_noise()],
    xz_multiplier :: float(),
    y_multiplier :: float(),
    xz_factor :: float(),
    y_factor :: float(),
    smear_scale_multiplier :: float()
}.

-type blended_noise() :: #blended_noise{}.

-doc """
Create a `BlendedNoise` instance matching vanilla `BlendedNoise.createUnseeded` /
constructor ordering (`minLimit` 16 octaves, `maxLimit` 16 octaves, `main` 8 octaves).
""".
-spec new(wg_random:rng(), float(), float(), float(), float(), float()) ->
    {blended_noise(), wg_random:rng()}.
new(Rng0, XZScale, YScale, XZFactor, YFactor, SmearScaleMultiplier) ->
    {MinLimit, Rng1} = wg_perlin:new_legacy_octaves(Rng0, lists:seq(-15, 0)),
    {MaxLimit, Rng2} = wg_perlin:new_legacy_octaves(Rng1, lists:seq(-15, 0)),
    {MainNoise, Rng3} = wg_perlin:new_legacy_octaves(Rng2, lists:seq(-7, 0)),
    MinOcts = extract_octaves(MinLimit, 16),
    MaxOcts = extract_octaves(MaxLimit, 16),
    MainOcts = extract_octaves(MainNoise, 8),
    XZMult = 684.412 * float(XZScale),
    YMult = 684.412 * float(YScale),
    Blended = #blended_noise{
        min_octaves = MinOcts,
        max_octaves = MaxOcts,
        main_octaves = MainOcts,
        xz_multiplier = XZMult,
        y_multiplier = YMult,
        xz_factor = float(XZFactor),
        y_factor = float(YFactor),
        smear_scale_multiplier = float(SmearScaleMultiplier)
    },
    {Blended, Rng3}.

-doc "Sample `BlendedNoise` at world coordinates `{X, Y, Z}`.".
-spec sample(blended_noise(), float(), float(), float()) -> float().
sample(
    #blended_noise{
        min_octaves = MinOcts,
        max_octaves = MaxOcts,
        main_octaves = MainOcts,
        xz_multiplier = XZMult,
        y_multiplier = YMult,
        xz_factor = XZFactor,
        y_factor = YFactor,
        smear_scale_multiplier = SmearScaleMult
    },
    X,
    Y,
    Z
) ->
    D = X * XZMult,
    E = Y * YMult,
    F = Z * XZMult,
    G = D / XZFactor,
    H = E / YFactor,
    I = F / XZFactor,
    J = YMult * SmearScaleMult,
    K = J / YFactor,

    MainVal = eval_octaves(MainOcts, G, H, I, K, H, 1.0, 0.0),
    Selector = (MainVal / 10.0 + 1.0) / 2.0,
    MinVal =
        if
            Selector < 1.0 ->
                eval_octaves(MinOcts, D, E, F, J, E, 1.0, 0.0) / 512.0;
            true ->
                0.0
        end,
    MaxVal =
        if
            Selector > 0.0 ->
                eval_octaves(MaxOcts, D, E, F, J, E, 1.0, 0.0) / 512.0;
            true ->
                0.0
        end,
    clamped_lerp(MinVal, MaxVal, Selector) / 128.0.

-doc "Convert a `blended_noise()` native record into a plain Erlang tuple for NIF compilation.".
-spec to_nif_term(blended_noise()) -> tuple().
to_nif_term(#blended_noise{
    min_octaves = MinOcts,
    max_octaves = MaxOcts,
    main_octaves = MainOcts,
    xz_multiplier = XZMult,
    y_multiplier = YMult,
    xz_factor = XZFactor,
    y_factor = YFactor,
    smear_scale_multiplier = SmearMult
}) ->
    {
        [wg_perlin:to_nif_term(O) || O <- MinOcts],
        [wg_perlin:to_nif_term(O) || O <- MaxOcts],
        [wg_perlin:to_nif_term(O) || O <- MainOcts],
        XZMult,
        YMult,
        XZFactor,
        YFactor,
        SmearMult
    }.

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec extract_octaves(wg_perlin:perlin_noise(), pos_integer()) -> [wg_perlin:improved_noise()].
extract_octaves(Perlin, Count) ->
    [
        case wg_perlin:get_octave_noise(Perlin, I) of
            undefined -> error({missing_blended_octave, I});
            Imp -> Imp
        end
        || I <- lists:seq(0, Count - 1)
    ].

-spec eval_octaves(
    [wg_perlin:improved_noise()],
    float(), float(), float(), float(), float(),
    float(), float()
) -> float().
eval_octaves([], _X, _Y, _Z, _YSmearScale, _YMaxBase, _Scale, Acc) ->
    Acc;
eval_octaves([Imp | Rest], X, Y, Z, YSmearScale, YMaxBase, Scale, Acc) ->
    SX = wg_perlin:wrap(X * Scale),
    SY = wg_perlin:wrap(Y * Scale),
    SZ = wg_perlin:wrap(Z * Scale),
    Sample = wg_perlin:improved_sample(Imp, SX, SY, SZ, YSmearScale * Scale, YMaxBase * Scale),
    eval_octaves(Rest, X, Y, Z, YSmearScale, YMaxBase, Scale * 0.5, Acc + Sample / Scale).

-spec clamped_lerp(float(), float(), float()) -> float().
clamped_lerp(Start, _End, Delta) when Delta < 0.0 ->
    Start;
clamped_lerp(_Start, End, Delta) when Delta > 1.0 ->
    End;
clamped_lerp(Start, End, Delta) ->
    Start + Delta * (End - Start).
