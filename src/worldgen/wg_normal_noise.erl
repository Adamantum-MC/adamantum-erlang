-module(wg_normal_noise).
-moduledoc """
Double-octave `NormalNoise` implementation matching Minecraft 26.2.

Evaluates the sum of two `PerlinNoise` instances with second-octave
frequency scaling `1.0181268882175227` and span-normalized
`ValueFactor = (1/6) / (0.1 * (1 + 1/(Span + 1)))`.
""".

-export_type([normal_noise/0]).
-export([
    new/2,
    new_legacy/2,
    sample/4,
    to_nif_term/1
]).

-define(INPUT_FACTOR, 1.0181268882175227).

-record #normal_noise{
    value_factor :: float(),
    first :: wg_perlin:perlin_noise(),
    second :: wg_perlin:perlin_noise()
}.

-type normal_noise() :: #normal_noise{}.

-doc "Instantiate a modern `NormalNoise` from an RNG and `#wg_noise_params{}`.".
-spec new(wg_random:rng(), #worldgen_records:wg_noise_params{}) ->
    {normal_noise(), wg_random:rng()}.
new(Rng0, #worldgen_records:wg_noise_params{first_octave = FirstOctave, amplitudes = Amplitudes}) ->
    {First, Rng1} = wg_perlin:new(Rng0, FirstOctave, Amplitudes),
    {Second, Rng2} = wg_perlin:new(Rng1, FirstOctave, Amplitudes),
    ValueFactor = compute_value_factor(Amplitudes),
    {#normal_noise{value_factor = ValueFactor, first = First, second = Second}, Rng2}.

-doc "Instantiate a legacy `NormalNoise` (used when `legacy_random_source` is enabled).".
-spec new_legacy(wg_random:rng(), #worldgen_records:wg_noise_params{}) ->
    {normal_noise(), wg_random:rng()}.
new_legacy(Rng0, #worldgen_records:wg_noise_params{first_octave = FirstOctave, amplitudes = Amplitudes}) ->
    {First, Rng1} = wg_perlin:new_legacy(Rng0, FirstOctave, Amplitudes),
    {Second, Rng2} = wg_perlin:new_legacy(Rng1, FirstOctave, Amplitudes),
    ValueFactor = compute_value_factor(Amplitudes),
    {#normal_noise{value_factor = ValueFactor, first = First, second = Second}, Rng2}.

-doc "Sample `NormalNoise` at `{X, Y, Z}`.".
-spec sample(normal_noise(), float(), float(), float()) -> float().
sample(#normal_noise{value_factor = VF, first = First, second = Second}, X, Y, Z) ->
    V1 = wg_perlin:sample(First, X, Y, Z),
    V2 = wg_perlin:sample(Second, X * ?INPUT_FACTOR, Y * ?INPUT_FACTOR, Z * ?INPUT_FACTOR),
    (V1 + V2) * VF.

-doc "Convert a `normal_noise()` native record into a plain Erlang tuple for NIF compilation.".
-spec to_nif_term(normal_noise()) -> {float(), list(), list()}.
to_nif_term(#normal_noise{value_factor = VF, first = First, second = Second}) ->
    {VF, wg_perlin:to_nif_term(First), wg_perlin:to_nif_term(Second)}.

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec compute_value_factor([float()]) -> float().
compute_value_factor(Amplitudes) ->
    case non_zero_span(Amplitudes, 0, undefined, undefined) of
        undefined ->
            0.0;
        {MinIdx, MaxIdx} ->
            Span = MaxIdx - MinIdx,
            (1.0 / 6.0) / (0.1 * (1.0 + 1.0 / float(Span + 1)))
    end.

-spec non_zero_span(
    [float()],
    non_neg_integer(),
    undefined | non_neg_integer(),
    undefined | non_neg_integer()
) -> undefined | {non_neg_integer(), non_neg_integer()}.
non_zero_span([], _Idx, undefined, _Max) ->
    undefined;
non_zero_span([], _Idx, Min, Max) when is_integer(Min), is_integer(Max) ->
    {Min, Max};
non_zero_span([Amp | Rest], Idx, Min, Max) ->
    if
        Amp == 0.0 ->
            non_zero_span(Rest, Idx + 1, Min, Max);
        Min =:= undefined ->
            non_zero_span(Rest, Idx + 1, Idx, Idx);
        true ->
            non_zero_span(Rest, Idx + 1, Min, Idx)
    end.
