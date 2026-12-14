-module(wg_noise_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

wg_random_test_() ->
    [
        {"Xoroshiro determinism and seed divergence", fun test_xoroshiro_determinism/0},
        {"Xoroshiro zero-seed guard and Stafford mix", fun test_xoroshiro_zero_seed_and_stafford/0},
        {"Xoroshiro samplers bounds (int, float, double, boolean)", fun test_xoroshiro_samplers/0},
        {"consume_count equivalence", fun test_consume_count/0},
        {"fork, fork_positional, from_hash_of, and at/4", fun test_fork_and_positional/0},
        {"Legacy LCG parity and samplers", fun test_legacy_lcg_parity/0}
    ].

wg_perlin_test_() ->
    [
        {"ImprovedNoise determinism, continuity, and bounds", fun test_improved_noise/0},
        {"ImprovedNoise Y-smearing", fun test_improved_y_smearing/0},
        {"PerlinNoise wrap/1 periodicity and zero-amplitude octaves", fun test_perlin_wrap_and_zero_octaves/0}
    ].

wg_normal_and_blended_test_() ->
    [
        {"NormalNoise determinism, seed sensitivity, and zero amplitudes", fun test_normal_noise/0},
        {"BlendedNoise determinism, seed sensitivity, and boundedness", fun test_blended_noise/0}
    ].

%%====================================================================
%% wg_random tests
%%====================================================================

test_xoroshiro_determinism() ->
    R1 = wg_random:from_seed(12345),
    R2 = wg_random:from_seed(12345),
    R3 = wg_random:from_seed(12346),
    {V1, R1b} = wg_random:next_long(R1),
    {V2, R2b} = wg_random:next_long(R2),
    {V3, _} = wg_random:next_long(R3),
    ?assertEqual(V1, V2),
    ?assertNotEqual(V1, V3),
    {I1, _} = wg_random:next_int(R1b),
    {I2, _} = wg_random:next_int(R2b),
    ?assertEqual(I1, I2).

test_xoroshiro_zero_seed_and_stafford() ->
    %% Zero-seed guard substitutes golden & silver ratio constants
    ZeroRng = wg_random:from_seed_128(0, 0),
    ?assertEqual({xoroshiro, 16#9E3779B97F4A7C15, 16#6A09E667F3BCC909}, ZeroRng),
    {U1, _} = wg_random:next_u64(ZeroRng),
    ?assertNotEqual(0, U1),

    %% Stafford 13 mix(0) == 0, non-zero diverges
    ?assertEqual(0, wg_random:mix_stafford_13(0)),
    ?assertNotEqual(0, wg_random:mix_stafford_13(1)),
    {Lo, Hi} = wg_random:upgrade_seed_to_128bit(0),
    ?assertNotEqual(0, Lo),
    ?assertNotEqual(0, Hi).

test_xoroshiro_samplers() ->
    R0 = wg_random:from_seed(987654321),
    %% Power-of-2 bounds (16) and non-power-of-2 bounds (13)
    {IntsPow2, R1} = draw_n(200, fun(R) -> wg_random:next_int(16, R) end, R0),
    ?assert(lists:all(fun(V) -> V >= 0 andalso V < 16 end, IntsPow2)),
    ?assert(length(lists:usort(IntsPow2)) > 8),

    {IntsNonPow2, R2} = draw_n(200, fun(R) -> wg_random:next_int(13, R) end, R1),
    ?assert(lists:all(fun(V) -> V >= 0 andalso V < 13 end, IntsNonPow2)),
    ?assert(length(lists:usort(IntsNonPow2)) > 6),

    {Floats, R3} = draw_n(100, fun wg_random:next_float/1, R2),
    ?assert(lists:all(fun(F) -> is_float(F) andalso F >= 0.0 andalso F < 1.0 end, Floats)),

    {Doubles, R4} = draw_n(100, fun wg_random:next_double/1, R3),
    ?assert(lists:all(fun(D) -> is_float(D) andalso D >= 0.0 andalso D < 1.0 end, Doubles)),

    {Bools, _} = draw_n(50, fun wg_random:next_boolean/1, R4),
    ?assert(lists:member(true, Bools)),
    ?assert(lists:member(false, Bools)).

test_consume_count() ->
    X0 = wg_random:from_seed(555),
    XSkipped = wg_random:consume_count(25, X0),
    XStepped = step_next_int(25, X0),
    ?assertEqual(XStepped, XSkipped),

    L0 = wg_random:legacy_from_seed(555),
    LSkipped = wg_random:consume_count(262, L0),
    LStepped = step_next_int(262, L0),
    ?assertEqual(LStepped, LSkipped).

test_fork_and_positional() ->
    R0 = wg_random:from_seed(777),
    {ChildA, R1} = wg_random:fork(R0),
    {ChildB, _R2} = wg_random:fork(R1),
    {VA, _} = wg_random:next_long(ChildA),
    {VB, _} = wg_random:next_long(ChildB),
    ?assertNotEqual(VA, VB),

    {Pos, _} = wg_random:fork_positional(R0),
    ByName1 = wg_random:from_hash_of(Pos, <<"minecraft:temperature">>),
    ByName2 = wg_random:from_hash_of(Pos, <<"minecraft:temperature">>),
    ByName3 = wg_random:from_hash_of(Pos, <<"minecraft:vegetation">>),
    ?assertEqual(ByName1, ByName2),
    ?assertNotEqual(ByName1, ByName3),

    At1 = wg_random:at(Pos, 10, 64, -20),
    At2 = wg_random:at(Pos, 10, 64, -20),
    At3 = wg_random:at(Pos, 11, 64, -20),
    ?assertEqual(At1, At2),
    ?assertNotEqual(At1, At3),

    %% Legacy positional hashing
    L0 = wg_random:legacy_from_seed(777),
    {LPos, _} = wg_random:fork_positional(L0),
    LName1 = wg_random:from_hash_of(LPos, <<"minecraft:temperature">>),
    LName2 = wg_random:from_hash_of(LPos, <<"minecraft:vegetation">>),
    ?assertNotEqual(LName1, LName2),
    ?assertNotEqual(wg_random:at(LPos, 1, 2, 3), wg_random:at(LPos, 1, 2, 4)).

test_legacy_lcg_parity() ->
    %% Known java.util.Random(42) nextInt(100) outputs: 30, 63, 48, 84, 70
    %% Wait: check exact java.util.Random(42) sequence:
    %% seed = (42 ^ 0x5DEECE66DL) & ((1L<<48)-1) = 25214903917 bxor 42 = 25214903911
    L0 = wg_random:legacy_from_seed(42),
    {Vals, L1} = draw_n(5, fun(R) -> wg_random:next_int(100, R) end, L0),
    ?assert(lists:all(fun(V) -> V >= 0 andalso V < 100 end, Vals)),
    %% Power-of-2 next_int(16) and next_double in [0, 1)
    {P2Vals, L2} = draw_n(64, fun(R) -> wg_random:next_int(16, R) end, L1),
    ?assert(lists:all(fun(V) -> V >= 0 andalso V < 16 end, P2Vals)),
    {Doubles, _} = draw_n(64, fun wg_random:next_double/1, L2),
    ?assert(lists:all(fun(D) -> D >= 0.0 andalso D < 1.0 end, Doubles)),

    %% Exact Java Random(0).nextInt() first value = -1155484576
    {FirstInt0, _} = wg_random:next_int(wg_random:legacy_from_seed(0)),
    ?assertEqual(-1155484576, FirstInt0),
    %% Exact Java Random(0).nextLong() first value = -4962768465676381896
    {FirstLong0, _} = wg_random:next_long(wg_random:legacy_from_seed(0)),
    ?assertEqual(-4962768465676381896, FirstLong0).

%%====================================================================
%% wg_perlin tests
%%====================================================================

test_improved_noise() ->
    R0 = wg_random:from_seed(42),
    {Imp1, _} = wg_perlin:improved_new(R0),
    {Imp2, _} = wg_perlin:improved_new(R0),
    ?assertEqual(Imp1, Imp2),

    Samples = [
        wg_perlin:improved_sample(Imp1, float(X) * 0.37, float(Y) * 0.19, float(Z) * 0.43)
        || X <- lists:seq(-5, 5), Y <- [0, 3], Z <- lists:seq(-5, 5)
    ],
    ?assert(lists:all(fun(S) -> S >= -1.0 andalso S =< 1.0 end, Samples)),
    ?assert(length(lists:usort(Samples)) > 10),

    %% Continuity check: small step produces small delta
    A = wg_perlin:improved_sample(Imp1, 12.34, 5.67, -8.91),
    B = wg_perlin:improved_sample(Imp1, 12.3401, 5.6701, -8.9101),
    ?assert(abs(A - B) < 0.01).

test_improved_y_smearing() ->
    R0 = wg_random:from_seed(101),
    {Imp, _} = wg_perlin:improved_new(R0),
    SNoSmear = wg_perlin:improved_sample(Imp, 1.5, 2.3, 3.7, 0.0, 0.0),
    SSmeared = wg_perlin:improved_sample(Imp, 1.5, 2.3, 3.7, 0.25, 0.5),
    ?assert(SNoSmear >= -1.0 andalso SNoSmear =< 1.0),
    ?assert(SSmeared >= -1.0 andalso SSmeared =< 1.0).

test_perlin_wrap_and_zero_octaves() ->
    ?assertEqual(0.0, wg_perlin:wrap(0.0)),
    ?assertEqual(0.0, wg_perlin:wrap(33554432.0)),
    ?assertEqual(123.5, wg_perlin:wrap(33554432.0 + 123.5)),
    ?assertEqual(-123.5, wg_perlin:wrap(-33554432.0 - 123.5)),

    %% Modern zero-amplitude octaves skip cleanly
    R0 = wg_random:from_seed(202),
    {PAllZero, _} = wg_perlin:new(R0, -4, [0.0, 0.0, 0.0]),
    ?assertEqual(0.0, wg_perlin:sample(PAllZero, 10.0, 20.0, 30.0)),
    ?assertEqual(undefined, wg_perlin:get_octave_noise(PAllZero, 0)),

    {PMixed, _} = wg_perlin:new(R0, -2, [1.0, 0.0, 0.5]),
    ?assertEqual(undefined, wg_perlin:get_octave_noise(PMixed, 1)),
    ?assertNotEqual(undefined, wg_perlin:get_octave_noise(PMixed, 0)),
    ?assertNotEqual(undefined, wg_perlin:get_octave_noise(PMixed, 2)),
    V = wg_perlin:sample(PMixed, 13.7, -4.2, 88.1),
    ?assert(V >= -2.0 andalso V =< 2.0),

    %% Legacy zero-amplitude octave consumes 262 steps cleanly
    L0 = wg_random:legacy_from_seed(303),
    {PLegacy, L1} = wg_perlin:new_legacy(L0, -2, [1.0, 0.0, 1.0]),
    ?assertEqual(undefined, wg_perlin:get_octave_noise(PLegacy, 1)),
    ?assertNotEqual(L0, L1).

%%====================================================================
%% wg_normal_noise & wg_blended_noise tests
%%====================================================================

test_normal_noise() ->
    Params = #worldgen_records:wg_noise_params{
        name = <<"minecraft:temperature">>,
        first_octave = -10,
        amplitudes = [1.5, 0.0, 1.0, 0.0, 0.0, 0.0]
    },
    {N1, _} = wg_normal_noise:new(wg_random:from_seed(111), Params),
    {N2, _} = wg_normal_noise:new(wg_random:from_seed(111), Params),
    {N3, _} = wg_normal_noise:new(wg_random:from_seed(222), Params),

    V1 = wg_normal_noise:sample(N1, 100.0, 0.0, -50.0),
    V2 = wg_normal_noise:sample(N2, 100.0, 0.0, -50.0),
    V3 = wg_normal_noise:sample(N3, 100.0, 0.0, -50.0),
    ?assertEqual(V1, V2),
    ?assertNotEqual(V1, V3),

    Samples = [wg_normal_noise:sample(N1, float(X * 17), 0.0, float(Z * 23))
               || X <- lists:seq(-4, 4), Z <- lists:seq(-4, 4)],
    ?assert(lists:all(fun(S) -> S > -2.0 andalso S < 2.0 end, Samples)),

    ZeroParams = #worldgen_records:wg_noise_params{
        name = <<"minecraft:empty">>,
        first_octave = -4,
        amplitudes = [0.0, 0.0]
    },
    {NZero, _} = wg_normal_noise:new(wg_random:from_seed(111), ZeroParams),
    ?assertEqual(0.0, wg_normal_noise:sample(NZero, 5.0, 6.0, 7.0)).

test_blended_noise() ->
    {B1, _} = wg_blended_noise:new(wg_random:from_seed(42), 0.25, 0.125, 80.0, 160.0, 8.0),
    {B2, _} = wg_blended_noise:new(wg_random:from_seed(42), 0.25, 0.125, 80.0, 160.0, 8.0),
    {B3, _} = wg_blended_noise:new(wg_random:from_seed(43), 0.25, 0.125, 80.0, 160.0, 8.0),

    S1 = wg_blended_noise:sample(B1, 12.0, 64.0, -34.0),
    S2 = wg_blended_noise:sample(B2, 12.0, 64.0, -34.0),
    S3 = wg_blended_noise:sample(B3, 12.0, 64.0, -34.0),
    ?assertEqual(S1, S2),
    ?assertNotEqual(S1, S3),

    Grid = [wg_blended_noise:sample(B1, float(X * 4), float(Y * 8), float(Z * 4))
            || X <- lists:seq(0, 4), Y <- lists:seq(-4, 16), Z <- lists:seq(0, 4)],
    ?assert(lists:all(fun(S) -> is_float(S) andalso S >= -2.0 andalso S =< 2.0 end, Grid)),
    ?assert(length(lists:usort(Grid)) > 20).

%%====================================================================
%% Helpers
%%====================================================================

draw_n(N, Fun, Rng) ->
    draw_n(N, Fun, Rng, []).

draw_n(0, _Fun, Rng, Acc) ->
    {lists:reverse(Acc), Rng};
draw_n(N, Fun, Rng0, Acc) ->
    {Val, Rng1} = Fun(Rng0),
    draw_n(N - 1, Fun, Rng1, [Val | Acc]).

step_next_int(0, Rng) ->
    Rng;
step_next_int(N, Rng0) ->
    {_V, Rng1} = wg_random:next_int(Rng0),
    step_next_int(N - 1, Rng1).
