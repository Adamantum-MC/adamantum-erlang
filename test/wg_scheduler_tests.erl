-module(wg_scheduler_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

%%====================================================================
%% Test suites
%%====================================================================

wg_config_test_() ->
    {foreach,
     fun config_setup/0,
     fun config_cleanup/1,
     [
      {"wg_config init loads overworld settings and accessors", fun test_wg_config_init_and_accessors/0},
      {"wg_config env overrides and start_link returns ignore", fun test_wg_config_env_overrides_and_start_link/0},
      {"wg_config errors on missing file and uninitialized access", fun test_wg_config_missing_file_error/0}
     ]}.

wg_scheduler_unit_test_() ->
    {foreach,
     fun sched_setup/0,
     fun sched_cleanup/1,
     [
      {"Bounded worker pool cap and app env configuration", fun test_bounded_worker_cap_and_env/0},
      {"Nearest-player priority queue and dynamic re-ranking", fun test_priority_nearest_player_and_rerank/0},
      {"Exclusive 3x3 region leases without head-of-line blocking", fun test_exclusive_3x3_leases_and_no_hol_blocking/0},
      {"Worker crash recovery, explicit cancel, and owner death cleanup", fun test_worker_crash_cancel_and_owner_death/0}
     ]}.

wg_scheduler_integration_test_() ->
    {foreach,
     fun integ_setup/0,
     fun integ_cleanup/1,
     [
      {"chunk_manager uses wg_scheduler cap and nearest-player priority", fun test_chunk_manager_throttled_and_nearest_player_order/0},
      {"chunk_manager recovers from scheduled worker crash and unload cancels job", fun test_chunk_manager_scheduled_worker_crash_and_unload_cancel/0}
     ]}.

sup_spec_test() ->
    {ok, {{one_for_all, 0, 1}, Children}} = sup:init([]),
    ChildIds = [Id || {Id, _, _, _, _, _} <- Children],
    ?assertEqual(
        [pg, wg_config_init, chunk_sup, world_manager, wg_scheduler, wg_stage_manager, listen],
        ChildIds
    ),
    ?assertEqual(ok, supervisor:check_childspecs(Children)).

%%====================================================================
%% Setup & Cleanup
%%====================================================================

config_setup() ->
    clear_wg_state(),
    ok.

config_cleanup(_State) ->
    clear_wg_state(),
    ok.

sched_setup() ->
    clear_wg_state(),
    ok.

sched_cleanup(_State) ->
    try wg_scheduler:stop() catch _:_ -> ok end,
    clear_wg_state(),
    ok.

integ_setup() ->
    clear_wg_state(),
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    ok.

integ_cleanup(_State) ->
    try world_manager:stop() catch _:_ -> ok end,
    try gen_server:stop(chunk_sup) catch _:_ -> ok end,
    try wg_scheduler:stop() catch _:_ -> ok end,
    application:stop(mnesia),
    clear_wg_state(),
    ok.

clear_wg_state() ->
    try persistent_term:erase({wg_config, settings}) catch _:_ -> ok end,
    application:unset_env(adamantum, world_seed),
    application:unset_env(adamantum, wg_max_workers),
    application:unset_env(adamantum, wg_overworld_settings_path).

%%====================================================================
%% wg_config Tests
%%====================================================================

test_wg_config_init_and_accessors() ->
    ?assertEqual(max(1, erlang:system_info(schedulers_online) - 1), wg_config:default_max_workers()),
    ?assertEqual(false, wg_config:is_initialized()),
    ?assertEqual(ok, wg_config:init()),
    ?assertEqual(true, wg_config:is_initialized()),
    ?assertEqual(0, wg_config:seed()),
    ?assertEqual(wg_config:default_max_workers(), wg_config:max_workers()),

    Overworld = wg_config:overworld(),
    ?assertEqual(-64, maps:get(min_y, Overworld)),
    ?assertEqual(384, maps:get(height, Overworld)),
    ?assertEqual(1, maps:get(size_horizontal, Overworld)),
    ?assertEqual(2, maps:get(size_vertical, Overworld)),
    ?assertEqual(4, maps:get(cell_width, Overworld)),
    ?assertEqual(8, maps:get(cell_height, Overworld)),
    ?assertEqual(63, maps:get(sea_level, Overworld)),
    ?assertEqual(true, maps:get(aquifers_enabled, Overworld)),
    ?assertEqual(true, maps:get(ore_veins_enabled, Overworld)),
    ?assertEqual(false, maps:get(legacy_random_source, Overworld)),
    ?assertEqual(<<"minecraft:stone">>, maps:get(default_block, Overworld)),
    ?assertEqual(<<"minecraft:water">>, maps:get(default_fluid, Overworld)),
    ?assertEqual(#{<<"level">> => <<"0">>}, maps:get(default_fluid_properties, Overworld)).

test_wg_config_env_overrides_and_start_link() ->
    application:set_env(adamantum, world_seed, 12345),
    application:set_env(adamantum, wg_max_workers, 3),
    ?assertEqual(ignore, wg_config:start_link()),
    ?assertEqual(12345, wg_config:seed()),
    ?assertEqual(3, wg_config:max_workers()),
    %% Idempotent re-init succeeds cleanly
    ?assertEqual(ok, wg_config:init()).

test_wg_config_missing_file_error() ->
    ?assertError(wg_config_not_initialized, wg_config:get()),
    ?assertMatch(
        {error, {read_overworld_settings_failed, "does_not_exist.json", enoent}},
        wg_config:init(#{overworld_settings_path => "does_not_exist.json"})
    ),
    ?assertEqual(false, wg_config:is_initialized()).

%%====================================================================
%% wg_scheduler Unit Tests
%%====================================================================

test_bounded_worker_cap_and_env() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 2}),
    TestPid = self(),
    Counter = counters:new(1, [atomics]),

    Jobs = [
        wg_scheduler:submit({I, 0}, fun() ->
            counters:add(Counter, 1, 1),
            TestPid ! {worker_started, I, self()},
            receive
                release ->
                    counters:sub(Counter, 1, 1),
                    I
            after 5000 ->
                error(gate_timeout)
            end
        end)
        || I <- lists:seq(1, 6)
    ],
    Refs = [R || {ok, R} <- Jobs],

    wait_until(fun() ->
        Stats = wg_scheduler:stats(),
        maps:get(active_workers, Stats) =:= 2 andalso
        maps:get(queued_jobs, Stats) =:= 4 andalso
        counters:get(Counter, 1) =:= 2
    end),
    ?assertEqual(2, counters:get(Counter, 1)),

    %% Drain all 6 jobs, verifying active count never exceeds 2
    Completed = drain_gated_workers(6, Counter, []),
    ?assertEqual(lists:seq(1, 6), lists:sort(Completed)),
    lists:foreach(
        fun(JobRef) ->
            receive
                {wg_job_done, JobRef, _} -> ok
            after 2000 ->
                ?assert(false)
            end
        end,
        Refs
    ),
    ?assertMatch(#{active_workers := 0, queued_jobs := 0}, wg_scheduler:stats()),

    %% Verify adamantum wg_max_workers app env pickup
    ok = wg_scheduler:stop(),
    application:set_env(adamantum, wg_max_workers, 3),
    {ok, _} = wg_scheduler:start_link(),
    ?assertEqual(3, maps:get(max_workers, wg_scheduler:stats())).

test_priority_nearest_player_and_rerank() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 1}),
    TestPid = self(),

    P1 = spawn(fun() -> receive stop -> ok end end),
    wg_scheduler:update_player_chunk(P1, {0, 0}),
    %% Sync cast via call
    ?assertEqual(1, maps:get(tracked_players, wg_scheduler:stats())),

    %% Fill the single slot with a gate job
    {ok, GateRef} = wg_scheduler:submit({0, 0}, fun() ->
        TestPid ! {gate_started, self()},
        receive release -> gate after 5000 -> error(timeout) end
    end),
    GateWorker = receive {gate_started, WP} -> WP after 2000 -> error(no_gate) end,

    %% Submit far-to-near while gate is active
    FarToNear = [{10, 0}, {5, 0}, {1, 1}, {0, 1}],
    lists:foreach(
        fun(Coords) ->
            wg_scheduler:submit(Coords, fun() ->
                TestPid ! {ran, Coords},
                Coords
            end)
        end,
        FarToNear
    ),
    wait_until(fun() -> maps:get(queued_jobs, wg_scheduler:stats()) =:= 4 end),

    GateWorker ! release,
    receive {wg_job_done, GateRef, gate} -> ok after 2000 -> ?assert(false) end,

    Order1 = [receive {ran, C} -> C after 2000 -> error(missing_ran) end || _ <- FarToNear],
    ?assertEqual([{0, 1}, {1, 1}, {5, 0}, {10, 0}], Order1),

    %% Dynamic re-rank when player moves to {11, 0}
    {ok, GateRef2} = wg_scheduler:submit({0, 0}, fun() ->
        TestPid ! {gate2_started, self()},
        receive release -> gate2 after 5000 -> error(timeout) end
    end),
    GateWorker2 = receive {gate2_started, WP2} -> WP2 after 2000 -> error(no_gate2) end,

    wg_scheduler:submit({1, 0}, fun() -> TestPid ! {ran2, {1, 0}}, ok end),
    wg_scheduler:submit({10, 0}, fun() -> TestPid ! {ran2, {10, 0}}, ok end),
    wg_scheduler:update_player_chunk(P1, {11, 0}),
    wait_until(fun() -> maps:get(queued_jobs, wg_scheduler:stats()) =:= 2 end),

    GateWorker2 ! release,
    receive {wg_job_done, GateRef2, gate2} -> ok after 2000 -> ?assert(false) end,
    Order2 = [receive {ran2, C} -> C after 2000 -> error(missing_ran2) end || _ <- [1, 2]],
    ?assertEqual([{10, 0}, {1, 0}], Order2),

    %% Multi-player nearest distance, then player death cleanup
    P2 = spawn(fun() -> receive stop -> ok end end),
    wg_scheduler:update_player_chunk(P2, {50, 0}),
    ?assertEqual(2, maps:get(tracked_players, wg_scheduler:stats())),

    {ok, GateRef3} = wg_scheduler:submit({0, 0}, fun() ->
        TestPid ! {gate3_started, self()},
        receive release -> gate3 after 5000 -> error(timeout) end
    end),
    GateWorker3 = receive {gate3_started, WP3} -> WP3 after 2000 -> error(no_gate3) end,

    wg_scheduler:submit({20, 0}, fun() -> TestPid ! {ran3, {20, 0}}, ok end),
    wg_scheduler:submit({49, 0}, fun() -> TestPid ! {ran3, {49, 0}}, ok end),
    wait_until(fun() -> maps:get(queued_jobs, wg_scheduler:stats()) =:= 2 end),

    GateWorker3 ! release,
    receive {wg_job_done, GateRef3, gate3} -> ok after 2000 -> ?assert(false) end,
    Order3 = [receive {ran3, C} -> C after 2000 -> error(missing_ran3) end || _ <- [1, 2]],
    ?assertEqual([{49, 0}, {20, 0}], Order3),

    %% Kill P2; only P1 at {11, 0} remains so {20, 0} becomes closer than {49, 0}
    exit(P2, kill),
    wait_until(fun() -> maps:get(tracked_players, wg_scheduler:stats()) =:= 1 end),

    {ok, GateRef4} = wg_scheduler:submit({0, 0}, fun() ->
        TestPid ! {gate4_started, self()},
        receive release -> gate4 after 5000 -> error(timeout) end
    end),
    GateWorker4 = receive {gate4_started, WP4} -> WP4 after 2000 -> error(no_gate4) end,

    wg_scheduler:submit({49, 0}, fun() -> TestPid ! {ran4, {49, 0}}, ok end),
    wg_scheduler:submit({20, 0}, fun() -> TestPid ! {ran4, {20, 0}}, ok end),
    wait_until(fun() -> maps:get(queued_jobs, wg_scheduler:stats()) =:= 2 end),

    GateWorker4 ! release,
    receive {wg_job_done, GateRef4, gate4} -> ok after 2000 -> ?assert(false) end,
    Order4 = [receive {ran4, C} -> C after 2000 -> error(missing_ran4) end || _ <- [1, 2]],
    ?assertEqual([{20, 0}, {49, 0}], Order4),

    P1 ! stop.

