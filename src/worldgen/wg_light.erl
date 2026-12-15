-module(wg_light).
-moduledoc """
Minecraft 26.2 chunk lighting engine (`initialize_light` & `light` stages).

Implements top-down sky-light column initialization, block-light emitter
seeding (`wg_blocks:light_emission/1`), 6-neighbor BFS propagation with opacity
attenuation (`wg_blocks:light_opacity/1`) across 1x1 or 3x3 chunk regions,
2048-byte nibble-array packing, and Protocol 776 `#packet_records:light_data{}`
serialization.
""".

-export([
    initialize_light/2,
    propagate_light/2,
    propagate_light/3,
    to_light_data/1,
    get_sky_light/5,
    get_block_light/5,
    encode_nibble_section/1,
    decode_nibble_at/4
]).

-define(FULL_SKY_NIBBLES, 16#FF).
-define(VARINT_2048, <<128, 16>>).

%%====================================================================
%% Stage API
%%====================================================================

-doc """
Run the `initialize_light` stage on a `#proto_chunk{}`:
1. Top-down sky-light column scan (`15` in unobstructed sky, attenuated by
   transparent blocks, `0` below opaque blocks).
2. Block-light emitter seeding from `wg_blocks:light_emission/1`.
3. Populates `#proto_chunk.sky_light`, `#proto_chunk.block_light`, and
   preliminary `#proto_chunk.light_data`, advancing `status` to `initialize_light`.
""".
-spec initialize_light(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
initialize_light(
    #worldgen_records:proto_chunk{min_y = MinY, max_y = MaxY, sections = RawSections} = ProtoChunk,
    _SeedConfig
) ->
    wg_blocks:ensure_initialized(),
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    Air = wg_blocks:air(),
    {TopNonAirSec, SecTuples} = prepare_sections(MaxSec, MinSec, RawSections, Air),
    SkyMap = init_sky_light_sections(MinSec, MaxSec, TopNonAirSec, SecTuples),
    BlockMap = init_block_light_sections(MinSec, MaxSec, SecTuples),
    Proto1 = ProtoChunk#worldgen_records:proto_chunk{
        status = initialize_light,
        sky_light = SkyMap,
        block_light = BlockMap
    },
    Proto1#worldgen_records:proto_chunk{light_data = to_light_data(Proto1)}.

-doc "Run 6-neighbor BFS light propagation on a single `#proto_chunk{}` (1x1 fallback).".
-spec propagate_light(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
propagate_light(#worldgen_records:proto_chunk{x = CX, z = CZ} = ProtoChunk, SeedConfig) ->
    OutMap = propagate_light({CX, CZ}, #{{CX, CZ} => ProtoChunk}, SeedConfig),
    maps:get({CX, CZ}, OutMap).

-doc """
Run 6-neighbor BFS light propagation over a 3x3 chunk neighborhood centered at
`{CenterX, CenterZ}` (`region_3x3` lease).

Propagates sky light and block light across chunk borders into the center chunk,
packs 2048-byte nibble sections, builds `#packet_records:light_data{}`, and
advances the center chunk to `status = light`.
""".
-spec propagate_light(
    {integer(), integer()},
    #{{integer(), integer()} => #worldgen_records:proto_chunk{}},
    #worldgen_records:wg_seed_config{}
) -> #{{integer(), integer()} => #worldgen_records:proto_chunk{}}.
propagate_light({CenterX, CenterZ} = Center, ProtoMap, SeedConfig) ->
    wg_blocks:ensure_initialized(),
    %% Ensure all chunks in ProtoMap have at least initialized light
    PrepMap = maps:map(
        fun(_Coords, #worldgen_records:proto_chunk{status = St} = P) ->
            case St of
                initialize_light -> P;
                light -> P;
                spawn -> P;
                full -> P;
                _ -> initialize_light(P, SeedConfig)
            end
        end,
        ProtoMap
    ),
    CenterProto = maps:get(Center, PrepMap),
    #worldgen_records:proto_chunk{min_y = MinY, max_y = MaxY} = CenterProto,
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    LightMinSec = MinSec - 1,
    LightMaxSec = MaxSec + 1,
    Air = wg_blocks:air(),

    SecBlocksByChunk = maps:map(
        fun(_Coords, #worldgen_records:proto_chunk{sections = RawSecs}) ->
            build_sec_lookup(MaxSec, MinSec, RawSecs, Air, #{})
        end,
        PrepMap
    ),

    %% Sky-light BFS across region (only track sections at or below max active non-air + 1)
    MaxActiveSec = find_region_max_active_sec(SecBlocksByChunk, MinSec, MaxSec),
    {SkyAtomics0, SkySeeds} = seed_sky_bfs(PrepMap, SecBlocksByChunk, CenterX, CenterZ, LightMinSec, min(LightMaxSec, MaxActiveSec + 1)),
    SkyAtomics1 = run_bfs(SkySeeds, SkyAtomics0, SecBlocksByChunk, LightMinSec, LightMaxSec),
    CenterSkyMap = extract_center_nibble_map(Center, LightMinSec, LightMaxSec, SkyAtomics1, CenterProto#worldgen_records:proto_chunk.sky_light),

    %% Block-light BFS across region
    {BlockAtomics0, BlockSeeds} = seed_block_bfs(PrepMap, SecBlocksByChunk, CenterX, CenterZ, MinSec, MaxSec),
    BlockAtomics1 = run_bfs(BlockSeeds, BlockAtomics0, SecBlocksByChunk, LightMinSec, LightMaxSec),
    CenterBlockMap = extract_center_nibble_map(Center, LightMinSec, LightMaxSec, BlockAtomics1, #{}),

    UpdatedCenter0 = CenterProto#worldgen_records:proto_chunk{
        status = light,
        sky_light = CenterSkyMap,
        block_light = CenterBlockMap
    },
    UpdatedCenter1 = UpdatedCenter0#worldgen_records:proto_chunk{
        light_data = to_light_data(UpdatedCenter0)
    },
    PrepMap#{Center => UpdatedCenter1}.

%%====================================================================
%% Inspection & Packet Serialization API
%%====================================================================

-doc "Build a Protocol 776 `#packet_records:light_data{}` from a `#proto_chunk{}`.".
-spec to_light_data(#worldgen_records:proto_chunk{}) -> #packet_records:light_data{}.
to_light_data(#worldgen_records:proto_chunk{
    min_y = MinY,
    max_y = MaxY,
    sky_light = SkyMap,
    block_light = BlockMap
}) ->
    MinSec = MinY bsr 4,
    MaxSec = (MaxY - 1) bsr 4,
    LightMinSec = MinSec - 1,
    LightMaxSec = MaxSec + 1,
    {SkyMask, EmptySkyMask, SkyArrays} = pack_light_layers(LightMinSec, LightMaxSec, SkyMap),
    {BlockMask, EmptyBlockMask, BlockArrays} = pack_light_layers(LightMinSec, LightMaxSec, BlockMap),
    #packet_records:light_data{
        sky_light_mask = SkyMask,
        block_light_mask = BlockMask,
        empty_sky_light_mask = EmptySkyMask,
        empty_block_light_mask = EmptyBlockMask,
        sky_light_arrays = SkyArrays,
        block_light_arrays = BlockArrays
    }.

-doc "Read sky light (`0..15`) at `{LocalX, WorldY, LocalZ}` from a `#proto_chunk{}`.".
-spec get_sky_light(#worldgen_records:proto_chunk{}, 0..15, integer(), 0..15, term()) -> 0..15.
get_sky_light(#worldgen_records:proto_chunk{sky_light = SkyMap}, LocalX, WorldY, LocalZ, _Unused) ->
    get_nibble_from_map(SkyMap, LocalX, WorldY, LocalZ).

-doc "Read block light (`0..15`) at `{LocalX, WorldY, LocalZ}` from a `#proto_chunk{}`.".
-spec get_block_light(#worldgen_records:proto_chunk{}, 0..15, integer(), 0..15, term()) -> 0..15.
get_block_light(#worldgen_records:proto_chunk{block_light = BlockMap}, LocalX, WorldY, LocalZ, _Unused) ->
    get_nibble_from_map(BlockMap, LocalX, WorldY, LocalZ).

-doc "Pack a 4096-entry list or tuple of `0..15` values into a 2048-byte nibble binary.".
-spec encode_nibble_section([0..15] | tuple()) -> binary().
encode_nibble_section(Tuple) when is_tuple(Tuple), tuple_size(Tuple) =:= 4096 ->
    list_to_binary([
        (element(I + 1, Tuple) band 16#0F) bor ((element(I + 2, Tuple) band 16#0F) bsl 4)
        || I <- lists:seq(0, 4094, 2)
    ]);
encode_nibble_section(List) when is_list(List), length(List) =:= 4096 ->
    encode_nibble_list(List, []).

-doc "Decode a nibble (`0..15`) at `{LocalX, LocalY, LocalZ}` (`0..15`) from a 2048-byte binary.".
-spec decode_nibble_at(binary(), 0..15, 0..15, 0..15) -> 0..15.
decode_nibble_at(Bin, LocalX, LocalY, LocalZ)
  when is_binary(Bin), byte_size(Bin) =:= 2048,
       LocalX >= 0, LocalX =< 15, LocalY >= 0, LocalY =< 15, LocalZ >= 0, LocalZ =< 15 ->
    Idx = LocalX + (LocalZ bsl 4) + (LocalY bsl 8),
    Byte = binary:at(Bin, Idx bsr 1),
    case Idx band 1 of
        0 -> Byte band 16#0F;
        1 -> (Byte bsr 4) band 16#0F
    end.

%%====================================================================
%% Sky & Block Light Initialization
%%====================================================================

prepare_sections(MaxSec, MinSec, RawSections, Air) ->
    TopActive = find_top_non_air(MaxSec, MinSec, RawSections),
    SecMap = build_sec_lookup(TopActive, MinSec, RawSections, Air, #{}),
    {TopActive, SecMap}.

find_top_non_air(SecIdx, MinSec, _Raw) when SecIdx < MinSec ->
    MinSec - 1;
find_top_non_air(SecIdx, MinSec, Raw) ->
    case maps:find(SecIdx, Raw) of
        error -> find_top_non_air(SecIdx - 1, MinSec, Raw);
        {ok, {uniform, Id}} ->
            case wg_blocks:is_air(Id) of
                true -> find_top_non_air(SecIdx - 1, MinSec, Raw);
                false -> SecIdx
            end;
        {ok, List} when is_list(List) ->
            SecIdx
    end.

build_sec_lookup(SecIdx, MinSec, _Raw, _Air, Acc) when SecIdx < MinSec ->
    Acc;
build_sec_lookup(SecIdx, MinSec, Raw, Air, Acc) ->
    Entry = case maps:find(SecIdx, Raw) of
        error -> {uniform, Air};
        {ok, {uniform, Id}} -> {uniform, Id};
        {ok, List} when is_list(List) -> list_to_tuple(List)
    end,
    build_sec_lookup(SecIdx - 1, MinSec, Raw, Air, Acc#{SecIdx => Entry}).

init_sky_light_sections(MinSec, MaxSec, TopNonAirSec, SecTuples) ->
    FullSkyBin = binary:copy(<<?FULL_SKY_NIBBLES>>, 2048),
    %% Sections above TopNonAirSec (up to MaxSec + 1) are guaranteed full sky light 15
    SkyTop = lists:foldl(
        fun(SecIdx, Acc) -> Acc#{SecIdx => FullSkyBin} end,
        #{},
        lists:seq(max(MinSec, TopNonAirSec + 1), MaxSec + 1)
    ),
    %% Maintain 256 column light levels (15 initially) while scanning TopNonAirSec .. MinSec
    ColLevels0 = array:new(256, [{default, 15}]),
    {SkyFinal, _ColLevelsFinal, _AnyLit} = scan_sky_sections(
        TopNonAirSec, MinSec, SecTuples, ColLevels0, true, FullSkyBin, SkyTop
    ),
    SkyFinal.

scan_sky_sections(SecIdx, MinSec, _SecTuples, ColLevels, _AllZero, _FullSkyBin, SkyAcc)
  when SecIdx < MinSec ->
    {SkyAcc, ColLevels, false};
scan_sky_sections(SecIdx, MinSec, SecTuples, ColLevels0, AllLit0, FullSkyBin, SkyAcc) ->
    case array_all_zero(ColLevels0) of
        true ->
            {SkyAcc, ColLevels0, false};
        false ->
            case maps:get(SecIdx, SecTuples) of
                {uniform, BlockId} ->
                    Opacity = wg_blocks:light_opacity(BlockId),
                    if
                        Opacity =:= 0 andalso AllLit0 ->
                            scan_sky_sections(SecIdx - 1, MinSec, SecTuples, ColLevels0, true, FullSkyBin, SkyAcc#{SecIdx => FullSkyBin});
                        Opacity >= 15 ->
                            ZeroCols = array:new(256, [{default, 0}]),
                            {SkyAcc, ZeroCols, false};
                        true ->
                            {SecBin, ColLevels1, AllLit1} = build_sky_uniform_attenuated(Opacity, ColLevels0),
                            SkyAcc1 = maybe_put_sec(SecIdx, SecBin, SkyAcc),
                            scan_sky_sections(SecIdx - 1, MinSec, SecTuples, ColLevels1, AllLit1, FullSkyBin, SkyAcc1)
                    end;
                Tuple ->
                    {SecBin, ColLevels1, AllLit1} = scan_sky_mixed_section(Tuple, ColLevels0, FullSkyBin),
                    SkyAcc1 = maybe_put_sec(SecIdx, SecBin, SkyAcc),
                    scan_sky_sections(SecIdx - 1, MinSec, SecTuples, ColLevels1, AllLit1, FullSkyBin, SkyAcc1)
            end
    end.

build_sky_uniform_attenuated(Opacity, ColLevels0) ->
    Atom = atomics:new(4096, [{signed, false}]),
    {ColLevels1, NonZero} = lists:foldl(
        fun(XZ, {ColsAcc, NZ}) ->
            L0 = array:get(XZ, ColsAcc),
            if
                L0 =:= 0 ->
                    {ColsAcc, NZ};
                true ->
                    LFinal = fill_col_uniform(15, XZ, L0, Opacity, Atom),
                    {array:set(XZ, LFinal, ColsAcc), true}
            end
        end,
        {ColLevels0, false},
        lists:seq(0, 255)
    ),
    case NonZero of
        false -> {empty, ColLevels1, false};
        true -> {atomics_to_nibbles(Atom), ColLevels1, false}
    end.

fill_col_uniform(-1, _XZ, L, _Opacity, _Atom) ->
    L;
fill_col_uniform(LY, XZ, L, Opacity, Atom) ->
    Cost = case L =:= 15 andalso Opacity =:= 0 of
        true -> 0;
        false -> max(1, Opacity)
    end,
    L1 = max(0, L - Cost),
    if
        L1 =:= 0 ->
            0;
        true ->
            atomics:put(Atom, XZ + (LY bsl 8) + 1, L1),
            fill_col_uniform(LY - 1, XZ, L1, Opacity, Atom)
    end.

scan_sky_mixed_section(Tuple, ColLevels0, FullSkyBin) ->
    Atom = atomics:new(4096, [{signed, false}]),
    {ColLevels1, AnyNZ, All15} = lists:foldl(
        fun(XZ, {ColsAcc, NZ, A15}) ->
            L0 = array:get(XZ, ColsAcc),
            if
                L0 =:= 0 ->
                    {ColsAcc, NZ, false};
                true ->
                    {LFinal, ColNZ, ColA15} = scan_sky_col_in_sec(15, XZ, Tuple, L0, Atom, false, true),
                    {array:set(XZ, LFinal, ColsAcc), NZ orelse ColNZ, A15 andalso ColA15}
            end
        end,
        {ColLevels0, false, true},
        lists:seq(0, 255)
    ),
    if
        not AnyNZ -> {empty, ColLevels1, false};
        All15 -> {FullSkyBin, ColLevels1, true};
        true -> {atomics_to_nibbles(Atom), ColLevels1, false}
    end.

scan_sky_col_in_sec(-1, _XZ, _Tuple, L, _Atom, NZ, A15) ->
    {L, NZ, A15};
scan_sky_col_in_sec(LY, XZ, Tuple, L, Atom, NZ, A15) ->
    Idx0 = XZ + (LY bsl 8),
    BlockId = element(Idx0 + 1, Tuple),
    Opacity = wg_blocks:light_opacity(BlockId),
    Cost = case L =:= 15 andalso Opacity =:= 0 of
        true -> 0;
        false -> max(1, Opacity)
    end,
    L1 = max(0, L - Cost),
    if
        L1 =:= 0 ->
            {0, NZ, false};
        true ->
            atomics:put(Atom, Idx0 + 1, L1),
            scan_sky_col_in_sec(LY - 1, XZ, Tuple, L1, Atom, true, A15 andalso (L1 =:= 15))
    end.

array_all_zero(Arr) ->
    array_all_zero_loop(0, Arr).

array_all_zero_loop(256, _Arr) -> true;
array_all_zero_loop(I, Arr) ->
    case array:get(I, Arr) of
        0 -> array_all_zero_loop(I + 1, Arr);
        _ -> false
    end.

init_block_light_sections(MinSec, MaxSec, SecTuples) ->
    lists:foldl(
        fun(SecIdx, Acc) ->
            case maps:find(SecIdx, SecTuples) of
                error ->
                    Acc;
                {ok, {uniform, Id}} ->
                    case wg_blocks:light_emission(Id) of
                        0 -> Acc;
                        Em ->
                            Byte = Em bor (Em bsl 4),
                            Acc#{SecIdx => binary:copy(<<Byte>>, 2048)}
                    end;
                {ok, Tuple} ->
                    case init_block_mixed_section(Tuple) of
                        empty -> Acc;
                        Bin -> Acc#{SecIdx => Bin}
                    end
            end
        end,
        #{},
        lists:seq(MinSec, MaxSec)
    ).

init_block_mixed_section(Tuple) ->
    init_block_scan(1, 4096, Tuple, undefined).

init_block_scan(I, Max, _Tuple, undefined) when I > Max ->
    empty;
init_block_scan(I, Max, _Tuple, Atom) when I > Max ->
    atomics_to_nibbles(Atom);
init_block_scan(I, Max, Tuple, Atom0) ->
    BlockId = element(I, Tuple),
    case wg_blocks:light_emission(BlockId) of
        0 ->
            init_block_scan(I + 1, Max, Tuple, Atom0);
        Em ->
            Atom = case Atom0 of
                undefined -> atomics:new(4096, [{signed, false}]);
                _ -> Atom0
            end,
            atomics:put(Atom, I, Em),
            init_block_scan(I + 1, Max, Tuple, Atom)
    end.

maybe_put_sec(_SecIdx, empty, Map) -> Map;
maybe_put_sec(SecIdx, Bin, Map) -> Map#{SecIdx => Bin}.

%%====================================================================
%% 6-Neighbor BFS Light Propagation (1x1 and 3x3)
%%====================================================================

find_region_max_active_sec(SecBlocksByChunk, MinSec, MaxSec) ->
    maps:fold(
        fun(_Coords, Secs, Best) ->
            maps:fold(
                fun
                    (SecIdx, {uniform, Id}, B) ->
                        case wg_blocks:is_air(Id) of
                            true -> B;
                            false -> max(B, SecIdx)
                        end;
                    (SecIdx, _Tuple, B) when SecIdx =< MaxSec ->
                        max(B, SecIdx);
                    (_SecIdx, _Other, B) ->
                        B
                end,
                Best,
                Secs
            )
        end,
        MinSec,
        SecBlocksByChunk
    ).

seed_sky_bfs(PrepMap, SecBlocksByChunk, CenterX, CenterZ, LightMinSec, MaxSkySec) ->
    AtomicsMap0 = maps:fold(
        fun(Coords, #worldgen_records:proto_chunk{sky_light = SkyMap}, Acc) ->
            maps:fold(
                fun(SecIdx, Bin, InnerAcc) ->
                    if
                        SecIdx >= LightMinSec, SecIdx =< MaxSkySec ->
                            InnerAcc#{{Coords, SecIdx} => nibbles_to_atomics(Bin)};
                        true ->
                            InnerAcc
                    end
                end,
                Acc,
                SkyMap
            )
        end,
        #{},
        PrepMap
    ),
    %% Seed boundary sky-light voxels that can propagate into a darker neighbor
    Seeds = maps:fold(
        fun({{CX, CZ}, SecIdx}, Atom, SeedAcc) ->
            if
                abs(CX - CenterX) > 1; abs(CZ - CenterZ) > 1 ->
                    SeedAcc;
                SecIdx < LightMinSec; SecIdx > MaxSkySec ->
                    SeedAcc;
                true ->
                    collect_sky_border_seeds(CX, CZ, SecIdx, CenterX, CenterZ, Atom, AtomicsMap0, SecBlocksByChunk, SeedAcc)
            end
        end,
        [],
        AtomicsMap0
    ),
    {AtomicsMap0, Seeds}.

collect_sky_border_seeds(CX, CZ, SecIdx, CenterX, CenterZ, Atom, AtomicsMap, SecBlocksByChunk, SeedAcc) ->
    IsCenter = (CX =:= CenterX andalso CZ =:= CenterZ),
    XRange = case IsCenter of
        true -> lists:seq(0, 15);
        false when CX < CenterX -> lists:seq(8, 15);
        false when CX > CenterX -> lists:seq(0, 7);
        false -> lists:seq(0, 15)
    end,
    ZRange = case IsCenter of
        true -> lists:seq(0, 15);
        false when CZ < CenterZ -> lists:seq(8, 15);
        false when CZ > CenterZ -> lists:seq(0, 7);
        false -> lists:seq(0, 15)
    end,
    lists:foldl(
        fun({LX, LY, LZ}, Acc) ->
            Val = atomics:get(Atom, LX + (LZ bsl 4) + (LY bsl 8) + 1),
            if
                Val =< 1 ->
                    Acc;
                true ->
                    WX = CX * 16 + LX,
                    WY = SecIdx * 16 + LY,
                    WZ = CZ * 16 + LZ,
                    case has_darker_neighbor(WX, WY, WZ, Val, AtomicsMap, SecBlocksByChunk) of
                        true -> [{WX, WY, WZ, Val} | Acc];
                        false -> Acc
                    end
            end
        end,
        SeedAcc,
        [{LX, LY, LZ} || LY <- lists:seq(0, 15), LZ <- ZRange, LX <- XRange]
    ).

seed_block_bfs(PrepMap, SecBlocksByChunk, CenterX, CenterZ, MinSec, MaxSec) ->
    {AtomicsMap, Seeds} = maps:fold(
        fun({CX, CZ} = Coords, _Proto, {AtomAcc, SeedAcc}) ->
            Secs = maps:get(Coords, SecBlocksByChunk, #{}),
            IsCenter = (CX =:= CenterX andalso CZ =:= CenterZ),
            maps:fold(
                fun
                    (SecIdx, {uniform, Id}, {AA, SA}) ->
                        case wg_blocks:light_emission(Id) of
                            0 -> {AA, SA};
                            Em ->
                                Atom = atomics:new(4096, [{signed, false}]),
                                _ = [atomics:put(Atom, I, Em) || I <- lists:seq(1, 4096)],
                                SA1 = if
                                    Em > 1 ->
                                        add_uniform_border_seeds(CX, CZ, SecIdx, Em, IsCenter, CenterX, CenterZ, SA);
                                    true ->
                                        SA
                                end,
                                {AA#{{Coords, SecIdx} => Atom}, SA1}
                        end;
                    (SecIdx, Tuple, {AA, SA}) when SecIdx >= MinSec, SecIdx =< MaxSec ->
                        seed_block_mixed(CX, CZ, SecIdx, Tuple, IsCenter, CenterX, CenterZ, AA, SA);
                    (_SecIdx, _Other, AccPair) ->
                        AccPair
                end,
                {AtomAcc, SeedAcc},
                Secs
            )
        end,
        {#{}, []},
        PrepMap
    ),
    {AtomicsMap, Seeds}.

add_uniform_border_seeds(CX, CZ, SecIdx, Em, IsCenter, CenterX, CenterZ, Acc) ->
    XR = if IsCenter -> [0, 15]; CX < CenterX -> [15]; CX > CenterX -> [0]; true -> lists:seq(0, 15) end,
    ZR = if IsCenter -> [0, 15]; CZ < CenterZ -> [15]; CZ > CenterZ -> [0]; true -> lists:seq(0, 15) end,
    [{CX * 16 + LX, SecIdx * 16 + LY, CZ * 16 + LZ, Em}
     || LY <- lists:seq(0, 15), LZ <- ZR, LX <- XR] ++ Acc.

seed_block_mixed(CX, CZ, SecIdx, Tuple, IsCenter, CenterX, CenterZ, AA, SA) ->
    seed_block_mixed_loop(1, 4096, CX, CZ, SecIdx, Tuple, IsCenter, CenterX, CenterZ, undefined, AA, SA).

seed_block_mixed_loop(I, Max, _CX, _CZ, _SecIdx, _Tuple, _IsC, _CenterX, _CenterZ, undefined, AA, SA) when I > Max ->
    {AA, SA};
seed_block_mixed_loop(I, Max, CX, CZ, SecIdx, _Tuple, _IsC, _CenterX, _CenterZ, Atom, AA, SA) when I > Max ->
    {AA#{{{CX, CZ}, SecIdx} => Atom}, SA};
seed_block_mixed_loop(I, Max, CX, CZ, SecIdx, Tuple, IsC, CenterX, CenterZ, Atom0, AA, SA) ->
    BlockId = element(I, Tuple),
    case wg_blocks:light_emission(BlockId) of
        0 ->
            seed_block_mixed_loop(I + 1, Max, CX, CZ, SecIdx, Tuple, IsC, CenterX, CenterZ, Atom0, AA, SA);
        Em ->
            Atom = case Atom0 of
                undefined -> atomics:new(4096, [{signed, false}]);
                _ -> Atom0
            end,
            atomics:put(Atom, I, Em),
            SA1 = if
                Em > 1 ->
                    Idx0 = I - 1,
                    LX = Idx0 band 15,
                    LZ = (Idx0 bsr 4) band 15,
                    LY = Idx0 bsr 8,
                    WX = CX * 16 + LX,
                    WY = SecIdx * 16 + LY,
                    WZ = CZ * 16 + LZ,
                    DistOk = IsC orelse (abs(WX - (CenterX * 16 + 8)) < 24 andalso abs(WZ - (CenterZ * 16 + 8)) < 24),
                    case DistOk of
                        true -> [{WX, WY, WZ, Em} | SA];
                        false -> SA
                    end;
                true ->
                    SA
            end,
            seed_block_mixed_loop(I + 1, Max, CX, CZ, SecIdx, Tuple, IsC, CenterX, CenterZ, Atom, AA, SA1)
    end.

has_darker_neighbor(WX, WY, WZ, Val, AtomicsMap, SecBlocksByChunk) ->
    check_n_darker(WX + 1, WY, WZ, Val, AtomicsMap, SecBlocksByChunk) orelse
    check_n_darker(WX - 1, WY, WZ, Val, AtomicsMap, SecBlocksByChunk) orelse
    check_n_darker(WX, WY + 1, WZ, Val, AtomicsMap, SecBlocksByChunk) orelse
    check_n_darker(WX, WY - 1, WZ, Val, AtomicsMap, SecBlocksByChunk) orelse
    check_n_darker(WX, WY, WZ + 1, Val, AtomicsMap, SecBlocksByChunk) orelse
    check_n_darker(WX, WY, WZ - 1, Val, AtomicsMap, SecBlocksByChunk).

check_n_darker(WX, WY, WZ, Val, AtomicsMap, SecBlocksByChunk) ->
    Coords = {WX bsr 4, WZ bsr 4},
    case maps:find(Coords, SecBlocksByChunk) of
        error -> false;
        {ok, Secs} ->
            SecIdx = WY bsr 4,
            Opacity = get_opacity_at(Secs, SecIdx, WX band 15, WY band 15, WZ band 15),
            Cost = max(1, Opacity),
            Next = Val - Cost,
            if
                Next =< 0 -> false;
                true ->
                    Cur = get_atomics_light(AtomicsMap, Coords, SecIdx, WX band 15, WY band 15, WZ band 15),
                    Next > Cur
            end
    end.

run_bfs([], AtomicsMap, _SecBlocksByChunk, _LightMinSec, _LightMaxSec) ->
    AtomicsMap;
run_bfs(Seeds, AtomicsMap, SecBlocksByChunk, LightMinSec, LightMaxSec) ->
    Q0 = queue:from_list(Seeds),
    bfs_loop(Q0, AtomicsMap, SecBlocksByChunk, LightMinSec, LightMaxSec).

bfs_loop(Q, AtomicsMap, SecBlocksByChunk, LightMinSec, LightMaxSec) ->
    case queue:out(Q) of
        {empty, _} ->
            AtomicsMap;
        {{value, {WX, WY, WZ, Level}}, Q1} ->
            if
                Level =< 1 ->
                    bfs_loop(Q1, AtomicsMap, SecBlocksByChunk, LightMinSec, LightMaxSec);
                true ->
                    {Q2, AtomicsMap1} = propagate_neighbors(
                        WX, WY, WZ, Level, Q1, AtomicsMap, SecBlocksByChunk, LightMinSec, LightMaxSec
                    ),
                    bfs_loop(Q2, AtomicsMap1, SecBlocksByChunk, LightMinSec, LightMaxSec)
            end
    end.

propagate_neighbors(WX, WY, WZ, Level, Q0, Atom0, SecBlocksByChunk, LightMinSec, LightMaxSec) ->
    {Q1, Atom1} = try_spread(WX + 1, WY, WZ, Level, Q0, Atom0, SecBlocksByChunk, LightMinSec, LightMaxSec),
    {Q2, Atom2} = try_spread(WX - 1, WY, WZ, Level, Q1, Atom1, SecBlocksByChunk, LightMinSec, LightMaxSec),
    {Q3, Atom3} = try_spread(WX, WY + 1, WZ, Level, Q2, Atom2, SecBlocksByChunk, LightMinSec, LightMaxSec),
    {Q4, Atom4} = try_spread(WX, WY - 1, WZ, Level, Q3, Atom3, SecBlocksByChunk, LightMinSec, LightMaxSec),
    {Q5, Atom5} = try_spread(WX, WY, WZ + 1, Level, Q4, Atom4, SecBlocksByChunk, LightMinSec, LightMaxSec),
    try_spread(WX, WY, WZ - 1, Level, Q5, Atom5, SecBlocksByChunk, LightMinSec, LightMaxSec).

try_spread(WX, WY, WZ, SrcLevel, Q0, AtomMap0, SecBlocksByChunk, LightMinSec, LightMaxSec) ->
    SecIdx = WY bsr 4,
    if
        SecIdx < LightMinSec; SecIdx > LightMaxSec ->
            {Q0, AtomMap0};
        true ->
            Coords = {WX bsr 4, WZ bsr 4},
            case maps:find(Coords, SecBlocksByChunk) of
                error ->
                    {Q0, AtomMap0};
                {ok, Secs} ->
                    LX = WX band 15,
                    LY = WY band 15,
                    LZ = WZ band 15,
                    Opacity = get_opacity_at(Secs, SecIdx, LX, LY, LZ),
                    Cost = max(1, Opacity),
                    NewLevel = SrcLevel - Cost,
                    if
                        NewLevel =< 0 ->
                            {Q0, AtomMap0};
                        true ->
                            Key = {Coords, SecIdx},
                            {Atom, AtomMap1} = case maps:find(Key, AtomMap0) of
                                {ok, A} -> {A, AtomMap0};
                                error ->
                                    NewA = atomics:new(4096, [{signed, false}]),
                                    {NewA, AtomMap0#{Key => NewA}}
                            end,
                            Idx1 = LX + (LZ bsl 4) + (LY bsl 8) + 1,
                            Cur = atomics:get(Atom, Idx1),
                            if
                                NewLevel > Cur ->
                                    atomics:put(Atom, Idx1, NewLevel),
                                    Q1 = if
                                        NewLevel > 1 -> queue:in({WX, WY, WZ, NewLevel}, Q0);
                                        true -> Q0
                                    end,
                                    {Q1, AtomMap1};
                                true ->
                                    {Q0, AtomMap0}
                            end
                    end
            end
    end.

get_opacity_at(Secs, SecIdx, LX, LY, LZ) ->
    case maps:find(SecIdx, Secs) of
        error -> 0;
        {ok, {uniform, Id}} -> wg_blocks:light_opacity(Id);
        {ok, Tuple} ->
            Id = element(LX + (LZ bsl 4) + (LY bsl 8) + 1, Tuple),
            wg_blocks:light_opacity(Id)
    end.

get_atomics_light(AtomMap, Coords, SecIdx, LX, LY, LZ) ->
    case maps:find({Coords, SecIdx}, AtomMap) of
        error -> 0;
        {ok, Atom} -> atomics:get(Atom, LX + (LZ bsl 4) + (LY bsl 8) + 1)
    end.

extract_center_nibble_map(Center, LightMinSec, LightMaxSec, AtomicsMap, FallbackMap) ->
    lists:foldl(
        fun(SecIdx, Acc) ->
            case maps:find({Center, SecIdx}, AtomicsMap) of
                {ok, Atom} ->
                    case atomics_is_zero(Atom, 1) of
                        true -> Acc;
                        false -> Acc#{SecIdx => atomics_to_nibbles(Atom)}
                    end;
                error ->
                    case maps:find(SecIdx, FallbackMap) of
                        {ok, Bin} -> Acc#{SecIdx => Bin};
                        error -> Acc
                    end
            end
        end,
        #{},
        lists:seq(LightMinSec, LightMaxSec)
    ).

%%====================================================================
%% Nibble Packing / Unpacking
%%====================================================================

nibbles_to_atomics(Bin) when is_binary(Bin), byte_size(Bin) =:= 2048 ->
    Atom = atomics:new(4096, [{signed, false}]),
    unpack_bin_to_atomics(Bin, 1, Atom),
    Atom.

unpack_bin_to_atomics(<<>>, _Idx, _Atom) ->
    ok;
unpack_bin_to_atomics(<<B:8, Rest/binary>>, Idx, Atom) ->
    Lo = B band 16#0F,
    Hi = (B bsr 4) band 16#0F,
    case Lo of 0 -> ok; _ -> atomics:put(Atom, Idx, Lo) end,
    case Hi of 0 -> ok; _ -> atomics:put(Atom, Idx + 1, Hi) end,
    unpack_bin_to_atomics(Rest, Idx + 2, Atom).

atomics_to_nibbles(Atom) ->
    list_to_binary([
        (atomics:get(Atom, I) band 16#0F) bor ((atomics:get(Atom, I + 1) band 16#0F) bsl 4)
        || I <- lists:seq(1, 4095, 2)
    ]).

atomics_is_zero(_Atom, I) when I > 4096 -> true;
atomics_is_zero(Atom, I) ->
    case atomics:get(Atom, I) of
        0 -> atomics_is_zero(Atom, I + 1);
        _ -> false
    end.

encode_nibble_list([], Acc) ->
    list_to_binary(lists:reverse(Acc));
encode_nibble_list([A, B | Rest], Acc) ->
    Byte = (A band 16#0F) bor ((B band 16#0F) bsl 4),
    encode_nibble_list(Rest, [Byte | Acc]).

pack_light_layers(LightMinSec, LightMaxSec, LayerMap) ->
    {Mask, EmptyMask, ArrRev} = lists:foldl(
        fun(SecIdx, {MaskAcc, EmptyAcc, ArrRev0}) ->
            BitIdx = SecIdx - LightMinSec,
            Bit = 1 bsl BitIdx,
            case maps:find(SecIdx, LayerMap) of
                {ok, Bin} when is_binary(Bin), byte_size(Bin) =:= 2048 ->
                    case is_all_zero_bin(Bin) of
                        true ->
                            {MaskAcc, EmptyAcc bor Bit, ArrRev0};
                        false ->
                            Prefixed = <<?VARINT_2048/binary, Bin/binary>>,
                            {MaskAcc bor Bit, EmptyAcc, [Prefixed | ArrRev0]}
                    end;
                _ ->
                    {MaskAcc, EmptyAcc bor Bit, ArrRev0}
            end
        end,
        {0, 0, []},
        lists:seq(LightMinSec, LightMaxSec)
    ),
    {Mask, EmptyMask, lists:reverse(ArrRev)}.

is_all_zero_bin(<<0:16384>>) -> true;
is_all_zero_bin(_) -> false.

get_nibble_from_map(Map, LocalX, WorldY, LocalZ) ->
    SecIdx = WorldY bsr 4,
    case maps:find(SecIdx, Map) of
        error -> 0;
        {ok, Bin} -> decode_nibble_at(Bin, LocalX, WorldY band 15, LocalZ)
    end.
