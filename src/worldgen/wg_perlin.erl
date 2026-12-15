-module(wg_perlin).
-moduledoc """
Vanilla-parity `ImprovedNoise` and multi-octave `PerlinNoise` implementations.

Uses 256-entry tuples for O(1) permutation lookups, quintic fade curves,
vanilla 16-vector gradient evaluation, optional Y-smearing, coordinate
wrapping at `33554432.0`, and both Xoroshiro (`octave_<n>`) and Legacy
octave initialization.
""".

-export_type([
    improved_noise/0,
    perlin_noise/0
]).

-export([
    improved_new/1,
    improved_sample/4,
    improved_sample/6,
    new/3,
    new_legacy/3,
    new_legacy_octaves/2,
    new_legacy_octaves/3,
    wrap/1,
    sample/4,
    sample/7,
    get_octave_noise/2,
    to_nif_term/1
]).

-record #improved_noise{
    xo :: float(),
    yo :: float(),
    zo :: float(),
    perm :: tuple()
}.

-type octave_entry() :: {#improved_noise{}, float(), float()}.

-record #perlin_noise{
    octaves :: [octave_entry()],
    octave_tuple :: tuple(),
    first_octave :: integer(),
    amplitudes :: [float()]
}.

-type improved_noise() :: #improved_noise{}.
-type perlin_noise() :: #perlin_noise{}.

-compile({inline, [
    fade/1,
    lerp/3,
    lerp3/11,
    grad_dot/4,
    wrap/1,
    perm_at/2
]}).

%%====================================================================
%% ImprovedNoise
%%====================================================================

