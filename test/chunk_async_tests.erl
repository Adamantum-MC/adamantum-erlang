-module(chunk_async_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

chunk_async_test_() ->
    {foreach,
     fun setup/0,
     fun cleanup/1,
     [
      {"Non-blocking init and parallel generation", fun test_parallel_generation/0},
      {"In-flight deduplication for sync and async callers", fun test_inflight_dedup/0},
      {"FIFO ordering of queued block operations", fun test_fifo_queued_ops/0},
      {"Generator crash resilience and retry", fun test_generator_crash_and_retry/0},
      {"Supervisor fault isolation and world_manager recovery", fun test_supervisor_fault_isolation/0},
      {"Mnesia pre-load bypass and chunk unloading", fun test_mnesia_preload_and_unload/0}
     ]}.

setup() ->
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    {ok, SupPid} = chunk_sup:start_link(),
    {SupPid, undefined}.

cleanup(_State) ->
    try world_manager:stop() catch _:_ -> ok end,
    try gen_server:stop(chunk_sup) catch _:_ -> ok end,
    application:stop(mnesia).

%%====================================================================
%% Tests
%%====================================================================

test_parallel_generation() ->
    TestPid = self(),
    GateGen = fun(CX, CZ) ->
        TestPid ! {gen_started, {CX, CZ}, self()},
        receive
            {release, {CX, CZ}} -> chunk:normal_chunk_column(CX, CZ)
        after 5000 ->
            error(gate_timeout)
        end
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => GateGen}}),

    Coords = [{0, 0}, {0, 1}, {1, 0}, {1, 1}],
    Pids = [world_manager:get_chunk_manager(CX, CZ) || {CX, CZ} <- Coords],
    ?assertEqual(4, length(lists:usort(Pids))),
    lists:foreach(
        fun(Pid) -> ?assertEqual(generating, chunk_manager:get_status(Pid)) end,
        Pids
    ),

    %% All 4 worker processes must have started concurrently before any is released.
    Workers = lists:map(
        fun({CX, CZ}) ->
            receive
                {gen_started, {CX, CZ}, WorkerPid} -> {CX, CZ, WorkerPid}
            after 2000 ->
                ?assert(false)
            end
        end,
        Coords
    ),

    lists:foreach(
        fun({CX, CZ, WorkerPid}) -> WorkerPid ! {release, {CX, CZ}} end,
        Workers
    ),

    lists:foreach(
        fun(Pid) ->
            {ok, Chunk} = chunk_manager:get_chunk(Pid),
            ?assertMatch(#chunk_records:chunk_column{}, Chunk),
            ?assertEqual(ready, chunk_manager:get_status(Pid))
        end,
        Pids
    ).

test_inflight_dedup() ->
    TestPid = self(),
    Counter = counters:new(1, [atomics]),
    GateGen = fun(CX, CZ) ->
        counters:add(Counter, 1, 1),
        TestPid ! {gen_started, self()},
        receive
            release -> chunk:normal_chunk_column(CX, CZ)
        after 5000 ->
            error(gate_timeout)
        end
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => GateGen}}),

    ChunkPid = world_manager:get_chunk_manager(2, 3),
    WorkerPid = receive
        {gen_started, WPid} -> WPid
    after 2000 ->
        error(worker_did_not_start)
    end,

    %% Issue 2 concurrent sync calls and 2 async requests (duplicate subscriber).
    Sync1 = spawn_caller(fun() -> chunk_manager:get_chunk(ChunkPid) end),
    Sync2 = spawn_caller(fun() -> chunk_manager:get_chunk(ChunkPid, 2, 3) end),
    world_manager:request_chunk(2, 3, TestPid),
    world_manager:request_chunk(2, 3, TestPid),

    Sub2 = spawn(fun() ->
        receive
            Msg -> TestPid ! {sub2_got, Msg}
        after 2000 ->
            TestPid ! {sub2_got, timeout}
        end
    end),
    chunk_manager:request_chunk(ChunkPid, Sub2),

    wait_chunk_queues(ChunkPid, 2, 3, 2, 2),

    WorkerPid ! release,

    {ok, C1} = await_caller(Sync1),
    {ok, C2} = await_caller(Sync2),
    ?assertMatch(#chunk_records:chunk_column{}, C1),
    ?assertEqual(C1, C2),

    receive
        {chunk_ready, {2, 3}, C3} -> ?assertEqual(C1, C3)
    after 2000 ->
        ?assert(false)
    end,
    receive
        {chunk_ready, {2, 3}, _} -> ?assert(false)
    after 50 ->
        ok
    end,

    receive
        {sub2_got, {chunk_ready, {2, 3}, C4}} -> ?assertEqual(C1, C4)
    after 2000 ->
        ?assert(false)
    end,

    ?assertEqual(1, counters:get(Counter, 1)).

test_fifo_queued_ops() ->
    TestPid = self(),
    GateGen = fun(CX, CZ) ->
        TestPid ! {gen_started, self()},
        receive
            release -> chunk:normal_chunk_column(CX, CZ)
        after 5000 ->
            error(gate_timeout)
        end
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => GateGen}}),

    ChunkPid = world_manager:get_chunk_manager(0, 0),
    WorkerPid = receive
        {gen_started, WPid} -> WPid
    after 2000 ->
        error(worker_did_not_start)
    end,

    %% Queue set_block first, wait until chunk_manager has recorded it, then queue get_block.
    SetCaller = spawn_caller(fun() -> chunk_manager:set_block(ChunkPid, 3, 64, 4, 42) end),
    wait_chunk_queues(ChunkPid, 0, 0, 1, any),

    GetCaller = spawn_caller(fun() -> chunk_manager:get_block(ChunkPid, 3, 64, 4) end),
    wait_chunk_queues(ChunkPid, 0, 0, 2, any),

    WorkerPid ! release,

    ?assertEqual({ok, 42}, await_caller(SetCaller)),
    ?assertEqual({ok, 42}, await_caller(GetCaller)).

