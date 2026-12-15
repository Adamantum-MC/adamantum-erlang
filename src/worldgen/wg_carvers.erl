-module(wg_carvers).
-moduledoc """
Minecraft 26.2 cave and canyon carvers (`carvers` stage).

Loads all `registry/worldgen/configured_carver/*.json` definitions into
`persistent_term` (`cave`, `cave_extra_underground`, `canyon`, `nether_cave`),
scans a 17x17 (`-8..8`) origin chunk neighborhood per active biome carver,
carves tunnels, rooms, branches, and canyons without overwriting bedrock or
draining adjacent bodies of water, and records carved voxels in
`#proto_chunk.carver_mask`.
""".

-export_type([carver_def/0]).

-export([
    init/0,
    init/1,
    is_initialized/0,
    ensure_initialized/0,
    get_carver/1,
    all_carvers/0,
    apply_carvers/2,
    is_carved/5,
    carved_count/1
]).

-define(PT_KEY, {wg_carvers, registry}).
-define(DEFAULT_CARVER_DIR, "registry/worldgen/configured_carver").
-define(CARVER_RANGE, 8).

-record #carver_def{
    name :: binary(),
    type :: cave | canyon | nether_cave,
    probability :: float(),
    y_provider :: term(),
    y_scale :: term(),
    lava_level :: term(),
    replaceable :: binary() | [binary()],
    horiz_mult :: term(),
    vert_mult :: term(),
    floor_level :: term(),
    vert_rot :: term(),
    canyon_shape :: map()
}.

-type carver_def() :: #carver_def{}.

%%====================================================================
%% Lifecycle & Registry API
%%====================================================================

-doc "Initialize configured carvers registry from default directory.".
-spec init() -> ok | {error, term()}.
init() ->
    init(#{}).

-doc "Initialize configured carvers registry with optional `#{carver_dir => Dir}`.".
-spec init(map()) -> ok | {error, term()}.
init(Opts) when is_map(Opts) ->
    Dir = case maps:find(carver_dir, Opts) of
        {ok, D} when is_list(D); is_binary(D) -> D;
        _ -> ?DEFAULT_CARVER_DIR
    end,
    case persistent_term:get(?PT_KEY, undefined) of
        #{dir := Dir} ->
            ok;
        _ ->
            try
                Carvers = load_carvers(Dir),
                persistent_term:put(?PT_KEY, #{dir => Dir, carvers => Carvers}),
                ok
            catch
                throw:{invalid_carver_config, Reason} ->
                    {error, Reason}
            end
    end.

-doc "Return `true` if `wg_carvers` has been initialized.".
-spec is_initialized() -> boolean().
is_initialized() ->
    persistent_term:get(?PT_KEY, undefined) =/= undefined.

-doc "Ensure `wg_carvers` is initialized, loading defaults if needed.".
-spec ensure_initialized() -> ok.
ensure_initialized() ->
    case is_initialized() of
        true -> ok;
        false -> ok = init()
    end.

-doc "Look up a compiled `#carver_def{}` by identifier (e.g. `<<\"minecraft:cave\">>`).".
-spec get_carver(binary()) -> carver_def().
get_carver(Name) when is_binary(Name) ->
    ensure_initialized(),
    #{carvers := Map} = persistent_term:get(?PT_KEY),
    case maps:find(Name, Map) of
        {ok, Def} -> Def;
        error -> error({unknown_carver, Name})
    end.

-doc "Return all loaded configured carver definitions keyed by identifier.".
-spec all_carvers() -> #{binary() => carver_def()}.
all_carvers() ->
    ensure_initialized(),
    #{carvers := Map} = persistent_term:get(?PT_KEY),
    Map.

%%====================================================================
%% Stage Execution & Bitmask Inspection
%%====================================================================

-doc "Execute the `carvers` stage on `#proto_chunk{}`.".
-spec apply_carvers(#worldgen_records:proto_chunk{}, #worldgen_records:wg_seed_config{}) ->
    #worldgen_records:proto_chunk{}.
apply_carvers(
    #worldgen_records:proto_chunk{} = ProtoChunk,
    #worldgen_records:wg_seed_config{noise_router = undefined}
) ->
    ProtoChunk#worldgen_records:proto_chunk{status = carvers};
apply_carvers(
    #worldgen_records:proto_chunk{
        x = ChunkX,
        z = ChunkZ,
        min_y = MinY,
        max_y = MaxY,
        biomes = RawBiomes,
        aquifer_state = AquiferState
    } = ProtoChunk,
    #worldgen_records:wg_seed_config{
        seed = Seed,
        legacy_random_source = LegacyRandom,
        default_block = DefaultBlock
    }
) ->
    ensure_initialized(),
    wg_blocks:ensure_initialized(),
    wg_biome_source:ensure_initialized(),
    Height = MaxY - MinY,
    ActiveCarverNames = collect_chunk_carvers(RawBiomes),
    CarversMap = all_carvers(),
    Region0 = wg_region:from_proto_chunk(ProtoChunk),
    Ctx = #{
        target_cx => ChunkX,
        target_cz => ChunkZ,
        base_x => ChunkX * 16,
        base_z => ChunkZ * 16,
        min_y => MinY,
        max_y => MaxY,
        height => Height,
        seed => Seed,
        legacy => LegacyRandom,
        aquifer => AquiferState,
        default_block => DefaultBlock,
        cave_air => wg_blocks:cave_air(),
        lava => wg_blocks:lava(),
        water => wg_blocks:water(),
        bedrock => wg_blocks:bedrock()
    },
    {RegionFinal, MaskMapFinal} = lists:foldl(
        fun(CarverName, {RegAcc, MaskAcc}) ->
            case maps:find(CarverName, CarversMap) of
                {ok, CarverDef} ->
                    run_carver_for_chunk(CarverDef, Ctx, RegAcc, MaskAcc);
                error ->
                    {RegAcc, MaskAcc}
            end
        end,
        {Region0, #{}},
        ActiveCarverNames
    ),
    Proto1 = wg_region:to_proto_chunk(RegionFinal),
    MaskBin = pack_carver_mask(MaskMapFinal, MinY, Height),
    Proto1#worldgen_records:proto_chunk{
        status = carvers,
        carver_mask = MaskBin
    }.

