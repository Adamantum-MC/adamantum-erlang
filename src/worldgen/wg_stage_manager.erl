-module(wg_stage_manager).
-moduledoc """
Deadlock-free event-driven multi-stage worldgen dependency orchestrator.

Drives `#proto_chunk{}` instances through all 12 `wg_pipeline` stages via
`wg_scheduler`:
- Coalesces burst requests (e.g., 625-chunk login view) via `dispatch_tick`
  and windows concurrent `full` chunk pipelines (`max_active_reqs`) so spawn
  chunks finish in milliseconds without saturating the gen_server mailbox.
- Guarantees that before a chunk advances to `features` (`R = 1`) or `light`
  (`R = 1`), all 9 neighbors in `[-1..1]^2` have reached `carvers` /
  `initialize_light`, and submits `features` and `light` with `lease => region_3x3`.
- Resolves `structure_references` (`R = 8`) via `wg_structures:cached_structure_starts/3`
  without expanding `target_stages` by 289 entries per chunk.
""".
-behaviour(gen_server).

-export([
    start_link/0,
    start_link/1,
    stop/0,
    stop/1,
    generate_chunk/2,
    generate_chunk/3,
    request_chunk/2,
    request_chunk/3,
    ensure_stage/3,
    ensure_stage/4,
    get_proto_chunk/2,
    get_proto_chunk/3,
    stats/0,
    stats/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).
-define(DEFAULT_MAX_CACHE, 512).

-type coords() :: {integer(), integer()}.

-record #pending_req{
    ref :: reference(),
    coords :: coords(),
    kind :: full | stage,
    target_stage :: worldgen_records:wg_stage(),
    reply_to :: {call, gen_server:from()} | {async, pid()},
    mon = undefined :: undefined | reference()
}.

-record #active_job{
    ref :: reference(),
    coords :: coords(),
    stage :: worldgen_records:wg_stage(),
    lease :: single | region_3x3,
    locked_coords :: [coords()],
    scheduler_mon :: undefined | reference()
}.

-record #state{
    seed_config :: undefined | #worldgen_records:wg_seed_config{},
    max_cache :: pos_integer(),
    max_active_reqs :: pos_integer(),
    dispatch_scheduled = false :: boolean(),
    req_seq = 0 :: non_neg_integer(),
    chunks = #{} :: #{coords() => #worldgen_records:proto_chunk{}},
    finalized = #{} :: #{coords() => #chunk_records:chunk_column{}},
    target_stages = #{} :: #{coords() => worldgen_records:wg_stage()},
    coord_priority = #{} :: #{coords() => non_neg_integer()},
    in_flight = #{} :: #{coords() => reference()},
    active_jobs = #{} :: #{reference() => #active_job{}},
    requests = #{} :: #{reference() => #pending_req{}},
    pending_queue :: queue:queue(reference()),
    active_reqs = #{} :: #{reference() => true},
    stage_counts = #{} :: #{worldgen_records:wg_stage() => non_neg_integer()},
    lease_counts = #{} :: #{single | region_3x3 => non_neg_integer()}
}.

%%====================================================================
%% Public API
%%====================================================================

-doc "Start the default `wg_stage_manager` process.".
-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() ->
    start_link(#{}).

-doc "Start `wg_stage_manager` with optional `#{seed_config, max_cache, max_active_reqs}`.".
-spec start_link(map()) -> {ok, pid()} | ignore | {error, term()}.
start_link(Opts) when is_map(Opts) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [Opts], []).

-doc "Stop the default `wg_stage_manager`.".
-spec stop() -> ok.
stop() ->
    stop(?SERVER).

-doc "Stop a `wg_stage_manager` server.".
-spec stop(gen_server:server_ref()) -> ok.
stop(ServerRef) ->
    gen_server:stop(ServerRef).