-doc "Create a new `ImprovedNoise` instance from an RNG.".
-spec improved_new(wg_random:rng()) -> {improved_noise(), wg_random:rng()}.
improved_new(Rng0) ->
    {D0, Rng1} = wg_random:next_double(Rng0),
    {D1, Rng2} = wg_random:next_double(Rng1),
    {D2, Rng3} = wg_random:next_double(Rng2),
    Xo = D0 * 256.0,
    Yo = D1 * 256.0,
    Zo = D2 * 256.0,
    InitMap = maps:from_list([{I, I} || I <- lists:seq(0, 255)]),
    {ShuffledMap, Rng4} = fisher_yates(0, InitMap, Rng3),
    PermTuple = list_to_tuple([maps:get(I, ShuffledMap) || I <- lists:seq(0, 255)]),
    {#improved_noise{xo = Xo, yo = Yo, zo = Zo, perm = PermTuple}, Rng4}.

-doc "Sample `ImprovedNoise` without Y-smearing.".
-spec improved_sample(improved_noise(), float(), float(), float()) -> float().
improved_sample(Noise, X, Y, Z) ->
    improved_sample(Noise, X, Y, Z, 0.0, 0.0).

-doc "Sample `ImprovedNoise` with optional vanilla Y-smearing (`YScale`, `YMax`).".
-spec improved_sample(improved_noise(), float(), float(), float(), float(), float()) -> float().
improved_sample(#improved_noise{xo = Xo, yo = Yo, zo = Zo, perm = Perm}, X, Y, Z, YScale, YMax) ->
    D = X + Xo,
    E = Y + Yo,
    F = Z + Zo,
    I = floor(D),
    J = floor(E),
    K = floor(F),
    G = D - float(I),
    H = E - float(J),
    L = F - float(K),
    HSmear =
        if
            YScale /= 0.0 ->
                M = if
                    YMax >= 0.0, YMax < H -> YMax;
                    true -> H
                end,
                H - float(floor(M / YScale + 1.0e-7)) * YScale;
            true ->
                H
        end,
    sample_and_lerp(Perm, I, J, K, G, HSmear, L, H).

%%====================================================================
%% PerlinNoise
%%====================================================================

-doc """
Create a modern `PerlinNoise` instance using Xoroshiro positional
hashing (`octave_<n>`). Zero-amplitude octaves are skipped without
allocating an `ImprovedNoise`.
""".
-spec new(wg_random:rng(), integer(), [float()]) -> {perlin_noise(), wg_random:rng()}.
new(Rng0, FirstOctave, Amplitudes) when is_integer(FirstOctave), is_list(Amplitudes) ->
    {PosFactory, Rng1} = wg_random:fork_positional(Rng0),
    FloatAmps = [float(A) || A <- Amplitudes],
    N = length(FloatAmps),
    ValueFactor =
        case N of
            0 -> 0.0;
            _ -> math:pow(2.0, float(N - 1)) / (math:pow(2.0, float(N)) - 1.0)
        end,
    {OctaveListRev, OctaveMap} = build_modern_octaves(
        0, N, FirstOctave, FloatAmps, ValueFactor, PosFactory, [], #{}
    ),
    OctaveTuple = list_to_tuple([maps:get(Idx, OctaveMap, undefined) || Idx <- lists:seq(0, max(0, N - 1))]),
    Perlin = #perlin_noise{
        octaves = lists:reverse(OctaveListRev),
        octave_tuple = OctaveTuple,
        first_octave = FirstOctave,
        amplitudes = FloatAmps
    },
    {Perlin, Rng1}.

-doc """
Create a legacy `PerlinNoise` instance matching vanilla's legacy octave
constructor (`octave 0` first, then `J - 1` down to `0`, consuming
`262` RNG steps on skipped/zero-amplitude octaves).
""".
-spec new_legacy(wg_random:rng(), integer(), [float()]) -> {perlin_noise(), wg_random:rng()}.
new_legacy(Rng0, FirstOctave, Amplitudes) when is_integer(FirstOctave), is_list(Amplitudes) ->
    FloatAmps = [float(A) || A <- Amplitudes],
    N = length(FloatAmps),
    J = -FirstOctave,
    AmpsTuple = list_to_tuple(FloatAmps),
    %% Vanilla initializes octave 0 (index J in Amplitudes) first, then J-1 down to 0
    {OctMap0, Rng1} = init_legacy_octave_zero(J, N, AmpsTuple, Rng0),
    {OctMap1, Rng2} = init_legacy_octaves_down(J - 1, N, AmpsTuple, OctMap0, Rng1),
    LowestFreq = math:pow(2.0, float(FirstOctave)),
    LowestValueFactor =
        case N of
            0 -> 0.0;
            _ -> math:pow(2.0, float(N - 1)) / (math:pow(2.0, float(N)) - 1.0)
        end,
    OctaveList = build_octave_entries(0, N, LowestFreq, LowestValueFactor, FloatAmps, OctMap1, []),
    OctaveTuple = list_to_tuple([maps:get(Idx, OctMap1, undefined) || Idx <- lists:seq(0, max(0, N - 1))]),
    Perlin = #perlin_noise{
        octaves = OctaveList,
        octave_tuple = OctaveTuple,
        first_octave = FirstOctave,
        amplitudes = FloatAmps
    },
    {Perlin, Rng2}.

-doc """
Create a legacy `PerlinNoise` from an explicit list of octave indices
(e.g. `lists:seq(-15, 0)` for `BlendedNoise`).
""".
-spec new_legacy_octaves(wg_random:rng(), [integer()]) -> {perlin_noise(), wg_random:rng()}.
new_legacy_octaves(Rng, [FirstOctave | _] = Octaves) when is_integer(FirstOctave) ->
    new_legacy_octaves(Rng, FirstOctave, length(Octaves)).

-doc "Create a legacy `PerlinNoise` with `Count` unit-amplitude octaves starting at `FirstOctave`.".
-spec new_legacy_octaves(wg_random:rng(), integer(), pos_integer()) -> {perlin_noise(), wg_random:rng()}.
new_legacy_octaves(Rng, FirstOctave, Count)
  when is_integer(FirstOctave), is_integer(Count), Count > 0 ->
    Amplitudes = lists:duplicate(Count, 1.0),
    new_legacy(Rng, FirstOctave, Amplitudes).

