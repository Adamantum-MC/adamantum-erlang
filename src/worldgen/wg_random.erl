-module(wg_random).
-moduledoc """
Pure-functional Minecraft 26.2 PRNG implementations.

Implements both `Xoroshiro128++` and the 48-bit `LegacyRandom` LCG,
along with vanilla seed expansion (`mix_stafford_13/1`,
`upgrade_seed_to_128bit/1`), positional hashing (`fork_positional/1`,
`from_hash_of/2`, `at/4`), and bounded/floating-point samplers.
""".

-export_type([
    xoroshiro_rng/0,
    legacy_rng/0,
    rng/0,
    positional_factory/0
]).

-export([
    mix_stafford_13/1,
    upgrade_seed_to_128bit/1,
    from_seed/1,
    from_seed_128/2,
    legacy_from_seed/1,
    next_u64/1,
    next_long/1,
    next_int/1,
    next_int/2,
    next_float/1,
    next_double/1,
    next_boolean/1,
    consume_count/2,
    fork/1,
    fork_positional/1,
    from_hash_of/2,
    at/4
]).

-type xoroshiro_rng() :: {xoroshiro, non_neg_integer(), non_neg_integer()}.
-type legacy_rng() :: {legacy, non_neg_integer()}.
-type rng() :: xoroshiro_rng() | legacy_rng().
-type positional_factory() ::
    {xoroshiro_pos, non_neg_integer(), non_neg_integer()}
    | {legacy_pos, integer()}.