-doc "Synchronously drive `{ChunkX, ChunkZ}` to `full` and return `{ok, #chunk_column{}}`.".
-spec generate_chunk(integer(), integer()) -> {ok, #chunk_records:chunk_column{}} | {error, term()}.
generate_chunk(ChunkX, ChunkZ) ->
    generate_chunk(?SERVER, ChunkX, ChunkZ).

-doc "Synchronously drive `{ChunkX, ChunkZ}` to `full` on `ServerRef`.".
-spec generate_chunk(gen_server:server_ref(), integer(), integer()) ->
    {ok, #chunk_records:chunk_column{}} | {error, term()}.
generate_chunk(ServerRef, ChunkX, ChunkZ) when is_integer(ChunkX), is_integer(ChunkZ) ->
    gen_server:call(ServerRef, {generate_chunk, {ChunkX, ChunkZ}}, 120000).

-doc "Asynchronously request `{ChunkX, ChunkZ}` at `full`, sending `{wg_stage_done, ReqRef, #chunk_column{}}` to `ReplyTo`.".
-spec request_chunk(coords(), pid()) -> {ok, reference()}.
request_chunk(Coords, ReplyTo) ->
    request_chunk(?SERVER, Coords, ReplyTo).

-doc "Asynchronously request `Coords` at `full` on `ServerRef`.".
-spec request_chunk(gen_server:server_ref(), coords(), pid()) -> {ok, reference()}.
request_chunk(ServerRef, {CX, CZ} = Coords, ReplyTo)
  when is_integer(CX), is_integer(CZ), is_pid(ReplyTo) ->
    ReqRef = make_ref(),
    gen_server:cast(ServerRef, {request_chunk, ReqRef, Coords, ReplyTo}),
    {ok, ReqRef}.

-doc "Synchronously drive `Coords` to `TargetStage` and return `{ok, #proto_chunk{}}`.".
-spec ensure_stage(coords(), worldgen_records:wg_stage(), timeout()) ->
    {ok, #worldgen_records:proto_chunk{}} | {error, term()}.
ensure_stage(Coords, TargetStage, Timeout) ->
    ensure_stage(?SERVER, Coords, TargetStage, Timeout).

-doc "Synchronously drive `Coords` to `TargetStage` on `ServerRef`.".
-spec ensure_stage(gen_server:server_ref(), coords(), worldgen_records:wg_stage(), timeout()) ->
    {ok, #worldgen_records:proto_chunk{}} | {error, term()}.
ensure_stage(ServerRef, {CX, CZ} = Coords, TargetStage, Timeout)
  when is_integer(CX), is_integer(CZ), is_atom(TargetStage) ->
    _ = wg_pipeline:stage_index(TargetStage),
    gen_server:call(ServerRef, {ensure_stage, Coords, TargetStage}, Timeout).

-doc "Return cached `#proto_chunk{}` for `Coords` if present.".
-spec get_proto_chunk(integer(), integer()) -> {ok, #worldgen_records:proto_chunk{}} | {error, not_found}.
get_proto_chunk(ChunkX, ChunkZ) ->
    get_proto_chunk(?SERVER, ChunkX, ChunkZ).

-doc "Return cached `#proto_chunk{}` for `{ChunkX, ChunkZ}` on `ServerRef`.".
-spec get_proto_chunk(gen_server:server_ref(), integer(), integer()) ->
    {ok, #worldgen_records:proto_chunk{}} | {error, not_found}.
get_proto_chunk(ServerRef, ChunkX, ChunkZ) when is_integer(ChunkX), is_integer(ChunkZ) ->
    gen_server:call(ServerRef, {get_proto_chunk, {ChunkX, ChunkZ}}, 30000).

-doc "Return orchestration stats from `wg_stage_manager`.".
-spec stats() -> map().
stats() ->
    stats(?SERVER).

-doc "Return orchestration stats from `ServerRef`.".
-spec stats(gen_server:server_ref()) -> map().
stats(ServerRef) ->
    gen_server:call(ServerRef, stats, 30000).

%%====================================================================
%% gen_server Callbacks
%%====================================================================

init([Opts]) ->
    SeedConfig = maps:get(seed_config, Opts, undefined),
    MaxCache = maps:get(max_cache, Opts, ?DEFAULT_MAX_CACHE),
    DefaultActive = min(4, max(2, wg_scheduler:default_max_workers())),
    MaxActive = maps:get(max_active_reqs, Opts, DefaultActive),
    {ok, #state{
        seed_config = SeedConfig,
        max_cache = MaxCache,
        max_active_reqs = MaxActive,
        pending_queue = queue:new()
    }}.

handle_call({generate_chunk, Coords}, From, State0) ->
    State1 = ensure_seed_config(State0),
    case maps:find(Coords, State1#state.finalized) of
        {ok, ChunkCol} ->
            {reply, {ok, ChunkCol}, State1};
        error ->
            ReqRef = make_ref(),
            Req = #pending_req{
                ref = ReqRef,
                coords = Coords,
                kind = full,
                target_stage = full,
                reply_to = {call, From}
            },
            State2 = enqueue_full_request(Req, State1),
            {noreply, schedule_dispatch(State2)}
    end;

handle_call({ensure_stage, Coords, TargetStage}, From, State0) ->
    State1 = ensure_seed_config(State0),
    case maps:find(Coords, State1#state.chunks) of
        {ok, #worldgen_records:proto_chunk{status = Cur} = Proto} ->
            case wg_pipeline:stage_index(Cur) >= wg_pipeline:stage_index(TargetStage) of
                true ->
                    {reply, {ok, Proto}, State1};
                false ->
                    ReqRef = make_ref(),
                    Req = #pending_req{
                        ref = ReqRef,
                        coords = Coords,
                        kind = stage,
                        target_stage = TargetStage,
                        reply_to = {call, From}
                    },
                    State2 = activate_stage_request(Req, State1),
                    {noreply, schedule_dispatch(State2)}
            end;
        error ->
            ReqRef = make_ref(),
            Req = #pending_req{
                ref = ReqRef,
                coords = Coords,
                kind = stage,
                target_stage = TargetStage,
                reply_to = {call, From}
            },
            State2 = activate_stage_request(Req, State1),
            {noreply, schedule_dispatch(State2)}
    end;

handle_call({get_proto_chunk, Coords}, _From, State) ->
    case maps:find(Coords, State#state.chunks) of
        {ok, Proto} -> {reply, {ok, Proto}, State};
        error -> {reply, {error, not_found}, State}
    end;

handle_call(stats, _From, State) ->
    Reply = #{
        cached_chunks => map_size(State#state.chunks),
        finalized_chunks => map_size(State#state.finalized),
        active_jobs => map_size(State#state.active_jobs),
        active_requests => map_size(State#state.active_reqs),
        pending_requests => map_size(State#state.requests),
        stage_counts => State#state.stage_counts,
        lease_counts => State#state.lease_counts
    },
    {reply, Reply, State};

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast({request_chunk, ReqRef, Coords, ReplyTo}, State0) ->
    State1 = ensure_seed_config(State0),
    case maps:find(Coords, State1#state.finalized) of
        {ok, ChunkCol} ->
            ReplyTo ! {wg_stage_done, ReqRef, ChunkCol},
            {noreply, State1};
        error ->
            Mon = erlang:monitor(process, ReplyTo),
            Req = #pending_req{
                ref = ReqRef,
                coords = Coords,
                kind = full,
                target_stage = full,
                reply_to = {async, ReplyTo},
                mon = Mon
            },
            State2 = enqueue_full_request(Req, State1),
            {noreply, schedule_dispatch(State2)}
    end;

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(dispatch_tick, State0) ->
    State1 = State0#state{dispatch_scheduled = false},
    {noreply, process_pipeline(State1)};

handle_info({wg_job_done, JobRef, Result}, State0) ->
    case maps:find(JobRef, State0#state.active_jobs) of
        error ->
            {noreply, State0};
        {ok, Job} ->
            State1 = handle_job_result(Job, Result, State0),
            {noreply, schedule_dispatch(State1)}
    end;

handle_info({wg_job_error, JobRef, Reason}, State0) ->
    case maps:find(JobRef, State0#state.active_jobs) of
        error ->
            {noreply, State0};
        {ok, Job} ->
            State1 = fail_job(Job, Reason, State0),
            {noreply, schedule_dispatch(State1)}
    end;

handle_info({'DOWN', MonRef, process, _Pid, Reason}, State0) ->
    State1 = cleanup_down_monitor(MonRef, Reason, State0),
    {noreply, schedule_dispatch(State1)};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    maps:foreach(
        fun(_Ref, #pending_req{reply_to = ReplyTo, mon = Mon, ref = ReqRef}) ->
            case Mon of
                undefined -> ok;
                R -> erlang:demonitor(R, [flush])
            end,
            case ReplyTo of
                {call, From} -> gen_server:reply(From, {error, stopping});
                {async, Pid} -> Pid ! {wg_stage_error, ReqRef, stopping}
            end
        end,
        State#state.requests
    ),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Orchestration Engine
%%====================================================================

ensure_seed_config(#state{seed_config = undefined} = State) ->
    wg_config:ensure_initialized(),
    State#state{seed_config = wg_config:seed_config()};
ensure_seed_config(State) ->
    State.

schedule_dispatch(#state{dispatch_scheduled = true} = State) ->
    State;
schedule_dispatch(#state{dispatch_scheduled = false} = State) ->
    self() ! dispatch_tick,
    State#state{dispatch_scheduled = true}.

enqueue_full_request(#pending_req{ref = Ref} = Req, State) ->
    State#state{
        requests = maps:put(Ref, Req, State#state.requests),
        pending_queue = queue:in(Ref, State#state.pending_queue)
    }.

activate_stage_request(#pending_req{ref = Ref, coords = Coords, target_stage = TargetStage} = Req, State) ->
    Seq = State#state.req_seq + 1,
    TargetStages1 = raise_target(Coords, TargetStage, State#state.target_stages),
    Prio1 = set_min_prio(Coords, Seq, State#state.coord_priority),
    State#state{
        req_seq = Seq,
        requests = maps:put(Ref, Req, State#state.requests),
        active_reqs = maps:put(Ref, true, State#state.active_reqs),
        target_stages = TargetStages1,
        coord_priority = Prio1
    }.

process_pipeline(State0) ->
    State1 = resolve_satisfied_requests(State0),
    State2 = promote_pending_requests(State1),
    State3 = resolve_satisfied_requests(State2),
    case map_size(State3#state.active_reqs) of
        0 ->
            maybe_evict_cache(State3);
        _ ->
            State4 = propagate_dependencies(State3),
            State5 = dispatch_ready_stages(State4),
            maybe_evict_cache(State5)
    end.

promote_pending_requests(#state{
    active_reqs = Active,
    max_active_reqs = MaxActive,
    pending_queue = Q0,
    requests = Reqs,
    target_stages = Targets0,
    coord_priority = Prio0,
    req_seq = Seq0
} = State) ->
    promote_loop(Active, MaxActive, Q0, Reqs, Targets0, Prio0, Seq0, State).

promote_loop(Active, MaxActive, Q, _Reqs, Targets, Prio, Seq, State)
  when map_size(Active) >= MaxActive ->
    State#state{active_reqs = Active, pending_queue = Q, target_stages = Targets, coord_priority = Prio, req_seq = Seq};
promote_loop(Active, MaxActive, Q0, Reqs, Targets0, Prio0, Seq0, State) ->
    case queue:out(Q0) of
        {empty, Q1} ->
            State#state{active_reqs = Active, pending_queue = Q1, target_stages = Targets0, coord_priority = Prio0, req_seq = Seq0};
        {{value, ReqRef}, Q1} ->
            case maps:find(ReqRef, Reqs) of
                error ->
                    promote_loop(Active, MaxActive, Q1, Reqs, Targets0, Prio0, Seq0, State);
                {ok, #pending_req{coords = Coords, target_stage = TargetStage}} ->
                    Seq1 = Seq0 + 1,
                    Targets1 = raise_target(Coords, TargetStage, Targets0),
                    Prio1 = set_min_prio(Coords, Seq1, Prio0),
                    Active1 = Active#{ReqRef => true},
                    promote_loop(Active1, MaxActive, Q1, Reqs, Targets1, Prio1, Seq1, State)
            end
    end.

propagate_dependencies(#state{target_stages = Targets0, chunks = Chunks0, seed_config = SeedCfg} = State) ->
    {Targets1, Chunks1} = propagate_loop(Targets0, Chunks0, SeedCfg),
    State#state{target_stages = Targets1, chunks = Chunks1}.

propagate_loop(Targets0, Chunks0, SeedCfg) ->
    {Targets1, Chunks1, Changed} = maps:fold(
        fun(Coords, GoalStage, {TAcc, CAcc, Chg}) ->
            {Proto, CAcc1} = ensure_proto(Coords, CAcc, SeedCfg),
            CurStage = Proto#worldgen_records:proto_chunk.status,
            case wg_pipeline:stage_index(CurStage) < wg_pipeline:stage_index(GoalStage) of
                false ->
                    {maps:remove(Coords, TAcc), CAcc1, Chg};
                true ->
                    NextStage = wg_pipeline:next_stage(CurStage),
                    R = effective_neighbor_radius(NextStage),
                    if
                        R =:= 0 ->
                            {TAcc, CAcc1, Chg};
                        true ->
                            PrevStage = wg_pipeline:prev_stage(NextStage),
                            {CX, CZ} = Coords,
                            lists:foldl(
                                fun({NX, NZ}, {TA, CA, CFlag}) ->
                                    {NProto, CA2} = ensure_proto({NX, NZ}, CA, SeedCfg),
                                    NCur = NProto#worldgen_records:proto_chunk.status,
                                    case wg_pipeline:stage_index(NCur) < wg_pipeline:stage_index(PrevStage) of
                                        false ->
                                            {TA, CA2, CFlag};
                                        true ->
                                            OldT = maps:get({NX, NZ}, TA, empty),
                                            case wg_pipeline:stage_index(OldT) < wg_pipeline:stage_index(PrevStage) of
                                                true ->
                                                    {TA#{{NX, NZ} => PrevStage}, CA2, true};
                                                false ->
                                                    {TA, CA2, CFlag}
                                            end
                                    end
                                end,
                                {TAcc, CAcc1, Chg},
                                neighbor_coords(CX, CZ, R)
                            )
                    end
            end
        end,
        {Targets0, Chunks0, false},
        Targets0
    ),
    case Changed of
        true -> propagate_loop(Targets1, Chunks1, SeedCfg);
        false -> {Targets1, Chunks1}
    end.

%% Radius 1 stages (`features` and `light`) require neighbor proto-chunks to reach `PrevStage`.
%% `structure_references` (`R = 8`) resolves neighbor starts via ETS-backed `wg_structures:cached_structure_starts/3`.
effective_neighbor_radius(features) -> 1;
effective_neighbor_radius(light) -> 1;
effective_neighbor_radius(_) -> 0.

dispatch_ready_stages(#state{target_stages = Targets, coord_priority = PrioMap} = State0) ->
    %% Advance chunks in descending stage-progress order, breaking ties by earliest request sequence
    Ordered = lists:sort(
        fun({C1, _}, {C2, _}) ->
            P1 = maps:get(C1, State0#state.chunks),
            P2 = maps:get(C2, State0#state.chunks),
            Idx1 = wg_pipeline:stage_index(P1#worldgen_records:proto_chunk.status),
            Idx2 = wg_pipeline:stage_index(P2#worldgen_records:proto_chunk.status),
            if
                Idx1 =/= Idx2 -> Idx1 > Idx2;
                true -> maps:get(C1, PrioMap, 1 bsl 60) =< maps:get(C2, PrioMap, 1 bsl 60)
            end
        end,
        maps:to_list(Targets)
    ),
    lists:foldl(
        fun({Coords, GoalStage}, StAcc) ->
            maybe_dispatch_chunk(Coords, GoalStage, StAcc)
        end,
        State0,
        Ordered
    ).

maybe_dispatch_chunk(Coords, GoalStage, #state{
    chunks = Chunks,
    in_flight = InFlight,
    seed_config = SeedCfg
} = State) ->
    case maps:is_key(Coords, InFlight) of
        true ->
            State;
        false ->
            Proto = maps:get(Coords, Chunks),
            CurStage = Proto#worldgen_records:proto_chunk.status,
            case wg_pipeline:stage_index(CurStage) >= wg_pipeline:stage_index(GoalStage) of
                true ->
                    State;
                false ->
                    NextStage = wg_pipeline:next_stage(CurStage),
                    R = effective_neighbor_radius(NextStage),
                    PrevStage = wg_pipeline:prev_stage(NextStage),
                    {CX, CZ} = Coords,
                    Neighbors = case R of
                        0 -> [];
                        _ -> neighbor_coords(CX, CZ, R)
                    end,
                    Ready = lists:all(
                        fun(NCoords) ->
                            case maps:find(NCoords, Chunks) of
                                error -> false;
                                {ok, #worldgen_records:proto_chunk{status = NSt}} ->
                                    StageOk = wg_pipeline:stage_index(NSt) >= wg_pipeline:stage_index(PrevStage),
                                    LockOk = (R =/= 1) orelse (not maps:is_key(NCoords, InFlight)),
                                    StageOk andalso LockOk
                            end
                        end,
                        Neighbors
                    ),
                    case Ready of
                        false ->
                            State;
                        true ->
                            submit_stage_job(Coords, NextStage, R, Proto, SeedCfg, State)
                    end
            end
    end.

submit_stage_job({CX, CZ} = Coords, NextStage, R, Proto, SeedCfg, #state{
    chunks = Chunks,
    in_flight = InFlight,
    active_jobs = ActiveJobs
} = State) ->
    Lease = wg_pipeline:stage_lease(NextStage),
    LockedCoords = case Lease of
        region_3x3 -> neighbor_coords(CX, CZ, 1);
        single -> [Coords]
    end,
    WorkFun = build_work_fun(NextStage, Coords, R, Proto, Chunks, SeedCfg),
    {JobRef, MonRef} = dispatch_to_scheduler(Coords, NextStage, Lease, WorkFun),
    Job = #active_job{
        ref = JobRef,
        coords = Coords,
        stage = NextStage,
        lease = Lease,
        locked_coords = LockedCoords,
        scheduler_mon = MonRef
    },
    InFlight1 = lists:foldl(
        fun(LC, Acc) -> Acc#{LC => JobRef} end,
        InFlight,
        LockedCoords
    ),
    State#state{
        in_flight = InFlight1,
        active_jobs = ActiveJobs#{JobRef => Job}
    }.

build_work_fun(structure_starts, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_structure_starts_stage(Proto, SeedCfg) end;
build_work_fun(structure_references, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_structure_references_stage(Proto, SeedCfg, #{}) end;
build_work_fun(biomes, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_biomes_stage(Proto, SeedCfg) end;
build_work_fun(noise, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_noise_stage(Proto, SeedCfg) end;
build_work_fun(surface, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_surface_stage(Proto, SeedCfg) end;
build_work_fun(carvers, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_carvers_stage(Proto, SeedCfg) end;
build_work_fun(features, {CX, CZ} = Center, R, _Proto, Chunks, SeedCfg) ->
    NeighborMap = collect_neighbor_map(CX, CZ, R, Chunks),
    fun() -> wg_pipeline:run_features_stage(Center, NeighborMap, SeedCfg) end;
build_work_fun(initialize_light, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_initialize_light_stage(Proto, SeedCfg) end;
build_work_fun(light, {CX, CZ} = Center, R, _Proto, Chunks, SeedCfg) ->
    NeighborMap = collect_neighbor_map(CX, CZ, R, Chunks),
    fun() -> wg_pipeline:run_light_stage(Center, NeighborMap, SeedCfg) end;
build_work_fun(spawn, _Coords, _R, Proto, _Chunks, SeedCfg) ->
    fun() -> wg_pipeline:run_spawn_stage(Proto, SeedCfg) end;
build_work_fun(full, _Coords, _R, Proto, _Chunks, _SeedCfg) ->
    fun() ->
        ChunkCol = wg_pipeline:finalize_chunk(Proto),
        {Proto#worldgen_records:proto_chunk{status = full}, ChunkCol}
    end.

collect_neighbor_map(CX, CZ, R, Chunks) ->
    lists:foldl(
        fun(NC, Acc) ->
            case maps:find(NC, Chunks) of
                {ok, P} -> Acc#{NC => P};
                error -> Acc
            end
        end,
        #{},
        neighbor_coords(CX, CZ, R)
    ).

dispatch_to_scheduler(Coords, Stage, Lease, WorkFun) ->
    case whereis(wg_scheduler) of
        SchedPid when is_pid(SchedPid) ->
            Mon = erlang:monitor(process, SchedPid),
            {ok, JobRef} = wg_scheduler:submit(
                SchedPid,
                Coords,
                WorkFun,
                #{owner => self(), lease => Lease, stage => Stage}
            ),
            {JobRef, Mon};
        _ ->
            JobRef = make_ref(),
            Self = self(),
            {_WPid, Mon} = spawn_monitor(fun() ->
                Result = WorkFun(),
                Self ! {wg_job_done, JobRef, Result}
            end),
            {JobRef, Mon}
    end.

handle_job_result(#active_job{
    ref = JobRef,
    coords = Coords,
    stage = Stage,
    lease = Lease,
    locked_coords = Locked,
    scheduler_mon = Mon
}, Result, State0) ->
    case Mon of
        undefined -> ok;
        R -> erlang:demonitor(R, [flush])
    end,
    InFlight1 = lists:foldl(fun(LC, Acc) -> maps:remove(LC, Acc) end, State0#state.in_flight, Locked),
    ActiveJobs1 = maps:remove(JobRef, State0#state.active_jobs),
    StageCounts1 = maps:update_with(Stage, fun(C) -> C + 1 end, 1, State0#state.stage_counts),
    LeaseCounts1 = maps:update_with(Lease, fun(C) -> C + 1 end, 1, State0#state.lease_counts),
    {Chunks1, Finalized1} = apply_job_output(Stage, Coords, Result, State0#state.chunks, State0#state.finalized),
    State0#state{
        chunks = Chunks1,
        finalized = Finalized1,
        in_flight = InFlight1,
        active_jobs = ActiveJobs1,
        stage_counts = StageCounts1,
        lease_counts = LeaseCounts1
    }.

apply_job_output(full, Coords, {UpdatedProto, ChunkCol}, Chunks, Finalized) ->
    {Chunks#{Coords => UpdatedProto}, Finalized#{Coords => ChunkCol}};
apply_job_output(Stage, Center, OutMap, Chunks, Finalized)
  when (Stage =:= features orelse Stage =:= light), is_map(OutMap) ->
    Chunks1 = maps:fold(
        fun(NC, UpdatedN, Acc) when NC =:= Center ->
                Acc#{NC => UpdatedN};
           (NC, UpdatedN, Acc) ->
                case maps:find(NC, Acc) of
                    {ok, #worldgen_records:proto_chunk{status = OldSt}} ->
                        Merged = UpdatedN#worldgen_records:proto_chunk{status = OldSt},
                        Acc#{NC => Merged};
                    error ->
                        Acc#{NC => UpdatedN}
                end
        end,
        Chunks,
        OutMap
    ),
    {Chunks1, Finalized};
apply_job_output(_Stage, Coords, #worldgen_records:proto_chunk{} = UpdatedProto, Chunks, Finalized) ->
    {Chunks#{Coords => UpdatedProto}, Finalized}.

fail_job(#active_job{
    ref = JobRef,
    coords = Coords,
    locked_coords = Locked,
    scheduler_mon = Mon
}, Reason, State0) ->
    case Mon of
        undefined -> ok;
        R -> erlang:demonitor(R, [flush])
    end,
    InFlight1 = lists:foldl(fun(LC, Acc) -> maps:remove(LC, Acc) end, State0#state.in_flight, Locked),
    ActiveJobs1 = maps:remove(JobRef, State0#state.active_jobs),
    {Requests1, ActiveReqs1} = maps:fold(
        fun(ReqRef, #pending_req{coords = RC, reply_to = ReplyTo, mon = RMon}, {RAcc, AAcc})
          when RC =:= Coords ->
                case RMon of undefined -> ok; RM -> erlang:demonitor(RM, [flush]) end,
                case ReplyTo of
                    {call, From} -> gen_server:reply(From, {error, {stage_failed, Reason}});
                    {async, Pid} -> Pid ! {wg_stage_error, ReqRef, Reason}
                end,
                {RAcc, maps:remove(ReqRef, AAcc)};
           (ReqRef, Req, {RAcc, AAcc}) ->
                {RAcc#{ReqRef => Req}, AAcc}
        end,
        {#{}, State0#state.active_reqs},
        State0#state.requests
    ),
    State0#state{
        in_flight = InFlight1,
        active_jobs = ActiveJobs1,
        requests = Requests1,
        active_reqs = ActiveReqs1
    }.

resolve_satisfied_requests(#state{
    requests = Reqs,
    active_reqs = ActiveReqs,
    chunks = Chunks,
    finalized = Finalized,
    target_stages = Targets0
} = State) ->
    {Reqs1, ActiveReqs1, Targets1} = maps:fold(
        fun(ReqRef, #pending_req{
                coords = Coords,
                kind = Kind,
                target_stage = TargetStage,
                reply_to = ReplyTo,
                mon = Mon
            } = Req, {RAcc, AAcc, TAcc}) ->
            case Kind of
                full ->
                    case maps:find(Coords, Finalized) of
                        {ok, ChunkCol} ->
                            send_req_reply(ReplyTo, ReqRef, Mon, {ok, ChunkCol}, ChunkCol),
                            {RAcc, maps:remove(ReqRef, AAcc), maps:remove(Coords, TAcc)};
                        error ->
                            {RAcc#{ReqRef => Req}, AAcc, TAcc}
                    end;
                stage ->
                    case maps:find(Coords, Chunks) of
                        {ok, #worldgen_records:proto_chunk{status = Cur} = Proto} ->
                            case wg_pipeline:stage_index(Cur) >= wg_pipeline:stage_index(TargetStage) of
                                true ->
                                    send_req_reply(ReplyTo, ReqRef, Mon, {ok, Proto}, Proto),
                                    {RAcc, maps:remove(ReqRef, AAcc), maps:remove(Coords, TAcc)};
                                false ->
                                    {RAcc#{ReqRef => Req}, AAcc, TAcc}
                            end;
                        error ->
                            {RAcc#{ReqRef => Req}, AAcc, TAcc}
                    end
            end
        end,
        {#{}, ActiveReqs, Targets0},
        Reqs
    ),
    State#state{
        requests = Reqs1,
        active_reqs = ActiveReqs1,
        target_stages = Targets1
    }.

send_req_reply({call, From}, _ReqRef, Mon, SyncReply, _AsyncVal) ->
    case Mon of undefined -> ok; R -> erlang:demonitor(R, [flush]) end,
    gen_server:reply(From, SyncReply);
send_req_reply({async, Pid}, ReqRef, Mon, _SyncReply, AsyncVal) ->
    case Mon of undefined -> ok; R -> erlang:demonitor(R, [flush]) end,
    Pid ! {wg_stage_done, ReqRef, AsyncVal}.

cleanup_down_monitor(MonRef, Reason, State0) ->
    {Reqs1, ActiveReqs1} = maps:fold(
        fun(ReqRef, #pending_req{mon = RMon}, {RAcc, AAcc}) when RMon =:= MonRef ->
                {RAcc, maps:remove(ReqRef, AAcc)};
           (ReqRef, Req, {RAcc, AAcc}) ->
                {RAcc#{ReqRef => Req}, AAcc}
        end,
        {#{}, State0#state.active_reqs},
        State0#state.requests
    ),
    DownJobs = [Job || {_JRef, #active_job{scheduler_mon = SMon} = Job} <- maps:to_list(State0#state.active_jobs),
                       SMon =:= MonRef],
    State1 = State0#state{requests = Reqs1, active_reqs = ActiveReqs1},
    lists:foldl(fun(Job, St) -> fail_job(Job, Reason, St) end, State1, DownJobs).

ensure_proto(Coords, Chunks, SeedCfg) ->
    case maps:find(Coords, Chunks) of
        {ok, P} -> {P, Chunks};
        error ->
            {CX, CZ} = Coords,
            P = wg_pipeline:new_proto_chunk(SeedCfg, CX, CZ),
            {P, Chunks#{Coords => P}}
    end.

raise_target(Coords, Stage, Targets) ->
    Old = maps:get(Coords, Targets, empty),
    case wg_pipeline:stage_index(Stage) > wg_pipeline:stage_index(Old) of
        true -> Targets#{Coords => Stage};
        false -> Targets
    end.

set_min_prio(Coords, Seq, PrioMap) ->
    case maps:find(Coords, PrioMap) of
        {ok, Old} when Old =< Seq -> PrioMap;
        _ -> PrioMap#{Coords => Seq}
    end.

neighbor_coords(CX, CZ, R) ->
    [{CX + DX, CZ + DZ} || DX <- lists:seq(-R, R), DZ <- lists:seq(-R, R)].

maybe_evict_cache(#state{chunks = Chunks, finalized = Finalized, max_cache = MaxCache} = State)
  when map_size(Chunks) =< MaxCache, map_size(Finalized) =< MaxCache ->
    State;
maybe_evict_cache(#state{chunks = Chunks, finalized = Finalized, target_stages = Targets, in_flight = InFlight, requests = Reqs} = State) ->
    PendingCoords = maps:fold(
        fun(_Ref, #pending_req{coords = C}, Acc) -> Acc#{C => true} end,
        #{},
        Reqs
    ),
    Finalized1 = case map_size(Finalized) > State#state.max_cache of
        true ->
            maps:filter(fun(C, _Col) -> maps:is_key(C, PendingCoords) end, Finalized);
        false ->
            Finalized
    end,
    Chunks1 = case map_size(Chunks) > State#state.max_cache of
        true ->
            maps:filter(
                fun(C, #worldgen_records:proto_chunk{status = St}) ->
                    St =/= full orelse maps:is_key(C, InFlight) orelse maps:is_key(C, Targets) orelse maps:is_key(C, PendingCoords)
                end,
                Chunks
            );
        false ->
            Chunks
    end,
    State#state{chunks = Chunks1, finalized = Finalized1}.