-doc "Wrap a noise coordinate modulo `33554432.0` (`2^25`) to prevent float precision loss.".
-spec wrap(float()) -> float().
wrap(Coord) ->
    Coord - float(floor(Coord / 33554432.0 + 0.5)) * 33554432.0.

-doc "Sample `PerlinNoise` at `{X, Y, Z}` with default Y-smearing disabled.".
-spec sample(perlin_noise(), float(), float(), float()) -> float().
sample(#perlin_noise{octaves = Octaves}, X, Y, Z) ->
    sample_octaves_fast(Octaves, X, Y, Z, 0.0).

-doc "Sample `PerlinNoise` with explicit `YScale`, `YMax`, and `UseOrigin` parameters.".
-spec sample(perlin_noise(), float(), float(), float(), float(), float(), boolean()) -> float().
sample(#perlin_noise{octaves = Octaves}, X, Y, Z, YScale, YMax, UseOrigin) ->
    sample_octaves_full(Octaves, X, Y, Z, YScale, YMax, UseOrigin, 0.0).

-doc """
Return the `ImprovedNoise` for octave index `I` from highest frequency (`0` = octave 0)
downward, or `undefined` if that octave has zero amplitude.
""".
-spec get_octave_noise(perlin_noise(), non_neg_integer()) -> improved_noise() | undefined.
get_octave_noise(#perlin_noise{octave_tuple = Tuple}, Index)
  when is_integer(Index), Index >= 0, Index < tuple_size(Tuple) ->
    %% Octave 0 is at the end of the tuple (FirstOctave + N - 1 = 0).
    element(tuple_size(Tuple) - Index, Tuple).

-doc "Convert an `improved_noise()` or `perlin_noise()` native record to plain Erlang terms for NIF compilation.".
-spec to_nif_term(improved_noise() | perlin_noise()) -> tuple() | list().
to_nif_term(#improved_noise{xo = Xo, yo = Yo, zo = Zo, perm = Perm}) ->
    {Xo, Yo, Zo, Perm};
to_nif_term(#perlin_noise{octaves = Octaves}) ->
    [{to_nif_term(Imp), InputFactor, AmpFactor} || {Imp, InputFactor, AmpFactor} <- Octaves].

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec fisher_yates(non_neg_integer(), #{non_neg_integer() => non_neg_integer()}, wg_random:rng()) ->
    {#{non_neg_integer() => non_neg_integer()}, wg_random:rng()}.
fisher_yates(256, Map, Rng) ->
    {Map, Rng};
fisher_yates(I, Map, Rng0) ->
    {J, Rng1} = wg_random:next_int(256 - I, Rng0),
    TargetIdx = I + J,
    ValI = maps:get(I, Map),
    ValT = maps:get(TargetIdx, Map),
    Map1 = Map#{I => ValT, TargetIdx => ValI},
    fisher_yates(I + 1, Map1, Rng1).

-spec build_modern_octaves(
    non_neg_integer(),
    non_neg_integer(),
    integer(),
    [float()],
    float(),
    wg_random:positional_factory(),
    [octave_entry()],
    #{non_neg_integer() => improved_noise()}
) -> {[octave_entry()], #{non_neg_integer() => improved_noise()}}.
build_modern_octaves(_Idx, _N, _FirstOctave, [], _ValFactor, _PosFactory, Entries, Map) ->
    {Entries, Map};
build_modern_octaves(Idx, N, FirstOctave, [Amp | Rest], ValFactor, PosFactory, Entries, Map) ->
    if
        Amp == 0.0 ->
            build_modern_octaves(Idx + 1, N, FirstOctave, Rest, ValFactor, PosFactory, Entries, Map);
        true ->
            OctaveNum = FirstOctave + Idx,
            OctName = <<"octave_", (integer_to_binary(OctaveNum))/binary>>,
            OctRng = wg_random:from_hash_of(PosFactory, OctName),
            {ImpNoise, _} = improved_new(OctRng),
            InputFactor = math:pow(2.0, float(OctaveNum)),
            AmpFactor = Amp * ValFactor / math:pow(2.0, float(Idx)),
            build_modern_octaves(
                Idx + 1,
                N,
                FirstOctave,
                Rest,
                ValFactor,
                PosFactory,
                [{ImpNoise, InputFactor, AmpFactor} | Entries],
                Map#{Idx => ImpNoise}
            )
    end.

-spec init_legacy_octave_zero(integer(), non_neg_integer(), tuple(), wg_random:rng()) ->
    {#{non_neg_integer() => improved_noise()}, wg_random:rng()}.
init_legacy_octave_zero(J, N, AmpsTuple, Rng0) ->
    {ImpNoise, Rng1} = improved_new(Rng0),
    if
        J >= 0, J < N ->
            Amp = element(J + 1, AmpsTuple),
            if
                Amp == 0.0 ->
                    {#{}, Rng1};
                true ->
                    {#{J => ImpNoise}, Rng1}
            end;
        true ->
            {#{}, Rng1}
    end.

-spec init_legacy_octaves_down(
    integer(),
    non_neg_integer(),
    tuple(),
    #{non_neg_integer() => improved_noise()},
    wg_random:rng()
) -> {#{non_neg_integer() => improved_noise()}, wg_random:rng()}.
init_legacy_octaves_down(K, _N, _AmpsTuple, OctMap, Rng) when K < 0 ->
    {OctMap, Rng};
init_legacy_octaves_down(K, N, AmpsTuple, OctMap, Rng0) ->
    case K < N of
        true ->
            Amp = element(K + 1, AmpsTuple),
            if
                Amp == 0.0 ->
                    Rng1 = wg_random:consume_count(262, Rng0),
                    init_legacy_octaves_down(K - 1, N, AmpsTuple, OctMap, Rng1);
                true ->
                    {ImpNoise, Rng1} = improved_new(Rng0),
                    init_legacy_octaves_down(K - 1, N, AmpsTuple, OctMap#{K => ImpNoise}, Rng1)
            end;
        false ->
            Rng1 = wg_random:consume_count(262, Rng0),
            init_legacy_octaves_down(K - 1, N, AmpsTuple, OctMap, Rng1)
    end.

-spec build_octave_entries(
    non_neg_integer(),
    non_neg_integer(),
    float(),
    float(),
    [float()],
    #{non_neg_integer() => improved_noise()},
    [octave_entry()]
) -> [octave_entry()].
build_octave_entries(_Idx, _N, _InputFactor, _ValFactor, [], _OctMap, Acc) ->
    lists:reverse(Acc);
build_octave_entries(Idx, N, InputFactor, ValFactor, [Amp | Rest], OctMap, Acc) ->
    Acc1 = case maps:find(Idx, OctMap) of
        {ok, ImpNoise} when Amp /= 0.0 ->
            [{ImpNoise, InputFactor, Amp * ValFactor} | Acc];
        _ ->
            Acc
    end,
    build_octave_entries(Idx + 1, N, InputFactor * 2.0, ValFactor * 0.5, Rest, OctMap, Acc1).

-spec sample_octaves_fast([octave_entry()], float(), float(), float(), float()) -> float().
sample_octaves_fast([], _X, _Y, _Z, Acc) ->
    Acc;
sample_octaves_fast([{ImpNoise, InputFactor, AmpFactor} | Rest], X, Y, Z, Acc) ->
    SX = wrap(X * InputFactor),
    SY = wrap(Y * InputFactor),
    SZ = wrap(Z * InputFactor),
    Val = improved_sample(ImpNoise, SX, SY, SZ),
    sample_octaves_fast(Rest, X, Y, Z, Acc + AmpFactor * Val).

-spec sample_octaves_full(
    [octave_entry()], float(), float(), float(), float(), float(), boolean(), float()
) -> float().
sample_octaves_full([], _X, _Y, _Z, _YScale, _YMax, _UseOrigin, Acc) ->
    Acc;
sample_octaves_full([{ImpNoise, InputFactor, AmpFactor} | Rest], X, Y, Z, YScale, YMax, UseOrigin, Acc) ->
    SX = wrap(X * InputFactor),
    SY0 = wrap(Y * InputFactor),
    SZ = wrap(Z * InputFactor),
    SY = case UseOrigin of
        true -> -ImpNoise#improved_noise.yo;
        false -> SY0
    end,
    Val = improved_sample(ImpNoise, SX, SY, SZ, YScale * InputFactor, YMax * InputFactor),
    sample_octaves_full(Rest, X, Y, Z, YScale, YMax, UseOrigin, Acc + AmpFactor * Val).

-spec perm_at(tuple(), integer()) -> non_neg_integer().
perm_at(Perm, Idx) ->
    element((Idx band 255) + 1, Perm).

-spec fade(float()) -> float().
fade(T) ->
    T * T * T * (T * (T * 6.0 - 15.0) + 10.0).

-spec lerp(float(), float(), float()) -> float().
lerp(T, A, B) ->
    A + T * (B - A).

-spec lerp3(
    float(), float(), float(),
    float(), float(), float(), float(),
    float(), float(), float(), float()
) -> float().
lerp3(FX, FY, FZ, D000, D100, D010, D110, D001, D101, D011, D111) ->
    lerp(
        FZ,
        lerp(FY, lerp(FX, D000, D100), lerp(FX, D010, D110)),
        lerp(FY, lerp(FX, D001, D101), lerp(FX, D011, D111))
    ).

-spec sample_and_lerp(
    tuple(), integer(), integer(), integer(), float(), float(), float(), float()
) -> float().
sample_and_lerp(Perm, I, J, K, G, H, L, M) ->
    N = perm_at(Perm, I),
    O = perm_at(Perm, I + 1),
    P = perm_at(Perm, N + J),
    Q = perm_at(Perm, N + J + 1),
    R = perm_at(Perm, O + J),
    S = perm_at(Perm, O + J + 1),

    D000 = grad_dot(perm_at(Perm, P + K), G, H, L),
    D100 = grad_dot(perm_at(Perm, R + K), G - 1.0, H, L),
    D010 = grad_dot(perm_at(Perm, Q + K), G, H - 1.0, L),
    D110 = grad_dot(perm_at(Perm, S + K), G - 1.0, H - 1.0, L),
    D001 = grad_dot(perm_at(Perm, P + K + 1), G, H, L - 1.0),
    D101 = grad_dot(perm_at(Perm, R + K + 1), G - 1.0, H, L - 1.0),
    D011 = grad_dot(perm_at(Perm, Q + K + 1), G, H - 1.0, L - 1.0),
    D111 = grad_dot(perm_at(Perm, S + K + 1), G - 1.0, H - 1.0, L - 1.0),

    FX = fade(G),
    FY = fade(M),
    FZ = fade(L),
    lerp3(FX, FY, FZ, D000, D100, D010, D110, D001, D101, D011, D111).

-spec grad_dot(non_neg_integer(), float(), float(), float()) -> float().
grad_dot(Hash, X, Y, Z) ->
    case Hash band 15 of
        0 -> X + Y;
        1 -> -X + Y;
        2 -> X - Y;
        3 -> -X - Y;
        4 -> X + Z;
        5 -> -X + Z;
        6 -> X - Z;
        7 -> -X - Z;
        8 -> Y + Z;
        9 -> -Y + Z;
        10 -> Y - Z;
        11 -> -Y - Z;
        12 -> X + Y;
        13 -> -Y + Z;
        14 -> -X + Y;
        15 -> -Y - Z
    end.