test_generator_crash_and_retry() ->
    Counter = counters:new(1, [atomics]),
    TestPid = self(),
    GatedFlakyGen = fun(CX, CZ) ->
        Attempt = counters:get(Counter, 1) + 1,
        counters:add(Counter, 1, 1),
        case Attempt of
            1 ->
                TestPid ! {attempt1, self()},
                receive crash_now -> error(boom) after 5000 -> error(timeout) end;
            _ ->
                chunk:normal_chunk_column(CX, CZ)
        end
    end,
    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => GatedFlakyGen}}),

    ChunkPid = world_manager:get_chunk_manager(4, 4),
    Worker1 = receive
        {attempt1, WPid} -> WPid
    after 2000 ->
        error(attempt1_not_started)
    end,

    world_manager:request_chunk(4, 4, TestPid),
    SyncWaiter = spawn_caller(fun() -> chunk_manager:get_chunk(ChunkPid) end),
    wait_chunk_queues(ChunkPid, 4, 4, 1, 1),

    Worker1 ! crash_now,

    ?assertMatch({error, {generation_failed, {boom, _}}}, await_caller(SyncWaiter)),
    receive
        {chunk_error, {4, 4}, {boom, _}} -> ok
    after 2000 ->
        ?assert(false)
    end,

    ?assert(is_process_alive(ChunkPid)),
    ?assertEqual(empty, chunk_manager:get_status(ChunkPid)),

    %% Second call retries from empty and succeeds.
    {ok, Chunk} = chunk_manager:get_chunk(ChunkPid),
    ?assertMatch(#chunk_records:chunk_column{}, Chunk),
    ?assertEqual(ready, chunk_manager:get_status(ChunkPid)).

test_supervisor_fault_isolation() ->
    {ok, _} = world_manager:start_link(),
    Pid1 = world_manager:get_chunk_manager(7, -3),
    {ok, _} = chunk_manager:get_chunk(Pid1),

    MonRef = erlang:monitor(process, Pid1),
    exit(Pid1, kill),
    receive
        {'DOWN', MonRef, process, Pid1, killed} -> ok
    after 2000 ->
        ?assert(false)
    end,

    %% Wait until world_manager processes its own 'DOWN' and clears ETS.
    wait_until(fun() -> world_manager:loaded_chunk_count() =:= 0 end),

    ?assert(is_process_alive(whereis(world_manager))),
    ?assert(is_process_alive(whereis(chunk_sup))),

    Pid2 = world_manager:get_chunk_manager(7, -3),
    ?assertNotEqual(Pid1, Pid2),
    ?assert(is_process_alive(Pid2)),
    {ok, Chunk} = chunk_manager:get_chunk(Pid2),
    ?assertMatch(#chunk_records:chunk_column{}, Chunk).

test_mnesia_preload_and_unload() ->
    Counter = counters:new(1, [atomics]),
    TrackingGen = fun(_CX, _CZ) ->
        counters:add(Counter, 1, 1),
        error(should_not_generate)
    end,

    %% Build a pre-saved chunk with a sentinel block at (5*16 + 1, 64, 5*16 + 2).
    BaseChunk = chunk:normal_chunk_column(5, 5),
    Section = chunk:get_chunk_from_chunk_column(BaseChunk, 64),
    UpdatedSection = chunk:set_block_at_index(1, 64 band 15, 2, 99, Section),
    SavedChunk = chunk:insert_chunk_into_chunk_column(BaseChunk, 64, UpdatedSection),
    world_manager:save_chunk({5, 5}, SavedChunk),

    {ok, _} = world_manager:start_link(#{chunk_opts => #{generator => TrackingGen}}),

    Pid = world_manager:get_chunk_manager(5, 5),
    ?assertEqual(1, world_manager:loaded_chunk_count()),
    {ok, LoadedChunk} = chunk_manager:get_chunk(Pid),
    ?assertEqual(SavedChunk, LoadedChunk),
    ?assertEqual({ok, 99}, chunk_manager:get_block(Pid, 5 * 16 + 1, 64, 5 * 16 + 2)),
    ?assertEqual(0, counters:get(Counter, 1)),

    MonRef = erlang:monitor(process, Pid),
    ok = world_manager:unload_chunk(5, 5),
    receive
        {'DOWN', MonRef, process, Pid, normal} -> ok
    after 2000 ->
        ?assert(false)
    end,
    ?assertNot(is_process_alive(Pid)),
    ?assertEqual(0, world_manager:loaded_chunk_count()).

%%====================================================================
%% Helpers
%%====================================================================

spawn_caller(Fun) ->
    Parent = self(),
    Ref = make_ref(),
    spawn(fun() ->
        Res = Fun(),
        Parent ! {caller_done, Ref, Res}
    end),
    Ref.

await_caller(Ref) ->
    receive
        {caller_done, Ref, Res} -> Res
    after 5000 ->
        error(caller_timeout)
    end.

wait_chunk_queues(ChunkPid, ExpectedCX, ExpectedCZ, ExpectedWaiters, ExpectedSubs) ->
    wait_until(fun() ->
        State = sys:get_state(ChunkPid),
        ExpectedCX =:= records:get(chunk_x, State) andalso
            ExpectedCZ =:= records:get(chunk_z, State) andalso
            generating =:= records:get(status, State) andalso
            undefined =:= records:get(chunk, State) andalso
            length(records:get(waiters, State)) =:= ExpectedWaiters andalso
            (ExpectedSubs =:= any orelse length(records:get(subscribers, State)) =:= ExpectedSubs)
    end).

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
