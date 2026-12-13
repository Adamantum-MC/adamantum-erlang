-module(wg_scheduler).
-moduledoc """
Bounded-concurrency chunk worldgen scheduler.

Provides:
- Worker pool cap (default `max(1, schedulers_online - 1)`) so
  player 20 TPS ticks and packet I/O remain responsive.
- Priority queue ranked by squared Euclidean distance to the
  nearest tracked player chunk (or explicit numeric priority).
- Exclusive coordinate leases (single or 3x3 region) without
  head-of-line blocking for non-overlapping jobs.
""".
-behaviour(gen_server).

%% Lifecycle & config
-export([
    start_link/0,
    start_link/1,
    stop/0,
    stop/1,
    default_max_workers/0
]).

%% Job API
-export([
    submit/2,
    submit/3,
    submit/4,
    cancel/1,
    cancel/2
]).

%% Player tracking API
-export([
    update_player_chunk/2,
    update_player_chunk/3,
    remove_player/1,
    remove_player/2
]).

%% Introspection
-export([
    stats/0,
    stats/1
]).

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).

-type coords() :: {integer(), integer()}.
-type lease_mode() :: none | single | region_3x3.
-type priority_spec() :: auto | number().

-record #job{
    ref :: reference(),
    coords :: coords(),
    work_fun :: fun(() -> term()),
    owner :: pid(),
    owner_mon :: reference(),
    lease :: lease_mode(),
    lease_coords :: [coords()],
    priority_spec :: priority_spec(),
    stage :: atom(),
    seq :: non_neg_integer(),
    tree_key :: {number(), non_neg_integer()}
}.

-record #active_worker{
    ref :: reference(),
    worker_pid :: pid(),
    worker_mon :: reference(),
    owner :: pid(),
    owner_mon :: reference(),
    lease_coords :: [coords()]
}.

-record #state{
    max_workers :: pos_integer(),
    seq = 0 :: non_neg_integer(),
    queued_jobs = #{} :: #{reference() => #job{}},
    priority_tree :: gb_trees:tree({number(), non_neg_integer()}, reference()),
    queue_dirty = false :: boolean(),
    active_workers = #{} :: #{reference() => #active_worker{}},
    worker_mon_to_job = #{} :: #{reference() => reference()},
    owner_mon_to_job = #{} :: #{reference() => reference()},
    leased_chunks = #{} :: #{coords() => reference()},
    player_chunks = #{} :: #{pid() => coords()},
    player_mons = #{} :: #{pid() => reference()},
    player_mon_to_pid = #{} :: #{reference() => pid()}
}.

%%====================================================================
%% Lifecycle & Config API
%%====================================================================

-spec default_max_workers() -> pos_integer().
default_max_workers() ->
    wg_config:default_max_workers().

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() ->
    start_link(#{}).

-spec start_link(map()) -> {ok, pid()} | ignore | {error, term()}.
start_link(Opts) when is_map(Opts) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [Opts], []).

-spec stop() -> ok.
stop() ->
    stop(?SERVER).

-spec stop(gen_server:server_ref()) -> ok.
stop(ServerRef) ->
    gen_server:stop(ServerRef).

%%====================================================================
%% Job API
%%====================================================================