-define(MASK64, 16#FFFFFFFFFFFFFFFF).
-define(MASK48, 16#FFFFFFFFFFFF).
-define(MASK32, 16#FFFFFFFF).
-define(GOLDEN_RATIO_64, 16#9E3779B97F4A7C15).
-define(SILVER_RATIO_64, 16#6A09E667F3BCC909).
-define(STAFFORD_MUL1, 16#BF58476D1CE4E5B9).
-define(STAFFORD_MUL2, 16#94D049BB133111EB).
-define(LEGACY_MULTIPLIER, 25214903917).
-define(LEGACY_INCREMENT, 11).

%%====================================================================
%% Seed Expansion & Constructors
%%====================================================================

-doc "Apply Stafford variant 13 64-bit bit-mixer (returning unsigned 64-bit int).".
-spec mix_stafford_13(integer()) -> non_neg_integer().
mix_stafford_13(Z0) when is_integer(Z0) ->
    Z = Z0 band ?MASK64,
    Z1 = ((Z bxor (Z bsr 30)) * ?STAFFORD_MUL1) band ?MASK64,
    Z2 = ((Z1 bxor (Z1 bsr 27)) * ?STAFFORD_MUL2) band ?MASK64,
    (Z2 bxor (Z2 bsr 31)) band ?MASK64.

-doc "Expand a 64-bit seed into `{Lo64, Hi64}` using vanilla `upgradeSeedTo128bit`.".
-spec upgrade_seed_to_128bit(integer()) -> {non_neg_integer(), non_neg_integer()}.
upgrade_seed_to_128bit(Seed) when is_integer(Seed) ->
    Lo0 = (Seed bxor ?SILVER_RATIO_64) band ?MASK64,
    Hi0 = (Lo0 + ?GOLDEN_RATIO_64) band ?MASK64,
    {mix_stafford_13(Lo0), mix_stafford_13(Hi0)}.

-doc "Construct a `Xoroshiro128++` RNG from a 64-bit seed.".
-spec from_seed(integer()) -> xoroshiro_rng().
from_seed(Seed) when is_integer(Seed) ->
    {Lo, Hi} = upgrade_seed_to_128bit(Seed),
    from_seed_128(Lo, Hi).

-doc """
Construct a `Xoroshiro128++` RNG from explicit 128-bit `{Lo, Hi}` state,
applying vanilla's all-zero state guard.
""".
-spec from_seed_128(integer(), integer()) -> xoroshiro_rng().
from_seed_128(Lo0, Hi0) when is_integer(Lo0), is_integer(Hi0) ->
    Lo = Lo0 band ?MASK64,
    Hi = Hi0 band ?MASK64,
    case Lo bor Hi of
        0 -> {xoroshiro, ?GOLDEN_RATIO_64, ?SILVER_RATIO_64};
        _ -> {xoroshiro, Lo, Hi}
    end.

-doc "Construct a 48-bit `LegacyRandom` LCG RNG from a seed.".
-spec legacy_from_seed(integer()) -> legacy_rng().
legacy_from_seed(Seed) when is_integer(Seed) ->
    {legacy, (Seed bxor ?LEGACY_MULTIPLIER) band ?MASK48}.

%%====================================================================
%% Samplers
%%====================================================================

-doc "Draw an unsigned 64-bit integer and advance the RNG.".
-spec next_u64(rng()) -> {non_neg_integer(), rng()}.
next_u64({xoroshiro, S0, S1}) ->
    Sum = (S0 + S1) band ?MASK64,
    Res = (rotl64(Sum, 17) + S0) band ?MASK64,
    S1_1 = S1 bxor S0,
    NewS0 = (rotl64(S0, 49) bxor S1_1 bxor ((S1_1 bsl 21) band ?MASK64)) band ?MASK64,
    NewS1 = rotl64(S1_1, 28),
    {Res, {xoroshiro, NewS0, NewS1}};
next_u64({legacy, State0}) ->
    {HiBits, State1} = next_bits(32, State0),
    {LoBits, State2} = next_bits(32, State1),
    SignedLo = to_signed32(LoBits),
    U64 = ((HiBits bsl 32) + SignedLo) band ?MASK64,
    {U64, {legacy, State2}}.

-doc "Draw a signed 64-bit integer and advance the RNG.".
-spec next_long(rng()) -> {integer(), rng()}.
next_long(Rng) ->
    {U, Rng1} = next_u64(Rng),
    {to_signed64(U), Rng1}.

-doc "Draw a signed 32-bit integer and advance the RNG.".
-spec next_int(rng()) -> {integer(), rng()}.
next_int({xoroshiro, _, _} = Rng) ->
    {U, Rng1} = next_u64(Rng),
    {to_signed32(U band ?MASK32), Rng1};
next_int({legacy, State0}) ->
    {Bits, State1} = next_bits(32, State0),
    {to_signed32(Bits), {legacy, State1}}.

-doc "Draw a uniformly distributed integer in `0..(Bound - 1)` (`Bound > 0`).".
-spec next_int(pos_integer(), rng()) -> {non_neg_integer(), rng()}.
next_int(Bound, {xoroshiro, _, _} = Rng) when is_integer(Bound), Bound > 0 ->
    Threshold = (16#100000000 - Bound) rem Bound,
    xoroshiro_bounded_loop(Bound, Threshold, Rng);
next_int(Bound, {legacy, State0}) when is_integer(Bound), Bound > 0 ->
    case (Bound band (Bound - 1)) =:= 0 of
        true ->
            {Bits, State1} = next_bits(31, State0),
            Val = (Bound * Bits) bsr 31,
            {Val, {legacy, State1}};
        false ->
            legacy_bounded_loop(Bound, State0)
    end.

-doc "Draw a float in `[0.0, 1.0)` with 24 bits of mantissa precision.".
-spec next_float(rng()) -> {float(), rng()}.
next_float({xoroshiro, _, _} = Rng) ->
    {U, Rng1} = next_u64(Rng),
    {(U bsr 40) / 16777216.0, Rng1};
next_float({legacy, State0}) ->
    {Bits, State1} = next_bits(24, State0),
    {Bits / 16777216.0, {legacy, State1}}.

-doc "Draw a float in `[0.0, 1.0)` with 53 bits of precision.".
-spec next_double(rng()) -> {float(), rng()}.
next_double({xoroshiro, _, _} = Rng) ->
    {U, Rng1} = next_u64(Rng),
    {(U bsr 11) / 9007199254740992.0, Rng1};
next_double({legacy, State0}) ->
    {Hi, State1} = next_bits(26, State0),
    {Lo, State2} = next_bits(27, State1),
    {((Hi bsl 27) + Lo) / 9007199254740992.0, {legacy, State2}}.

-doc "Draw a boolean and advance the RNG.".
-spec next_boolean(rng()) -> {boolean(), rng()}.
next_boolean({xoroshiro, _, _} = Rng) ->
    {U, Rng1} = next_u64(Rng),
    {(U band 1) =/= 0, Rng1};
next_boolean({legacy, State0}) ->
    {Bit, State1} = next_bits(1, State0),
    {Bit =/= 0, {legacy, State1}}.

-doc "Advance the RNG by `Count` `next_int/1` draws.".
-spec consume_count(non_neg_integer(), rng()) -> rng().
consume_count(0, Rng) ->
    Rng;
consume_count(N, {xoroshiro, _, _} = Rng) when is_integer(N), N > 0 ->
    {_U, Rng1} = next_u64(Rng),
    consume_count(N - 1, Rng1);
consume_count(N, {legacy, State0}) when is_integer(N), N > 0 ->
    State1 = (State0 * ?LEGACY_MULTIPLIER + ?LEGACY_INCREMENT) band ?MASK48,
    consume_count(N - 1, {legacy, State1}).

%%====================================================================
%% Forking & Positional Factories
%%====================================================================

-doc "Create an independent child RNG drawn from the current RNG state.".
-spec fork(rng()) -> {rng(), rng()}.
fork({xoroshiro, _, _} = Rng0) ->
    {S0, Rng1} = next_u64(Rng0),
    {S1, Rng2} = next_u64(Rng1),
    {from_seed_128(S0, S1), Rng2};
fork({legacy, _} = Rng0) ->
    {Seed, Rng1} = next_long(Rng0),
    {legacy_from_seed(Seed), Rng1}.

-doc "Create a `positional_factory()` for deterministic named or coordinate hashing.".
-spec fork_positional(rng()) -> {positional_factory(), rng()}.
fork_positional({xoroshiro, _, _} = Rng0) ->
    {S0, Rng1} = next_u64(Rng0),
    {S1, Rng2} = next_u64(Rng1),
    {{xoroshiro_pos, S0, S1}, Rng2};
fork_positional({legacy, _} = Rng0) ->
    {Seed, Rng1} = next_long(Rng0),
    {{legacy_pos, Seed}, Rng1}.

-doc """
Derive a deterministic RNG from a `positional_factory()` and resource name.
Uses MD5 XOR for `Xoroshiro128++` and Java `String.hashCode()` XOR for `LegacyRandom`.
""".
-spec from_hash_of(positional_factory(), binary() | string()) -> rng().
from_hash_of(Factory, Name) when is_list(Name) ->
    case unicode:characters_to_binary(Name) of
        Bin when is_binary(Bin) -> from_hash_of(Factory, Bin);
        _ -> error({invalid_hash_name, Name})
    end;
from_hash_of({xoroshiro_pos, SeedLo, SeedHi}, NameBin) when is_binary(NameBin) ->
    <<HashLo:64/big-unsigned-integer, HashHi:64/big-unsigned-integer>> = crypto:hash(md5, NameBin),
    from_seed_128(HashLo bxor SeedLo, HashHi bxor SeedHi);
from_hash_of({legacy_pos, Seed}, NameBin) when is_binary(NameBin) ->
    Hash = java_string_hashcode(NameBin),
    legacy_from_seed(Hash bxor Seed).

-doc "Derive a deterministic RNG at integer block coordinates `{X, Y, Z}` via `Mth.getSeed`.".
-spec at(positional_factory(), integer(), integer(), integer()) -> rng().
at({xoroshiro_pos, SeedLo, SeedHi}, X, Y, Z) ->
    MthSeed = mth_get_seed(X, Y, Z),
    from_seed_128((MthSeed bxor SeedLo) band ?MASK64, SeedHi);
at({legacy_pos, Seed}, X, Y, Z) ->
    MthSeed = mth_get_seed(X, Y, Z),
    legacy_from_seed(MthSeed bxor Seed).

%%====================================================================
%% Internal Helpers
%%====================================================================

-compile({inline, [rotl64/2, to_signed32/1, to_signed64/1, next_bits/2]}).

-spec rotl64(non_neg_integer(), 1..63) -> non_neg_integer().
rotl64(X, K) ->
    ((X bsl K) band ?MASK64) bor (X bsr (64 - K)).

-spec to_signed32(non_neg_integer()) -> integer().
to_signed32(U) ->
    V = U band ?MASK32,
    if
        V >= 16#80000000 -> V - 16#100000000;
        true -> V
    end.

-spec to_signed64(non_neg_integer()) -> integer().
to_signed64(U) ->
    V = U band ?MASK64,
    if
        V >= 16#8000000000000000 -> V - 16#10000000000000000;
        true -> V
    end.

-spec next_bits(1..32, non_neg_integer()) -> {non_neg_integer(), non_neg_integer()}.
next_bits(Bits, State0) ->
    State1 = (State0 * ?LEGACY_MULTIPLIER + ?LEGACY_INCREMENT) band ?MASK48,
    {State1 bsr (48 - Bits), State1}.

-spec xoroshiro_bounded_loop(pos_integer(), non_neg_integer(), xoroshiro_rng()) ->
    {non_neg_integer(), xoroshiro_rng()}.
xoroshiro_bounded_loop(Bound, Threshold, Rng0) ->
    {U, Rng1} = next_u64(Rng0),
    Product = (U band ?MASK32) * Bound,
    Rem = Product band ?MASK32,
    if
        Rem < Threshold ->
            xoroshiro_bounded_loop(Bound, Threshold, Rng1);
        true ->
            {Product bsr 32, Rng1}
    end.

-spec legacy_bounded_loop(pos_integer(), non_neg_integer()) ->
    {non_neg_integer(), legacy_rng()}.
legacy_bounded_loop(Bound, State0) ->
    {Bits, State1} = next_bits(31, State0),
    Val = Bits rem Bound,
    case to_signed32((Bits - Val + (Bound - 1)) band ?MASK32) < 0 of
        true ->
            legacy_bounded_loop(Bound, State1);
        false ->
            {Val, {legacy, State1}}
    end.

-spec java_string_hashcode(binary()) -> integer().
java_string_hashcode(Bin) ->
    java_hash_loop(Bin, 0).

-spec java_hash_loop(binary(), non_neg_integer()) -> integer().
java_hash_loop(<<>>, Acc) ->
    to_signed32(Acc);
java_hash_loop(<<C/utf8, Rest/binary>>, Acc) when C =< 16#FFFF ->
    Acc1 = (31 * Acc + C) band ?MASK32,
    java_hash_loop(Rest, Acc1);
java_hash_loop(<<C/utf8, Rest/binary>>, Acc) ->
    %% Surrogate pair for supplementary Unicode codepoints
    Cp = C - 16#10000,
    High = 16#D800 + (Cp bsr 10),
    Low = 16#DC00 + (Cp band 16#3FF),
    Acc1 = (31 * Acc + High) band ?MASK32,
    Acc2 = (31 * Acc1 + Low) band ?MASK32,
    java_hash_loop(Rest, Acc2).

-spec mth_get_seed(integer(), integer(), integer()) -> integer().
mth_get_seed(X, Y, Z) ->
    I0 = to_signed32(((X * 3129871) band ?MASK32) bxor ((Z * 116129781) band ?MASK32) bxor (Y band ?MASK32)),
    L = to_signed64(I0 band ?MASK64),
    L1 = to_signed64((((L * L * 42317861) + (L * 11))) band ?MASK64),
    L1 bsr 16.