test_exclusive_3x3_leases_and_no_hol_blocking() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 3}),
    TestPid = self(),

    GateJob = fun(Tag) ->
        fun() ->
            TestPid ! {started, Tag, self()},
            receive release -> Tag after 5000 -> error(timeout) end
        end
    end,

    {ok, RefA} = wg_scheduler:submit({0, 0}, GateJob(a), #{lease => region_3x3, priority => 1}),
    WorkerA = receive {started, a, WA} -> WA after 2000 -> error(a_not_started) end,
    ?assertEqual(9, maps:get(leased_chunks, wg_scheduler:stats())),

    %% B overlaps A ({0..2} x {-1..1}), C overlaps A at {1, 1} ({1..3} x {1..3}),
    %% D is disjoint from A ({2..4} x {-1..1}), and E has lease => none.
    {ok, RefB} = wg_scheduler:submit({1, 0}, GateJob(b), #{lease => region_3x3, priority => 2}),
    {ok, RefC} = wg_scheduler:submit({2, 2}, GateJob(c), #{lease => region_3x3, priority => 3}),
    {ok, RefD} = wg_scheduler:submit({3, 0}, GateJob(d), #{lease => region_3x3, priority => 4}),
    {ok, RefE} = wg_scheduler:submit({0, 0}, GateJob(e), #{lease => none, priority => 5}),

    %% D and E bypass blocked B & C immediately (no HOL blocking)
    WorkerD = receive {started, d, WD} -> WD after 2000 -> error(d_not_started) end,
    WorkerE = receive {started, e, WE} -> WE after 2000 -> error(e_not_started) end,
    ?assertMatch(#{active_workers := 3, queued_jobs := 2, leased_chunks := 18}, wg_scheduler:stats()),

    %% Neither B nor C can start while A holds [-1..1]x[-1..1]
    WorkerD ! release,
    WorkerE ! release,
    receive {wg_job_done, RefD, d} -> ok after 2000 -> ?assert(false) end,
    receive {wg_job_done, RefE, e} -> ok after 2000 -> ?assert(false) end,
    ?assertMatch(#{active_workers := 1, queued_jobs := 2, leased_chunks := 9}, wg_scheduler:stats()),

    %% Releasing A unblocks B; C still overlaps B at {1,1}/{2,1} so C waits for B
    WorkerA ! release,
    receive {wg_job_done, RefA, a} -> ok after 2000 -> ?assert(false) end,
    WorkerB = receive {started, b, WB} -> WB after 2000 -> error(b_not_started) end,
    ?assertMatch(#{active_workers := 1, queued_jobs := 1, leased_chunks := 9}, wg_scheduler:stats()),

    WorkerB ! release,
    receive {wg_job_done, RefB, b} -> ok after 2000 -> ?assert(false) end,
    WorkerC = receive {started, c, WC} -> WC after 2000 -> error(c_not_started) end,
    WorkerC ! release,
    receive {wg_job_done, RefC, c} -> ok after 2000 -> ?assert(false) end,

    ?assertMatch(#{active_workers := 0, queued_jobs := 0, leased_chunks := 0}, wg_scheduler:stats()).

test_worker_crash_cancel_and_owner_death() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 1}),
    TestPid = self(),

    %% Worker crash releases slot + 3x3 lease and delivers wg_job_error
    {ok, CrashRef} = wg_scheduler:submit({0, 0}, fun() -> error(kaboom) end, #{lease => region_3x3}),
    {ok, OkRef} = wg_scheduler:submit({0, 0}, fun() -> ok end, #{lease => region_3x3}),

    receive
        {wg_job_error, CrashRef, {kaboom, _}} -> ok
    after 2000 ->
        ?assert(false)
    end,
    receive
        {wg_job_done, OkRef, ok} -> ok
    after 2000 ->
        ?assert(false)
    end,
    ?assertMatch(#{active_workers := 0, queued_jobs := 0, leased_chunks := 0}, wg_scheduler:stats()),

    %% Explicit cancel of active and queued jobs
    {ok, ActiveRef} = wg_scheduler:submit({1, 1}, fun() ->
        TestPid ! {cancel_target_started, self()},
        receive never -> ok after 10000 -> ok end
    end, #{lease => region_3x3}),
    WorkerPid = receive {cancel_target_started, WP} -> WP after 2000 -> error(not_started) end,
    WorkerMon = erlang:monitor(process, WorkerPid),

    {ok, QueuedRef} = wg_scheduler:submit({2, 2}, fun() ->
        TestPid ! should_never_run,
        ok
    end, #{lease => region_3x3}),
    wait_until(fun() ->
        maps:get(active_workers, wg_scheduler:stats()) =:= 1 andalso
        maps:get(queued_jobs, wg_scheduler:stats()) =:= 1
    end),

    ok = wg_scheduler:cancel(QueuedRef),
    ok = wg_scheduler:cancel(ActiveRef),
    receive
        {'DOWN', WorkerMon, process, WorkerPid, killed} -> ok
    after 2000 ->
        ?assert(false)
    end,
    ?assertMatch(#{active_workers := 0, queued_jobs := 0, leased_chunks := 0}, wg_scheduler:stats()),
    receive
        should_never_run -> ?assert(false)
    after 50 ->
        ok
    end,

    %% Owner death cancels both active and queued jobs and cleans up leases
    OwnerPid = spawn(fun() ->
        {ok, _} = wg_scheduler:submit({4, 4}, fun() ->
            TestPid ! {owner_job_started, self()},
            receive never -> ok after 10000 -> ok end
        end, #{lease => region_3x3}),
        {ok, _} = wg_scheduler:submit({4, 4}, fun() -> ok end, #{lease => region_3x3}),
        TestPid ! owner_submitted,
        receive die -> ok end
    end),
    OwnerJobWorker = receive {owner_job_started, OWP} -> OWP after 2000 -> error(owner_job_not_started) end,
    OwnerWorkerMon = erlang:monitor(process, OwnerJobWorker),
    receive owner_submitted -> ok after 2000 -> ?assert(false) end,
    wait_until(fun() ->
        maps:get(active_workers, wg_scheduler:stats()) =:= 1 andalso
        maps:get(queued_jobs, wg_scheduler:stats()) =:= 1
    end),

    exit(OwnerPid, kill),
    receive
        {'DOWN', OwnerWorkerMon, process, OwnerJobWorker, killed} -> ok
    after 2000 ->
        ?assert(false)
    end,
    wait_until(fun() ->
        Stats = wg_scheduler:stats(),
        maps:get(active_workers, Stats) =:= 0 andalso
        maps:get(queued_jobs, Stats) =:= 0 andalso
        maps:get(leased_chunks, Stats) =:= 0
    end).

%%====================================================================
%% Integration Tests (chunk_sup + world_manager + chunk_manager + wg_scheduler)
%%====================================================================

test_chunk_manager_throttled_and_nearest_player_order() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 2}),
    {ok, _} = chunk_sup:start_link(),
    TestPid = self(),
    GateGen = fun(CX, CZ) ->
        TestPid ! {gen_started, {CX, CZ}, self()},
        receive
            release -> chunk:normal_chunk_column(CX, CZ)
        after 5000 ->
            error(gate_timeout)
        end
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => GateGen}}),

    wg_scheduler:update_player_chunk(self(), {0, 0}),
    ?assertEqual(1, maps:get(tracked_players, wg_scheduler:stats())),

    %% Fill the 2 worker slots first
    GateCoords = [{0, 0}, {0, 1}],
    lists:foreach(fun({CX, CZ}) -> world_manager:request_chunk(CX, CZ, self()) end, GateCoords),
    GateWorkers = [
        receive {gen_started, Coords, WP} -> {Coords, WP} after 2000 -> error(gate_missing) end
        || Coords <- GateCoords
    ],
    ?assertMatch(#{active_workers := 2, queued_jobs := 0}, wg_scheduler:stats()),

    %% Submit 4 chunks far-to-near while slots are saturated
    QueuedCoords = [{8, 0}, {4, 0}, {2, 0}, {1, 0}],
    lists:foreach(fun({CX, CZ}) -> world_manager:request_chunk(CX, CZ, self()) end, QueuedCoords),
    wait_until(fun() ->
        Stats = wg_scheduler:stats(),
        maps:get(active_workers, Stats) =:= 2 andalso maps:get(queued_jobs, Stats) =:= 4
    end),

    %% Release first gate worker -> nearest queued chunk ({1, 0}) must start next
    [{_, GW1}, {_, GW2}] = GateWorkers,
    GW1 ! release,
    FirstNext = receive {gen_started, C1, W1} -> {C1, W1} after 2000 -> error(next1_missing) end,
    ?assertEqual({1, 0}, element(1, FirstNext)),

    %% Release second gate worker -> {2, 0} starts next
    GW2 ! release,
    SecondNext = receive {gen_started, C2, W2} -> {C2, W2} after 2000 -> error(next2_missing) end,
    ?assertEqual({2, 0}, element(1, SecondNext)),

    %% Release {1, 0} -> {4, 0} starts next
    element(2, FirstNext) ! release,
    ThirdNext = receive {gen_started, C3, W3} -> {C3, W3} after 2000 -> error(next3_missing) end,
    ?assertEqual({4, 0}, element(1, ThirdNext)),

    %% Release {2, 0} -> {8, 0} starts last
    element(2, SecondNext) ! release,
    FourthNext = receive {gen_started, C4, W4} -> {C4, W4} after 2000 -> error(next4_missing) end,
    ?assertEqual({8, 0}, element(1, FourthNext)),

    element(2, ThirdNext) ! release,
    element(2, FourthNext) ! release,

    AllCoords = GateCoords ++ QueuedCoords,
    lists:foreach(
        fun(Coords) ->
            receive
                {chunk_ready, Coords, #chunk_records:chunk_column{}} -> ok
            after 2000 ->
                ?assert(false)
            end
        end,
        AllCoords
    ),
    ?assertMatch(#{active_workers := 0, queued_jobs := 0}, wg_scheduler:stats()).

test_chunk_manager_scheduled_worker_crash_and_unload_cancel() ->
    {ok, _} = wg_scheduler:start_link(#{max_workers => 1}),
    {ok, _} = chunk_sup:start_link(),
    TestPid = self(),
    Counter = counters:new(1, [atomics]),

    Gen = fun
        (3, 3) ->
            Attempt = counters:get(Counter, 1) + 1,
            counters:add(Counter, 1, 1),
            case Attempt of
                1 -> error(boom);
                _ -> chunk:normal_chunk_column(3, 3)
            end;
        (6, 6) ->
            TestPid ! {unload_worker_started, self()},
            receive never -> chunk:normal_chunk_column(6, 6) after 10000 -> error(timeout) end;
        (CX, CZ) ->
            chunk:normal_chunk_column(CX, CZ)
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => Gen}}),

    Pid = world_manager:get_chunk_manager(3, 3),
    ?assertMatch({error, {generation_failed, {boom, _}}}, chunk_manager:get_chunk(Pid)),
    ?assertEqual(empty, chunk_manager:get_status(Pid)),
    {ok, Chunk} = chunk_manager:get_chunk(Pid),
    ?assertMatch(#chunk_records:chunk_column{}, Chunk),
    ?assertEqual(ready, chunk_manager:get_status(Pid)),

    %% Unloading an in-flight scheduled chunk cancels the scheduler job and kills the worker
    Pid6 = world_manager:get_chunk_manager(6, 6),
    Worker6 = receive {unload_worker_started, WP} -> WP after 2000 -> error(worker6_not_started) end,
    Worker6Mon = erlang:monitor(process, Worker6),
    Pid6Mon = erlang:monitor(process, Pid6),

    ok = world_manager:unload_chunk(6, 6),
    receive
        {'DOWN', Pid6Mon, process, Pid6, normal} -> ok
    after 2000 ->
        ?assert(false)
    end,
    receive
        {'DOWN', Worker6Mon, process, Worker6, killed} -> ok
    after 2000 ->
        ?assert(false)
    end,
    wait_until(fun() ->
        Stats = wg_scheduler:stats(),
        maps:get(active_workers, Stats) =:= 0 andalso maps:get(queued_jobs, Stats) =:= 0
    end).

%%====================================================================
%% Helpers
%%====================================================================

drain_gated_workers(0, _Counter, Acc) ->
    Acc;
drain_gated_workers(Remaining, Counter, Acc) ->
    ?assert(counters:get(Counter, 1) =< 2),
    receive
        {worker_started, Idx, WorkerPid} ->
            ?assert(counters:get(Counter, 1) =< 2),
            WorkerPid ! release,
            drain_gated_workers(Remaining - 1, Counter, [Idx | Acc])
    after 2000 ->
        error({missing_worker, Remaining, Acc})
    end.

wait_until(Pred) ->
    wait_until(Pred, 100).

wait_until(_Pred, 0) ->
    error(wait_until_timeout);
wait_until(Pred, Retries) ->
    case Pred() of
        true -> ok;
        false ->
            timer:sleep(10),
            wait_until(Pred, Retries - 1)
    end.