-spec submit(coords(), fun(() -> term())) -> {ok, reference()}.
submit(Coords, WorkFun) ->
    submit(?SERVER, Coords, WorkFun, #{}).

-spec submit
    (coords(), fun(() -> term()), map()) -> {ok, reference()};
    (gen_server:server_ref(), coords(), fun(() -> term())) -> {ok, reference()}.
submit({CX, CZ} = Coords, WorkFun, Opts)
  when is_integer(CX), is_integer(CZ), is_function(WorkFun, 0), is_map(Opts) ->
    submit(?SERVER, Coords, WorkFun, Opts);
submit(ServerRef, {CX, CZ} = Coords, WorkFun)
  when is_integer(CX), is_integer(CZ), is_function(WorkFun, 0) ->
    submit(ServerRef, Coords, WorkFun, #{}).

-spec submit(gen_server:server_ref(), coords(), fun(() -> term()), map()) -> {ok, reference()}.
submit(ServerRef, {CX, CZ} = Coords, WorkFun, Opts)
  when is_integer(CX), is_integer(CZ), is_function(WorkFun, 0), is_map(Opts) ->
    Owner = maps:get(owner, Opts, self()),
    Lease = maps:get(lease, Opts, none),
    Priority = maps:get(priority, Opts, auto),
    Stage = maps:get(stage, Opts, generate),
    validate_lease(Lease),
    validate_priority(Priority),
    true = is_pid(Owner),
    true = is_atom(Stage),
    JobRef = make_ref(),
    gen_server:cast(ServerRef, {submit, JobRef, Coords, WorkFun, Owner, Lease, Priority, Stage}),
    {ok, JobRef}.

-spec cancel(reference()) -> ok.
cancel(JobRef) ->
    cancel(?SERVER, JobRef).

-spec cancel(gen_server:server_ref(), reference()) -> ok.
cancel(ServerRef, JobRef) when is_reference(JobRef) ->
    gen_server:cast(ServerRef, {cancel, JobRef}).

%%====================================================================
%% Player Tracking API
%%====================================================================

-spec update_player_chunk(pid(), coords()) -> ok.
update_player_chunk(PlayerPid, Coords) ->
    update_player_chunk(?SERVER, PlayerPid, Coords).

-spec update_player_chunk(gen_server:server_ref(), pid(), coords()) -> ok.
update_player_chunk(ServerRef, PlayerPid, {CX, CZ} = Coords)
  when is_pid(PlayerPid), is_integer(CX), is_integer(CZ) ->
    gen_server:cast(ServerRef, {update_player_chunk, PlayerPid, Coords}).

-spec remove_player(pid()) -> ok.
remove_player(PlayerPid) ->
    remove_player(?SERVER, PlayerPid).

-spec remove_player(gen_server:server_ref(), pid()) -> ok.
remove_player(ServerRef, PlayerPid) when is_pid(PlayerPid) ->
    gen_server:cast(ServerRef, {remove_player, PlayerPid}).

%%====================================================================
%% Introspection API
%%====================================================================

-spec stats() -> map().
stats() ->
    stats(?SERVER).

-spec stats(gen_server:server_ref()) -> map().
stats(ServerRef) ->
    gen_server:call(ServerRef, stats, 30000).

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([Opts]) ->
    case resolve_max_workers(Opts) of
        {ok, MaxWorkers} ->
            {ok, #state{max_workers = MaxWorkers, priority_tree = gb_trees:empty()}};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(stats, _From, State) ->
    Reply = #{
        max_workers => State#state.max_workers,
        active_workers => map_size(State#state.active_workers),
        queued_jobs => map_size(State#state.queued_jobs),
        leased_chunks => map_size(State#state.leased_chunks),
        tracked_players => map_size(State#state.player_chunks)
    },
    {reply, Reply, State};

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast({submit, JobRef, Coords, WorkFun, Owner, Lease, PrioritySpec, Stage}, State) ->
    OwnerMon = erlang:monitor(process, Owner),
    Seq = State#state.seq,
    LeaseCoords = lease_coords(Lease, Coords),
    Score = compute_priority(PrioritySpec, Coords, State#state.player_chunks),
    TreeKey = {Score, Seq},
    Job = #job{
        ref = JobRef,
        coords = Coords,
        work_fun = WorkFun,
        owner = Owner,
        owner_mon = OwnerMon,
        lease = Lease,
        lease_coords = LeaseCoords,
        priority_spec = PrioritySpec,
        stage = Stage,
        seq = Seq,
        tree_key = TreeKey
    },
    State1 = State#state{
        seq = Seq + 1,
        queued_jobs = maps:put(JobRef, Job, State#state.queued_jobs),
        priority_tree = gb_trees:insert(TreeKey, JobRef, State#state.priority_tree),
        owner_mon_to_job = maps:put(OwnerMon, JobRef, State#state.owner_mon_to_job)
    },
    {noreply, dispatch(State1)};

handle_cast({cancel, JobRef}, State) ->
    State1 = cancel_job(JobRef, State),
    {noreply, dispatch(State1)};

handle_cast({update_player_chunk, PlayerPid, Coords}, State) ->
    State1 = handle_update_player_chunk(PlayerPid, Coords, State),
    {noreply, State1};

handle_cast({remove_player, PlayerPid}, State) ->
    State1 = handle_remove_player(PlayerPid, State),
    {noreply, State1};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({wg_worker_done, JobRef, WorkerPid, Result}, State) ->
    case maps:find(JobRef, State#state.active_workers) of
        {ok, #active_worker{worker_pid = WorkerPid, owner = Owner} = Active} ->
            State1 = finish_active_worker(JobRef, Active, State),
            Owner ! {wg_job_done, JobRef, Result},
            {noreply, dispatch(State1)};
        _ ->
            {noreply, State}
    end;

handle_info({'DOWN', MonRef, process, _Pid, Reason}, State) ->
    case maps:find(MonRef, State#state.worker_mon_to_job) of
        {ok, JobRef} ->
            State1 = handle_worker_down(JobRef, Reason, State),
            {noreply, dispatch(State1)};
        error ->
            case maps:find(MonRef, State#state.owner_mon_to_job) of
                {ok, JobRef} ->
                    State1 = cancel_job(JobRef, State),
                    {noreply, dispatch(State1)};
                error ->
                    case maps:find(MonRef, State#state.player_mon_to_pid) of
                        {ok, PlayerPid} ->
                            {noreply, handle_remove_player(PlayerPid, State)};
                        error ->
                            {noreply, State}
                    end
            end
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    maps:foreach(
        fun(_JobRef, #active_worker{worker_pid = WPid, worker_mon = WMon, owner_mon = OMon}) ->
            erlang:demonitor(WMon, [flush]),
            exit(WPid, kill),
            erlang:demonitor(OMon, [flush])
        end,
        State#state.active_workers
    ),
    maps:foreach(
        fun(_JobRef, #job{owner_mon = OMon}) ->
            erlang:demonitor(OMon, [flush])
        end,
        State#state.queued_jobs
    ),
    maps:foreach(
        fun(_PlayerPid, PMon) ->
            erlang:demonitor(PMon, [flush])
        end,
        State#state.player_mons
    ),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Internal helpers
%%====================================================================

resolve_max_workers(Opts) ->
    Val = case maps:find(max_workers, Opts) of
        {ok, V} -> V;
        error ->
            case application:get_env(adamantum, wg_max_workers) of
                {ok, V} -> V;
                undefined ->
                    case wg_config:is_initialized() of
                        true -> wg_config:max_workers();
                        false -> default_max_workers()
                    end
            end
    end,
    case Val of
        N when is_integer(N), N >= 1 -> {ok, N};
        _ -> {error, {invalid_max_workers, Val}}
    end.

validate_lease(none) -> ok;
validate_lease(single) -> ok;
validate_lease(region_3x3) -> ok;
validate_lease(Other) -> error({invalid_lease, Other}).

validate_priority(auto) -> ok;
validate_priority(N) when is_number(N) -> ok;
validate_priority(Other) -> error({invalid_priority, Other}).

lease_coords(none, _Coords) ->
    [];
lease_coords(single, Coords) ->
    [Coords];
lease_coords(region_3x3, {CX, CZ}) ->
    [{CX + DX, CZ + DZ} || DX <- [-1, 0, 1], DZ <- [-1, 0, 1]].

compute_priority(Priority, _Coords, _PlayerChunks) when is_number(Priority) ->
    Priority;
compute_priority(auto, {CX, CZ}, PlayerChunks) ->
    case map_size(PlayerChunks) of
        0 ->
            0;
        _ ->
            Res = maps:fold(
                fun(_Pid, {PX, PZ}, MinDist) ->
                    DX = CX - PX,
                    DZ = CZ - PZ,
                    Dist = DX * DX + DZ * DZ,
                    case MinDist of
                        undefined -> Dist;
                        _ when Dist < MinDist -> Dist;
                        _ -> MinDist
                    end
                end,
                undefined,
                PlayerChunks
            ),
            case Res of
                undefined -> 0;
                MinDist -> MinDist
            end
    end.

handle_update_player_chunk(PlayerPid, Coords, State) ->
    case maps:find(PlayerPid, State#state.player_chunks) of
        {ok, Coords} ->
            State;
        {ok, _OldCoords} ->
            State#state{
                player_chunks = maps:put(PlayerPid, Coords, State#state.player_chunks),
                queue_dirty = map_size(State#state.queued_jobs) > 0
            };
        error ->
            PMon = erlang:monitor(process, PlayerPid),
            State#state{
                player_chunks = maps:put(PlayerPid, Coords, State#state.player_chunks),
                player_mons = maps:put(PlayerPid, PMon, State#state.player_mons),
                player_mon_to_pid = maps:put(PMon, PlayerPid, State#state.player_mon_to_pid),
                queue_dirty = map_size(State#state.queued_jobs) > 0
            }
    end.

handle_remove_player(PlayerPid, State) ->
    case maps:find(PlayerPid, State#state.player_mons) of
        {ok, PMon} ->
            erlang:demonitor(PMon, [flush]),
            State#state{
                player_chunks = maps:remove(PlayerPid, State#state.player_chunks),
                player_mons = maps:remove(PlayerPid, State#state.player_mons),
                player_mon_to_pid = maps:remove(PMon, State#state.player_mon_to_pid),
                queue_dirty = map_size(State#state.queued_jobs) > 0
            };
        error ->
            State
    end.

dispatch(#state{max_workers = MaxWorkers, active_workers = Active, queued_jobs = Queued} = State)
  when map_size(Active) >= MaxWorkers; map_size(Queued) =:= 0 ->
    State;
dispatch(#state{queue_dirty = true} = State) ->
    dispatch(rebuild_priority_tree(State));
dispatch(State) ->
    Iter = gb_trees:iterator(State#state.priority_tree),
    case find_eligible_job(Iter, State#state.queued_jobs, State#state.leased_chunks) of
        none ->
            State;
        {ok, Job} ->
            State1 = start_job(Job, State),
            dispatch(State1)
    end.

rebuild_priority_tree(#state{queued_jobs = Queued, player_chunks = PlayerChunks} = State) ->
    {Entries, NewQueued} = maps:fold(
        fun(JobRef, #job{coords = Coords, priority_spec = PrioSpec, seq = Seq} = Job, {AccEntries, AccQueued}) ->
            Score = compute_priority(PrioSpec, Coords, PlayerChunks),
            TreeKey = {Score, Seq},
            {[{TreeKey, JobRef} | AccEntries], AccQueued#{JobRef => Job#job{tree_key = TreeKey}}}
        end,
        {[], #{}},
        Queued
    ),
    SortedEntries = lists:keysort(1, Entries),
    NewTree = gb_trees:from_orddict(SortedEntries),
    State#state{
        queued_jobs = NewQueued,
        priority_tree = NewTree,
        queue_dirty = false
    }.

find_eligible_job(Iter, QueuedJobs, LeasedChunks) ->
    case gb_trees:next(Iter) of
        none ->
            none;
        {_Key, JobRef, NextIter} ->
            Job = maps:get(JobRef, QueuedJobs),
            case has_lease_conflict(Job#job.lease_coords, LeasedChunks) of
                true ->
                    find_eligible_job(NextIter, QueuedJobs, LeasedChunks);
                false ->
                    {ok, Job}
            end
    end.

has_lease_conflict([], _LeasedChunks) ->
    false;
has_lease_conflict([Coord | Rest], LeasedChunks) ->
    case maps:is_key(Coord, LeasedChunks) of
        true -> true;
        false -> has_lease_conflict(Rest, LeasedChunks)
    end.

start_job(#job{
    ref = JobRef,
    work_fun = WorkFun,
    owner = Owner,
    owner_mon = OwnerMon,
    lease_coords = LeaseCoords,
    tree_key = TreeKey
}, State) ->
    SchedulerPid = self(),
    {WorkerPid, WorkerMon} = spawn_monitor(fun() ->
        Result = WorkFun(),
        SchedulerPid ! {wg_worker_done, JobRef, self(), Result}
    end),
    Active = #active_worker{
        ref = JobRef,
        worker_pid = WorkerPid,
        worker_mon = WorkerMon,
        owner = Owner,
        owner_mon = OwnerMon,
        lease_coords = LeaseCoords
    },
    NewLeased = acquire_leases(LeaseCoords, JobRef, State#state.leased_chunks),
    State#state{
        queued_jobs = maps:remove(JobRef, State#state.queued_jobs),
        priority_tree = gb_trees:delete(TreeKey, State#state.priority_tree),
        active_workers = maps:put(JobRef, Active, State#state.active_workers),
        worker_mon_to_job = maps:put(WorkerMon, JobRef, State#state.worker_mon_to_job),
        leased_chunks = NewLeased
    }.

finish_active_worker(JobRef, #active_worker{
    worker_mon = WMon,
    owner_mon = OMon,
    lease_coords = LeaseCoords
}, State) ->
    erlang:demonitor(WMon, [flush]),
    erlang:demonitor(OMon, [flush]),
    State#state{
        active_workers = maps:remove(JobRef, State#state.active_workers),
        worker_mon_to_job = maps:remove(WMon, State#state.worker_mon_to_job),
        owner_mon_to_job = maps:remove(OMon, State#state.owner_mon_to_job),
        leased_chunks = release_leases(LeaseCoords, State#state.leased_chunks)
    }.

handle_worker_down(JobRef, Reason, State) ->
    case maps:find(JobRef, State#state.active_workers) of
        {ok, #active_worker{worker_mon = WMon, owner = Owner, owner_mon = OMon, lease_coords = LeaseCoords}} ->
            erlang:demonitor(OMon, [flush]),
            State1 = State#state{
                active_workers = maps:remove(JobRef, State#state.active_workers),
                worker_mon_to_job = maps:remove(WMon, State#state.worker_mon_to_job),
                owner_mon_to_job = maps:remove(OMon, State#state.owner_mon_to_job),
                leased_chunks = release_leases(LeaseCoords, State#state.leased_chunks)
            },
            Owner ! {wg_job_error, JobRef, Reason},
            State1;
        error ->
            State
    end.

cancel_job(JobRef, State) ->
    case maps:find(JobRef, State#state.queued_jobs) of
        {ok, #job{owner_mon = OMon, tree_key = TreeKey}} ->
            erlang:demonitor(OMon, [flush]),
            State#state{
                queued_jobs = maps:remove(JobRef, State#state.queued_jobs),
                priority_tree = gb_trees:delete_any(TreeKey, State#state.priority_tree),
                owner_mon_to_job = maps:remove(OMon, State#state.owner_mon_to_job)
            };
        error ->
            case maps:find(JobRef, State#state.active_workers) of
                {ok, #active_worker{worker_pid = WPid, worker_mon = WMon, owner_mon = OMon, lease_coords = LCoords}} ->
                    erlang:demonitor(WMon, [flush]),
                    exit(WPid, kill),
                    erlang:demonitor(OMon, [flush]),
                    State#state{
                        active_workers = maps:remove(JobRef, State#state.active_workers),
                        worker_mon_to_job = maps:remove(WMon, State#state.worker_mon_to_job),
                        owner_mon_to_job = maps:remove(OMon, State#state.owner_mon_to_job),
                        leased_chunks = release_leases(LCoords, State#state.leased_chunks)
                    };
                error ->
                    State
            end
    end.

acquire_leases([], _JobRef, LeasedChunks) ->
    LeasedChunks;
acquire_leases([Coord | Rest], JobRef, LeasedChunks) ->
    acquire_leases(Rest, JobRef, maps:put(Coord, JobRef, LeasedChunks)).

release_leases([], LeasedChunks) ->
    LeasedChunks;
release_leases([Coord | Rest], LeasedChunks) ->
    release_leases(Rest, maps:remove(Coord, LeasedChunks)).