-doc "Check whether local `{LocalX, WorldY, LocalZ}` was carved in `ProtoChunk` or `MaskBin`.".
-spec is_carved(#worldgen_records:proto_chunk{} | binary() | undefined, integer(), 0..15, integer(), 0..15) ->
    boolean().
is_carved(#worldgen_records:proto_chunk{carver_mask = Mask, min_y = MinY}, _MinYArg, LocalX, WorldY, LocalZ) ->
    is_carved(Mask, MinY, LocalX, WorldY, LocalZ);
is_carved(undefined, _MinY, _LocalX, _WorldY, _LocalZ) ->
    false;
is_carved(MaskBin, MinY, LocalX, WorldY, LocalZ)
  when is_binary(MaskBin), LocalX >= 0, LocalX =< 15, LocalZ >= 0, LocalZ =< 15 ->
    RelY = WorldY - MinY,
    if
        RelY < 0 ->
            false;
        true ->
            BitIdx = (RelY bsl 8) bor (LocalZ bsl 4) bor LocalX,
            ByteIdx = BitIdx bsr 3,
            if
                ByteIdx >= byte_size(MaskBin) ->
                    false;
                true ->
                    Byte = binary:at(MaskBin, ByteIdx),
                    (Byte band (1 bsl (BitIdx band 7))) =/= 0
            end
    end;
is_carved(_, _, _, _, _) ->
    false.

-doc "Count total carved voxels in a packed `#proto_chunk.carver_mask` binary.".
-spec carved_count(binary() | undefined) -> non_neg_integer().
carved_count(undefined) ->
    0;
carved_count(MaskBin) when is_binary(MaskBin) ->
    count_bits_bin(MaskBin, 0).

%%====================================================================
%% Carver Execution
%%====================================================================

collect_chunk_carvers(RawBiomes) ->
    BiomeIds = maps:fold(
        fun
            (_SecIdx, Id, Acc) when is_integer(Id) ->
                Acc#{Id => true};
            (_SecIdx, List, Acc) when is_list(List) ->
                lists:foldl(fun(Id, A) -> A#{Id => true} end, Acc, List)
        end,
        #{},
        RawBiomes
    ),
    CarverSet = maps:fold(
        fun(BiomeId, true, Acc) ->
            lists:foldl(
                fun(CName, A) -> A#{CName => true} end,
                Acc,
                wg_biome_source:biome_carvers(BiomeId)
            )
        end,
        #{},
        BiomeIds
    ),
    lists:sort(maps:keys(CarverSet)).

run_carver_for_chunk(
    #carver_def{name = Name, probability = Prob} = Carver,
    #{target_cx := TargetCX, target_cz := TargetCZ, seed := Seed, legacy := Legacy} = Ctx,
    Region0,
    Mask0
) ->
    Salt = carver_salt(Name),
    lists:foldl(
        fun({OCX, OCZ}, {RegAcc, MaskAcc}) ->
            Rng0 = carver_rng(Seed, OCX, OCZ, Salt, Legacy),
            {Roll, Rng1} = wg_random:next_float(Rng0),
            if
                Roll >= Prob ->
                    {RegAcc, MaskAcc};
                true ->
                    carve_from_origin(Carver, OCX, OCZ, Rng1, Ctx, RegAcc, MaskAcc)
            end
        end,
        {Region0, Mask0},
        [
            {TargetCX + DX, TargetCZ + DZ}
            || DX <- lists:seq(-?CARVER_RANGE, ?CARVER_RANGE),
               DZ <- lists:seq(-?CARVER_RANGE, ?CARVER_RANGE)
        ]
    ).

carve_from_origin(
    #carver_def{type = Type} = Carver,
    OCX, OCZ, Rng0, Ctx, Reg0, Mask0
) when Type =:= cave; Type =:= nether_cave ->
    {Count0, Rng1} = wg_random:next_int(15, Rng0),
    {Count1, Rng2} = wg_random:next_int(Count0 + 1, Rng1),
    {TunnelCount, Rng3} = wg_random:next_int(Count1 + 1, Rng2),
    %% Extra vertical range for deeper cave systems
    carve_cave_starts(0, TunnelCount, Carver, OCX, OCZ, Rng3, Ctx, Reg0, Mask0);
carve_from_origin(
    #carver_def{type = canyon} = Carver,
    OCX, OCZ, Rng0,
    #{min_y := MinY, height := Height} = Ctx,
    Reg0, Mask0
) ->
    {XOff, Rng1} = wg_random:next_int(16, Rng0),
    {ZOff, Rng2} = wg_random:next_int(16, Rng1),
    StartX = float(OCX * 16 + XOff),
    StartZ = float(OCZ * 16 + ZOff),
    {StartYInt, Rng3} = sample_height(Carver#carver_def.y_provider, MinY, Height, Rng2),
    StartY = float(StartYInt),
    {Yaw0, Rng4} = wg_random:next_float(Rng3),
    Yaw = Yaw0 * 6.283185307179586,
    {Pitch, Rng5} = sample_float(Carver#carver_def.vert_rot, Rng4),
    {YScale, Rng6} = sample_float(Carver#carver_def.y_scale, Rng5),
    Shape = Carver#carver_def.canyon_shape,
    {Thickness, Rng7} = sample_float(maps:get(thickness, Shape, 3.0), Rng6),
    {DistFactor, Rng8} = sample_float(maps:get(distance_factor, Shape, 1.0), Rng7),
    {HorizFactor, Rng9} = sample_float(maps:get(horizontal_radius_factor, Shape, 1.0), Rng8),
    {BranchCount0, Rng10} = wg_random:next_int(112, Rng9),
    BranchCount = 112 - wg_random_val(Rng10, 4, BranchCount0),
    {SeedVal, _Rng11} = wg_random:next_long(Rng10),
    CanyonRng = wg_random:legacy_from_seed(SeedVal),
    WidthFactors = build_canyon_width_factors(Height, CanyonRng, Shape),
    carve_canyon_tunnel(
        0, BranchCount, StartX, StartY, StartZ, Thickness, Yaw, Pitch,
        0.0, 0.0, YScale, DistFactor, HorizFactor, WidthFactors, CanyonRng,
        Carver, Ctx, Reg0, Mask0
    ).

wg_random_val(_Rng, MaxOffset, Base) ->
    Base rem (MaxOffset + 1).

carve_cave_starts(I, Total, _Carver, _OCX, _OCZ, _Rng, _Ctx, Reg, Mask) when I >= Total ->
    {Reg, Mask};
carve_cave_starts(I, Total, Carver, OCX, OCZ, Rng0, #{min_y := MinY, height := Height} = Ctx, Reg0, Mask0) ->
    {XOff, Rng1} = wg_random:next_int(16, Rng0),
    {ZOff, Rng2} = wg_random:next_int(16, Rng1),
    StartX = float(OCX * 16 + XOff),
    StartZ = float(OCZ * 16 + ZOff),
    {StartYInt, Rng3} = sample_height(Carver#carver_def.y_provider, MinY, Height, Rng2),
    StartY = float(StartYInt),
    {HorizMult, Rng4} = sample_float(Carver#carver_def.horiz_mult, Rng3),
    {VertMult, Rng5} = sample_float(Carver#carver_def.vert_mult, Rng4),
    {FloorLevel, Rng6} = sample_float(Carver#carver_def.floor_level, Rng5),
    {YScale, Rng7} = sample_float(Carver#carver_def.y_scale, Rng6),
    {RoomRoll, Rng8} = wg_random:next_int(4, Rng7),
    {NumSub, Rng9, Reg1, Mask1} = case RoomRoll =:= 0 of
        true ->
            {RScale, R9a} = wg_random:next_float(Rng8),
            {SubRoll, R9b} = wg_random:next_int(4, R9a),
            RoomR = 1.0 + RScale * 6.0,
            {RegR, MaskR} = carve_room(
                StartX, StartY, StartZ, RoomR * HorizMult, (RoomR * 0.5) * VertMult,
                FloorLevel, Carver, Ctx, Reg0, Mask0
            ),
            {1 + SubRoll, R9b, RegR, MaskR};
        false ->
            {1, Rng8, Reg0, Mask0}
    end,
    {Reg2, Mask2, RngFinal} = carve_cave_subtunnels(
        0, NumSub, StartX, StartY, StartZ, HorizMult, VertMult, FloorLevel, YScale,
        Carver, Rng9, Ctx, Reg1, Mask1
    ),
    carve_cave_starts(I + 1, Total, Carver, OCX, OCZ, RngFinal, Ctx, Reg2, Mask2).

carve_cave_subtunnels(J, NumSub, _SX, _SY, _SZ, _HM, _VM, _FL, _YS, _Carver, Rng, _Ctx, Reg, Mask) when J >= NumSub ->
    {Reg, Mask, Rng};
carve_cave_subtunnels(J, NumSub, SX, SY, SZ, HM, VM, FL, YS, Carver, Rng0, Ctx, Reg0, Mask0) ->
    {YawF, Rng1} = wg_random:next_float(Rng0),
    Yaw = YawF * 6.283185307179586,
    {PitchF, Rng2} = wg_random:next_float(Rng1),
    Pitch = (PitchF - 0.5) / 4.0,
    {W0, Rng3} = wg_random:next_float(Rng2),
    {W1, Rng4} = wg_random:next_float(Rng3),
    {WideRoll, Rng5} = wg_random:next_int(10, Rng4),
    Thickness0 = W0 * 2.0 + W1,
    Thickness = case WideRoll of
        0 ->
            {W2, Rng5a} = wg_random:next_float(Rng5),
            {W3, _Rng5b} = wg_random:next_float(Rng5a),
            Thickness0 * (W2 * W3 * 3.0 + 1.0);
        _ ->
            Thickness0
    end,
    {BranchLenBase, Rng6} = wg_random:next_int(112, Rng5),
    {LenReduce, Rng7} = wg_random:next_int(max(1, BranchLenBase div 4), Rng6),
    BranchLen = max(16, 112 - LenReduce),
    {TunnelSeed, Rng8} = wg_random:next_long(Rng7),
    TunnelRng = wg_random:legacy_from_seed(TunnelSeed),
    {Reg1, Mask1} = carve_tunnel(
        0, BranchLen, SX, SY, SZ, Thickness, Yaw, Pitch,
        0.0, 0.0, HM, VM, FL, YS, 0, TunnelRng, Carver, Ctx, Reg0, Mask0
    ),
    carve_cave_subtunnels(J + 1, NumSub, SX, SY, SZ, HM, VM, FL, YS, Carver, Rng8, Ctx, Reg1, Mask1).

carve_room(X, Y, Z, HorizR, VertR, FloorLevel, Carver, Ctx, Reg, Mask) ->
    carve_ellipsoid(X, Y, Z, HorizR, VertR, FloorLevel, Carver, Ctx, Reg, Mask).

carve_tunnel(
    Step, TotalSteps, _X, _Y, _Z, _Thick, _Yaw, _Pitch,
    _YawVel, _PitchVel, _HM, _VM, _FL, _YS, _Depth, _Rng, _Carver, _Ctx, Reg, Mask
) when Step >= TotalSteps ->
    {Reg, Mask};
carve_tunnel(
    Step, TotalSteps, X, Y, Z, Thick, Yaw, Pitch,
    YawVel, PitchVel, HM, VM, FL, YS, Depth, Rng0, Carver,
    #{base_x := BaseX, base_z := BaseZ} = Ctx, Reg0, Mask0
) ->
    Progress = float(Step) / float(TotalSteps),
    HorizR = (1.5 + math:sin(Progress * math:pi()) * Thick) * HM,
    VertR = HorizR * YS * VM,
    CosPitch = math:cos(Pitch),
    NextX = X + math:cos(Yaw) * CosPitch,
    NextY = Y + math:sin(Pitch),
    NextZ = Z + math:sin(Yaw) * CosPitch,
    NextPitch0 = case Thick > 1.0 of
        true -> Pitch * 0.92;
        false -> Pitch * 0.7
    end,
    NextPitch = NextPitch0 + PitchVel * 0.1,
    NextYaw = Yaw + YawVel * 0.1,
    {R1, Rng1} = wg_random:next_float(Rng0),
    {R2, Rng2} = wg_random:next_float(Rng1),
    {R3, Rng3} = wg_random:next_float(Rng2),
    {R4, Rng4} = wg_random:next_float(Rng3),
    NextPitchVel = PitchVel * 0.75 + (R1 - R2) * R3 * 2.0,
    NextYawVel = YawVel * 0.9 + (R4 - 0.5) * 2.0,
    %% Occasional branch split at midpoint
    {Reg1, Mask1, Rng5} = case Depth < 1 andalso Step =:= (TotalSteps bsr 1) andalso Thick > 1.0 of
        true ->
            {BThick1, Ra} = wg_random:next_float(Rng4),
            {BThick2, Rb} = wg_random:next_float(Ra),
            {BSeed1, Rc} = wg_random:next_long(Rb),
            {BSeed2, Rd} = wg_random:next_long(Rc),
            {RegA, MaskA} = carve_tunnel(
                Step, TotalSteps, NextX, NextY, NextZ, BThick1 * 0.5 + 0.5,
                Yaw - (math:pi() / 2.0), Pitch / 3.0, 0.0, 0.0,
                HM, VM, FL, YS, Depth + 1, wg_random:legacy_from_seed(BSeed1),
                Carver, Ctx, Reg0, Mask0
            ),
            {RegB, MaskB} = carve_tunnel(
                Step, TotalSteps, NextX, NextY, NextZ, BThick2 * 0.5 + 0.5,
                Yaw + (math:pi() / 2.0), Pitch / 3.0, 0.0, 0.0,
                HM, VM, FL, YS, Depth + 1, wg_random:legacy_from_seed(BSeed2),
                Carver, Ctx, RegA, MaskA
            ),
            {RegB, MaskB, Rd};
        false ->
            {Reg0, Mask0, Rng4}
    end,
    {SkipRoll, Rng6} = wg_random:next_int(4, Rng5),
    {Reg2, Mask2} = case SkipRoll =/= 0 andalso ellipsoid_overlaps_chunk(NextX, NextZ, HorizR, BaseX, BaseZ) of
        true ->
            carve_ellipsoid(NextX, NextY, NextZ, HorizR, VertR, FL, Carver, Ctx, Reg1, Mask1);
        false ->
            {Reg1, Mask1}
    end,
    carve_tunnel(
        Step + 1, TotalSteps, NextX, NextY, NextZ, Thick, NextYaw, NextPitch,
        NextYawVel, NextPitchVel, HM, VM, FL, YS, Depth, Rng6, Carver, Ctx, Reg2, Mask2
    ).

build_canyon_width_factors(Height, Rng0, Shape) ->
    Smoothness = max(1, maps:get(width_smoothness, Shape, 3)),
    build_canyon_wf_loop(0, Height, 1.0, Smoothness, Rng0, []).

build_canyon_wf_loop(I, Height, _F, _Smoothness, _Rng, Acc) when I >= Height ->
    list_to_tuple(lists:reverse(Acc));
build_canyon_wf_loop(I, Height, F0, Smoothness, Rng0, Acc) ->
    {Roll, Rng1} = wg_random:next_int(Smoothness, Rng0),
    {F1, Rng2} = case Roll =:= 0 of
        true ->
            {RF, R2} = wg_random:next_float(Rng1),
            {1.0 + RF * RF, R2};
        false ->
            {F0, Rng1}
    end,
    Val = F1 * F1,
    build_canyon_wf_loop(I + 1, Height, F1, Smoothness, Rng2, [Val | Acc]).

carve_canyon_tunnel(
    Step, TotalSteps, _X, _Y, _Z, _Thick, _Yaw, _Pitch,
    _YawVel, _PitchVel, _YS, _DF, _HF, _WF, _Rng, _Carver, _Ctx, Reg, Mask
) when Step >= TotalSteps ->
    {Reg, Mask};
carve_canyon_tunnel(
    Step, TotalSteps, X, Y, Z, Thick, Yaw, Pitch,
    YawVel, PitchVel, YS, DF, HF, WF, Rng0, Carver,
    #{base_x := BaseX, base_z := BaseZ} = Ctx, Reg0, Mask0
) ->
    Progress = float(Step) / float(TotalSteps),
    HorizR = (1.5 + math:sin(Progress * math:pi()) * Thick) * HF,
    VertR = HorizR * YS,
    CosPitch = math:cos(Pitch),
    NextX = X + math:cos(Yaw) * CosPitch * DF,
    NextY = Y + math:sin(Pitch),
    NextZ = Z + math:sin(Yaw) * CosPitch * DF,
    NextPitch = (Pitch * 0.7) + PitchVel * 0.05,
    NextYaw = Yaw + YawVel * 0.05,
    {R1, Rng1} = wg_random:next_float(Rng0),
    {R2, Rng2} = wg_random:next_float(Rng1),
    {R3, Rng3} = wg_random:next_float(Rng2),
    {R4, Rng4} = wg_random:next_float(Rng3),
    NextPitchVel = PitchVel * 0.8 + (R1 - R2) * R3 * 2.0,
    NextYawVel = YawVel * 0.5 + (R4 - 0.5) * 2.0,
    {SkipRoll, Rng5} = wg_random:next_int(4, Rng4),
    {Reg1, Mask1} = case SkipRoll =/= 0 andalso ellipsoid_overlaps_chunk(NextX, NextZ, HorizR * 1.5, BaseX, BaseZ) of
        true ->
            carve_canyon_slice(NextX, NextY, NextZ, HorizR, VertR, WF, Carver, Ctx, Reg0, Mask0);
        false ->
            {Reg0, Mask0}
    end,
    carve_canyon_tunnel(
        Step + 1, TotalSteps, NextX, NextY, NextZ, Thick, NextYaw, NextPitch,
        NextYawVel, NextPitchVel, YS, DF, HF, WF, Rng5, Carver, Ctx, Reg1, Mask1
    ).

ellipsoid_overlaps_chunk(CX, CZ, HorizR, BaseX, BaseZ) ->
    Margin = HorizR + 2.0,
    CX + Margin >= float(BaseX) andalso CX - Margin =< float(BaseX + 15) andalso
    CZ + Margin >= float(BaseZ) andalso CZ - Margin =< float(BaseZ + 15).

carve_ellipsoid(
    CX, CY, CZ, HorizR, VertR, FloorLevel,
    Carver,
    #{base_x := BaseX, base_z := BaseZ, min_y := MinY, max_y := MaxY} = Ctx,
    Reg0, Mask0
) when HorizR > 0.2, VertR > 0.2 ->
    MinX = max(BaseX, trunc(math:floor(CX - HorizR)) - 1),
    MaxX = min(BaseX + 15, trunc(math:ceil(CX + HorizR)) + 1),
    MinZ = max(BaseZ, trunc(math:floor(CZ - HorizR)) - 1),
    MaxZ = min(BaseZ + 15, trunc(math:ceil(CZ + HorizR)) + 1),
    MinWY = max(MinY + 1, trunc(math:floor(CY - VertR)) - 1),
    MaxWY = min(MaxY - 2, trunc(math:ceil(CY + VertR)) + 1),
    if
        MinX > MaxX; MinZ > MaxZ; MinWY > MaxWY ->
            {Reg0, Mask0};
        true ->
            case has_water_nearby(MinX, MaxX, MinWY, MaxWY, MinZ, MaxZ, Reg0) of
                true ->
                    {Reg0, Mask0};
                false ->
                    LavaLevel = resolve_anchor(Carver#carver_def.lava_level, MinY, MaxY - MinY),
                    RepTag = Carver#carver_def.replaceable,
                    InvH2 = 1.0 / (HorizR * HorizR),
                    InvV2 = 1.0 / (VertR * VertR),
                    carve_ellipsoid_x(
                        MinX, MaxX, MinZ, MaxZ, MinWY, MaxWY,
                        CX, CY, CZ, InvH2, InvV2, FloorLevel, LavaLevel, RepTag,
                        Ctx, Reg0, Mask0
                    )
            end
    end;
carve_ellipsoid(_CX, _CY, _CZ, _HR, _VR, _FL, _Carver, _Ctx, Reg, Mask) ->
    {Reg, Mask}.

carve_ellipsoid_x(WX, MaxX, _MinZ, _MaxZ, _MinY, _MaxY, _CX, _CY, _CZ, _IH, _IV, _FL, _LL, _RT, _Ctx, Reg, Mask)
  when WX > MaxX ->
    {Reg, Mask};
carve_ellipsoid_x(WX, MaxX, MinZ, MaxZ, MinY, MaxY, CX, CY, CZ, IH, IV, FL, LL, RT, Ctx, Reg0, Mask0) ->
    DX = (float(WX) + 0.5 - CX),
    DX2 = DX * DX * IH,
    {Reg1, Mask1} = if
        DX2 >= 1.0 ->
            {Reg0, Mask0};
        true ->
            carve_ellipsoid_z(
                MinZ, MaxZ, WX, DX2, MinY, MaxY,
                CY, CZ, IH, IV, FL, LL, RT, Ctx, Reg0, Mask0
            )
    end,
    carve_ellipsoid_x(WX + 1, MaxX, MinZ, MaxZ, MinY, MaxY, CX, CY, CZ, IH, IV, FL, LL, RT, Ctx, Reg1, Mask1).

carve_ellipsoid_z(WZ, MaxZ, _WX, _DX2, _MinY, _MaxY, _CY, _CZ, _IH, _IV, _FL, _LL, _RT, _Ctx, Reg, Mask)
  when WZ > MaxZ ->
    {Reg, Mask};
carve_ellipsoid_z(WZ, MaxZ, WX, DX2, MinY, MaxY, CY, CZ, IH, IV, FL, LL, RT, Ctx, Reg0, Mask0) ->
    DZ = (float(WZ) + 0.5 - CZ),
    DXZ2 = DX2 + DZ * DZ * IH,
    {Reg1, Mask1} = if
        DXZ2 >= 1.0 ->
            {Reg0, Mask0};
        true ->
            carve_ellipsoid_y(
                MaxY, MinY, WX, WZ, DXZ2, CY, IV, FL, LL, RT, Ctx, Reg0, Mask0
            )
    end,
    carve_ellipsoid_z(WZ + 1, MaxZ, WX, DX2, MinY, MaxY, CY, CZ, IH, IV, FL, LL, RT, Ctx, Reg1, Mask1).

carve_ellipsoid_y(WY, MinY, _WX, _WZ, _DXZ2, _CY, _IV, _FL, _LL, _RT, _Ctx, Reg, Mask)
  when WY < MinY ->
    {Reg, Mask};
carve_ellipsoid_y(WY, MinY, WX, WZ, DXZ2, CY, IV, FL, LL, RT, Ctx, Reg0, Mask0) ->
    DY = (float(WY) + 0.5 - CY),
    DYNorm = DY * math:sqrt(IV),
    {Reg1, Mask1} = if
        DYNorm =< FL ->
            {Reg0, Mask0};
        DXZ2 + (DY * DY * IV) >= 1.0 ->
            {Reg0, Mask0};
        true ->
            try_carve_block(WX, WY, WZ, LL, RT, Ctx, Reg0, Mask0)
    end,
    carve_ellipsoid_y(WY - 1, MinY, WX, WZ, DXZ2, CY, IV, FL, LL, RT, Ctx, Reg1, Mask1).

carve_canyon_slice(
    CX, CY, CZ, HorizR, VertR, WF, Carver,
    #{base_x := BaseX, base_z := BaseZ, min_y := MinY, max_y := MaxY} = Ctx,
    Reg0, Mask0
) when HorizR > 0.2, VertR > 0.2 ->
    MaxHoriz = HorizR * 1.5,
    MinX = max(BaseX, trunc(math:floor(CX - MaxHoriz)) - 1),
    MaxX = min(BaseX + 15, trunc(math:ceil(CX + MaxHoriz)) + 1),
    MinZ = max(BaseZ, trunc(math:floor(CZ - MaxHoriz)) - 1),
    MaxZ = min(BaseZ + 15, trunc(math:ceil(CZ + MaxHoriz)) + 1),
    MinWY = max(MinY + 1, trunc(math:floor(CY - VertR)) - 1),
    MaxWY = min(MaxY - 2, trunc(math:ceil(CY + VertR)) + 1),
    if
        MinX > MaxX; MinZ > MaxZ; MinWY > MaxWY ->
            {Reg0, Mask0};
        true ->
            case has_water_nearby(MinX, MaxX, MinWY, MaxWY, MinZ, MaxZ, Reg0) of
                true ->
                    {Reg0, Mask0};
                false ->
                    LavaLevel = resolve_anchor(Carver#carver_def.lava_level, MinY, MaxY - MinY),
                    RepTag = Carver#carver_def.replaceable,
                    InvH2 = 1.0 / (HorizR * HorizR),
                    InvV2 = 1.0 / (VertR * VertR),
                    carve_canyon_x(
                        MinX, MaxX, MinZ, MaxZ, MinWY, MaxWY,
                        CX, CY, CZ, InvH2, InvV2, WF, LavaLevel, RepTag, Ctx, Reg0, Mask0
                    )
            end
    end;
carve_canyon_slice(_CX, _CY, _CZ, _HR, _VR, _WF, _Carver, _Ctx, Reg, Mask) ->
    {Reg, Mask}.

carve_canyon_x(WX, MaxX, _MinZ, _MaxZ, _MinY, _MaxY, _CX, _CY, _CZ, _IH, _IV, _WF, _LL, _RT, _Ctx, Reg, Mask)
  when WX > MaxX ->
    {Reg, Mask};
carve_canyon_x(WX, MaxX, MinZ, MaxZ, MinY, MaxY, CX, CY, CZ, IH, IV, WF, LL, RT, Ctx, Reg0, Mask0) ->
    DX = float(WX) + 0.5 - CX,
    DX2 = DX * DX * IH,
    {Reg1, Mask1} = carve_canyon_z(
        MinZ, MaxZ, WX, DX2, MinY, MaxY, CY, CZ, IH, IV, WF, LL, RT, Ctx, Reg0, Mask0
    ),
    carve_canyon_x(WX + 1, MaxX, MinZ, MaxZ, MinY, MaxY, CX, CY, CZ, IH, IV, WF, LL, RT, Ctx, Reg1, Mask1).

carve_canyon_z(WZ, MaxZ, _WX, _DX2, _MinY, _MaxY, _CY, _CZ, _IH, _IV, _WF, _LL, _RT, _Ctx, Reg, Mask)
  when WZ > MaxZ ->
    {Reg, Mask};
carve_canyon_z(WZ, MaxZ, WX, DX2, MinY, MaxY, CY, CZ, IH, IV, WF, LL, RT, Ctx, Reg0, Mask0) ->
    DZ = float(WZ) + 0.5 - CZ,
    DXZ2 = DX2 + DZ * DZ * IH,
    {Reg1, Mask1} = carve_canyon_y(
        MaxY, MinY, WX, WZ, DXZ2, CY, IV, WF, LL, RT, Ctx, Reg0, Mask0
    ),
    carve_canyon_z(WZ + 1, MaxZ, WX, DX2, MinY, MaxY, CY, CZ, IH, IV, WF, LL, RT, Ctx, Reg1, Mask1).

carve_canyon_y(WY, MinY, _WX, _WZ, _DXZ2, _CY, _IV, _WF, _LL, _RT, _Ctx, Reg, Mask)
  when WY < MinY ->
    {Reg, Mask};
carve_canyon_y(WY, MinY, WX, WZ, DXZ2, CY, IV, WF, LL, RT, #{min_y := WorldMinY} = Ctx, Reg0, Mask0) ->
    RelY = WY - WorldMinY + 1,
    Factor = if
        RelY >= 1, RelY =< tuple_size(WF) -> element(RelY, WF);
        true -> 1.0
    end,
    DY = float(WY) + 0.5 - CY,
    {Reg1, Mask1} = if
        (DXZ2 * Factor) + (DY * DY * IV) >= 1.0 ->
            {Reg0, Mask0};
        true ->
            try_carve_block(WX, WY, WZ, LL, RT, Ctx, Reg0, Mask0)
    end,
    carve_canyon_y(WY - 1, MinY, WX, WZ, DXZ2, CY, IV, WF, LL, RT, Ctx, Reg1, Mask1).

has_water_nearby(MinX, MaxX, MinY, MaxY, MinZ, MaxZ, Reg) ->
    CheckTopY = min(wg_region:max_y(Reg) - 1, MaxY + 1),
    check_water_xz(MinX, MaxX, MinZ, MaxZ, MinY, CheckTopY, Reg).

check_water_xz(WX, MaxX, _MinZ, _MaxZ, _MinY, _MaxY, _Reg) when WX > MaxX ->
    false;
check_water_xz(WX, MaxX, MinZ, MaxZ, MinY, MaxY, Reg) ->
    case check_water_z(MinZ, MaxZ, WX, MinY, MaxY, Reg) of
        true -> true;
        false -> check_water_xz(WX + 1, MaxX, MinZ, MaxZ, MinY, MaxY, Reg)
    end.

check_water_z(WZ, MaxZ, _WX, _MinY, _MaxY, _Reg) when WZ > MaxZ ->
    false;
check_water_z(WZ, MaxZ, WX, MinY, MaxY, Reg) ->
    %% Sample top and bottom boundaries of the bounding box for water
    BTop = wg_region:get_block(Reg, WX, MaxY, WZ),
    BMid = wg_region:get_block(Reg, WX, (MinY + MaxY) bsr 1, WZ),
    case wg_blocks:is_water(BTop) orelse wg_blocks:is_water(BMid) of
        true -> true;
        false -> check_water_z(WZ + 1, MaxZ, WX, MinY, MaxY, Reg)
    end.

try_carve_block(
    WX, WY, WZ, LavaLevel, RepTag,
    #{
        bedrock := Bedrock,
        lava := Lava,
        water := Water,
        cave_air := CaveAir,
        aquifer := AquiferState,
        default_block := DefaultBlock
    },
    Reg0,
    Mask0
) ->
    OldBlock = wg_region:get_block(Reg0, WX, WY, WZ),
    CanCarve =
        OldBlock =/= Bedrock andalso
        not wg_blocks:is_air(OldBlock) andalso
        not wg_blocks:is_fluid(OldBlock) andalso
        is_replaceable_for_carver(OldBlock, RepTag),
    case CanCarve of
        false ->
            {Reg0, Mask0};
        true ->
            NewBlock = if
                WY =< LavaLevel ->
                    Lava;
                AquiferState =/= undefined ->
                    Fluid = wg_aquifer:compute_fluid(AquiferState, WX band 15, WY, WZ band 15, -1.0, DefaultBlock),
                    case wg_blocks:is_water(Fluid) of
                        true -> Water;
                        false -> CaveAir
                    end;
                true ->
                    CaveAir
            end,
            Reg1 = wg_region:set_block(Reg0, WX, WY, WZ, NewBlock),
            Mask1 = Mask0#{{WX band 15, WY, WZ band 15} => true},
            {Reg1, Mask1}
    end.

is_replaceable_for_carver(BlockId, Tag) when is_binary(Tag) ->
    wg_blocks:is_in_tag(BlockId, Tag);
is_replaceable_for_carver(BlockId, Tags) when is_list(Tags) ->
    lists:any(fun(T) -> wg_blocks:is_in_tag(BlockId, T) end, Tags);
is_replaceable_for_carver(BlockId, _) ->
    wg_blocks:is_solid(BlockId).

%%====================================================================
%% Mask Packing
%%====================================================================

pack_carver_mask(MaskMap, _MinY, Height) when map_size(MaskMap) =:= 0 ->
    ByteLen = (Height * 256 + 7) div 8,
    <<0:(ByteLen * 8)>>;
pack_carver_mask(MaskMap, MinY, Height) ->
    ByteLen = (Height * 256 + 7) div 8,
    ByteMap = maps:fold(
        fun({LX, WY, LZ}, true, Acc) ->
            RelY = WY - MinY,
            if
                RelY >= 0, RelY < Height ->
                    BitIdx = (RelY bsl 8) bor (LZ bsl 4) bor LX,
                    ByteIdx = BitIdx bsr 3,
                    BitMask = 1 bsl (BitIdx band 7),
                    Old = maps:get(ByteIdx, Acc, 0),
                    Acc#{ByteIdx => Old bor BitMask};
                true ->
                    Acc
            end
        end,
        #{},
        MaskMap
    ),
    list_to_binary([maps:get(I, ByteMap, 0) || I <- lists:seq(0, ByteLen - 1)]).

count_bits_bin(<<>>, Acc) ->
    Acc;
count_bits_bin(<<B:8, Rest/binary>>, Acc) ->
    count_bits_bin(Rest, Acc + popcount8(B)).

popcount8(0) -> 0;
popcount8(B) -> (B band 1) + popcount8(B bsr 1).

%%====================================================================
%% RNG, Providers & JSON Loading
%%====================================================================

carver_salt(Name) ->
    <<S:64/signed-integer, _/binary>> = crypto:hash(md5, Name),
    S.

carver_rng(WorldSeed, OCX, OCZ, Salt, true) ->
    Rng0 = wg_random:legacy_from_seed(WorldSeed),
    {A0, Rng1} = wg_random:next_long(Rng0),
    {B0, _Rng2} = wg_random:next_long(Rng1),
    S = (OCX * A0) bxor (OCZ * B0) bxor WorldSeed bxor Salt,
    wg_random:legacy_from_seed(S);
carver_rng(WorldSeed, OCX, OCZ, Salt, false) ->
    Rng0 = wg_random:from_seed(WorldSeed bxor Salt),
    {A0, Rng1} = wg_random:next_long(Rng0),
    {B0, _Rng2} = wg_random:next_long(Rng1),
    S = (OCX * A0) bxor (OCZ * B0) bxor WorldSeed,
    wg_random:from_seed(S).

sample_float(F, Rng) when is_number(F) ->
    {float(F), Rng};
sample_float(#{<<"type">> := <<"minecraft:uniform">>, <<"min_inclusive">> := Min, <<"max_exclusive">> := Max}, Rng0) ->
    {F, Rng1} = wg_random:next_float(Rng0),
    {float(Min) + F * (float(Max) - float(Min)), Rng1};
sample_float(#{<<"type">> := <<"minecraft:trapezoid">>, <<"min">> := Min, <<"max">> := Max, <<"plateau">> := Plateau}, Rng0) ->
    Range = float(Max) - float(Min),
    Half = (Range - float(Plateau)) / 2.0,
    Step = Range - Half,
    {F1, Rng1} = wg_random:next_float(Rng0),
    {F2, Rng2} = wg_random:next_float(Rng1),
    {float(Min) + F1 * Step + F2 * Half, Rng2};
sample_float(#{<<"value">> := V}, Rng) ->
    sample_float(V, Rng);
sample_float(_, Rng) ->
    {1.0, Rng}.

sample_height(#{<<"type">> := <<"minecraft:uniform">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA}, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Span = max(1, MaxVal - MinVal + 1),
    {Offset, Rng1} = wg_random:next_int(Span, Rng0),
    {MinVal + Offset, Rng1};
sample_height(#{<<"type">> := <<"minecraft:biased_to_bottom">>, <<"min_inclusive">> := MinA, <<"max_inclusive">> := MaxA}, MinY, Height, Rng0) ->
    MinVal = resolve_anchor(MinA, MinY, Height),
    MaxVal = resolve_anchor(MaxA, MinY, Height),
    Span = max(1, MaxVal - MinVal + 1),
    {A, Rng1} = wg_random:next_int(Span, Rng0),
    {B, Rng2} = wg_random:next_int(max(1, A + 1), Rng1),
    {MinVal + B, Rng2};
sample_height(Anchor, MinY, Height, Rng) when is_map(Anchor) ->
    {resolve_anchor(Anchor, MinY, Height), Rng};
sample_height(Y, _MinY, _Height, Rng) when is_integer(Y) ->
    {Y, Rng}.

resolve_anchor(#{<<"absolute">> := Y}, _MinY, _Height) ->
    Y;
resolve_anchor(#{<<"above_bottom">> := Off}, MinY, _Height) ->
    MinY + Off;
resolve_anchor(#{<<"below_top">> := Off}, MinY, Height) ->
    MinY + Height - 1 - Off;
resolve_anchor(Y, _MinY, _Height) when is_integer(Y) ->
    Y;
resolve_anchor(_, MinY, _Height) ->
    MinY + 8.

load_carvers(Dir) ->
    case file:list_dir(Dir) of
        {ok, Files} ->
            JsonFiles = lists:sort([F || F <- Files, filename:extension(F) =:= ".json"]),
            lists:foldl(
                fun(File, Acc) ->
                    Path = filename:join(Dir, File),
                    Root = filename:rootname(File),
                    Name = binary:copy(unicode:characters_to_binary("minecraft:" ++ Root)),
                    Def = load_single_carver(Name, Path),
                    Acc#{Name => Def}
                end,
                #{},
                JsonFiles
            );
        {error, Reason} ->
            throw({invalid_carver_config, {read_carver_dir_failed, Dir, Reason}})
    end.

load_single_carver(Name, Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            try json:decode(Bin) of
                #{<<"type">> := TypeBin, <<"config">> := Cfg} when is_binary(TypeBin), is_map(Cfg) ->
                    Type = case TypeBin of
                        <<"minecraft:cave">> -> cave;
                        <<"minecraft:canyon">> -> canyon;
                        <<"minecraft:nether_cave">> -> nether_cave;
                        Other -> throw({invalid_carver_config, {unknown_carver_type, Path, Other}})
                    end,
                    #carver_def{
                        name = Name,
                        type = Type,
                        probability = float(maps:get(<<"probability">>, Cfg, 0.1)),
                        y_provider = maps:get(<<"y">>, Cfg, #{<<"absolute">> => 32}),
                        y_scale = maps:get(<<"yScale">>, Cfg, 0.5),
                        lava_level = maps:get(<<"lava_level">>, Cfg, #{<<"above_bottom">> => 8}),
                        replaceable = maps:get(<<"replaceable">>, Cfg, <<"#minecraft:overworld_carver_replaceables">>),
                        horiz_mult = maps:get(<<"horizontal_radius_multiplier">>, Cfg, 1.0),
                        vert_mult = maps:get(<<"vertical_radius_multiplier">>, Cfg, 1.0),
                        floor_level = maps:get(<<"floor_level">>, Cfg, -0.7),
                        vert_rot = maps:get(<<"vertical_rotation">>, Cfg, 0.0),
                        canyon_shape = parse_canyon_shape(maps:get(<<"shape">>, Cfg, #{}))
                    };
                Other ->
                    throw({invalid_carver_config, {invalid_carver_json, Path, Other}})
            catch
                throw:{invalid_carver_config, _} = Err -> throw(Err);
                Class:Reason -> throw({invalid_carver_config, {carver_json_decode_failed, Path, Class, Reason}})
            end;
        {error, Reason} ->
            throw({invalid_carver_config, {read_carver_file_failed, Path, Reason}})
    end.

parse_canyon_shape(Shape) when is_map(Shape) ->
    #{
        distance_factor => maps:get(<<"distance_factor">>, Shape, 1.0),
        horizontal_radius_factor => maps:get(<<"horizontal_radius_factor">>, Shape, 1.0),
        thickness => maps:get(<<"thickness">>, Shape, 3.0),
        width_smoothness => maps:get(<<"width_smoothness">>, Shape, 3)
    };
parse_canyon_shape(_) ->
    #{}.
