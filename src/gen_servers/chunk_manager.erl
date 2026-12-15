-module(chunk_manager).
-behaviour(gen_server).
-include("src/mnesia_records/world_records.hrl").

%% API
-export([
    stop/1,
    start_link/1,
    start_link/2,
    get_status/1,
    get_chunk/1,
    get_chunk/3,
    request_chunk/1,
    request_chunk/2,
    get_block/4,
    set_block/5
]).

%% gen_server callbacks
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record #state{
    chunk_x :: integer(),
    chunk_z :: integer(),
    status = empty :: empty | generating | ready,
    chunk = undefined :: undefined | #chunk_records:chunk_column{},
    generator :: fun((integer(), integer()) -> #chunk_records:chunk_column{}),
    use_staged = true :: boolean(),
    worker_pid = undefined :: undefined | pid() | {scheduled, pid(), reference()} | {staged, pid(), reference()},
    worker_ref = undefined :: undefined | reference(),
    waiters = [] :: [{gen_server:from(), term()}],
    subscribers = [] :: [pid()]
}.

%% API

stop(PID) ->
    gen_server:call(PID, stop).

start_link({ChunkX, ChunkZ}) ->
    start_link({ChunkX, ChunkZ}, #{}).

start_link({ChunkX, ChunkZ}, Opts) ->
    gen_server:start_link(?MODULE, [{ChunkX, ChunkZ}, Opts], []).

get_status(PID) ->
    gen_server:call(PID, get_status).

get_chunk(PID) ->
    gen_server:call(PID, get_chunk, 30000).

get_chunk(PID, ChunkX, ChunkZ) ->
    gen_server:call(PID, {get_chunk, ChunkX, ChunkZ}, 30000).

request_chunk(PID) ->
    request_chunk(PID, self()).

request_chunk(PID, ReplyTo) ->
    gen_server:cast(PID, {request_chunk, ReplyTo}).

get_block(PID, BlockX, BlockY, BlockZ) ->
    gen_server:call(PID, {get_block, BlockX, BlockY, BlockZ}, 30000).

set_block(PID, BlockX, BlockY, BlockZ, BlockId) ->
    gen_server:call(PID, {set_block, BlockX, BlockY, BlockZ, BlockId}, 30000).

%% gen_server callbacks

init([{ChunkX, ChunkZ}, Opts]) when is_integer(ChunkX), is_integer(ChunkZ), is_map(Opts) ->
    AppGen = application:get_env(adamantum, chunk_generator, undefined),
    OptGen = maps:get(generator, Opts, undefined),
    {Generator, UseStaged} = case {OptGen, AppGen} of
        {Gen, _} when is_function(Gen, 2) -> {Gen, false};
        {undefined, Gen} when is_function(Gen, 2) -> {Gen, false};
        {undefined, undefined} -> {fun default_generator/2, true}
    end,
    {ok, #state{
        chunk_x = ChunkX,
        chunk_z = ChunkZ,
        generator = Generator,
        use_staged = UseStaged
    }, {continue, load_or_generate}}.

handle_continue(load_or_generate, #state{chunk_x = CX, chunk_z = CZ} = State) ->
    case world_manager:check_if_chunk_exists(CX, CZ) of
        {true, #db_chunks{chunk_column = ChunkColumn}} ->
            {noreply, State#state{status = ready, chunk = ChunkColumn}};
        {false, undefined} ->
            {noreply, start_generation(State)}
    end.

handle_call(stop, _From, State) ->
    {stop, normal, stopped, State};

handle_call(get_status, _From, State) ->
    {reply, State#state.status, State};

handle_call({get_chunk, ChunkX, ChunkZ}, _From, #state{chunk_x = CX, chunk_z = CZ} = State)
  when ChunkX =/= CX; ChunkZ =/= CZ ->
    {reply, {error, not_found}, State};

handle_call({get_chunk, _ChunkX, _ChunkZ}, From, State) ->
    handle_get_chunk(From, State);

handle_call(get_chunk, From, State) ->
    handle_get_chunk(From, State);

handle_call({get_block, BlockX, _BlockY, BlockZ}, _From, #state{chunk_x = CX, chunk_z = CZ} = State)
  when is_integer(BlockX), is_integer(BlockZ), ((BlockX bsr 4) =/= CX orelse (BlockZ bsr 4) =/= CZ) ->
    {reply, {error, not_found}, State};

handle_call({get_block, _BlockX, _BlockY, _BlockZ} = Req, From, State) ->
    handle_block_request(Req, From, State);

handle_call({set_block, BlockX, _BlockY, BlockZ, _BlockId}, _From, #state{chunk_x = CX, chunk_z = CZ} = State)
  when is_integer(BlockX), is_integer(BlockZ), ((BlockX bsr 4) =/= CX orelse (BlockZ bsr 4) =/= CZ) ->
    {reply, {error, not_found}, State};

handle_call({set_block, _BlockX, _BlockY, _BlockZ, _BlockId} = Req, From, State) ->
    handle_block_request(Req, From, State);

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast({request_chunk, ReplyTo}, #state{status = ready, chunk_x = CX, chunk_z = CZ, chunk = Chunk} = State)
  when is_pid(ReplyTo) ->
    ReplyTo ! {chunk_ready, {CX, CZ}, Chunk},
    {noreply, State};
handle_cast({request_chunk, ReplyTo}, #state{status = generating, subscribers = Subs} = State)
  when is_pid(ReplyTo) ->
    NewSubs = add_subscriber(ReplyTo, Subs),
    {noreply, State#state{subscribers = NewSubs}};
handle_cast({request_chunk, ReplyTo}, #state{status = empty, subscribers = Subs} = State)
  when is_pid(ReplyTo) ->
    State1 = start_generation(State),
    NewSubs = add_subscriber(ReplyTo, Subs),
    {noreply, State1#state{subscribers = NewSubs}};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({chunk_generated, WorkerPid, ChunkColumn},
            #state{worker_pid = WorkerPid, worker_ref = MonRef} = State) when is_reference(MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    {noreply, finish_generation(ChunkColumn, State)};

handle_info({wg_job_done, JobRef, ChunkColumn},
            #state{worker_pid = {scheduled, _SchedulerPid, JobRef}, worker_ref = MonRef} = State) when is_reference(MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    {noreply, finish_generation(ChunkColumn, State)};

handle_info({wg_stage_done, ReqRef, ChunkColumn},
            #state{worker_pid = {staged, _StagePid, ReqRef}, worker_ref = MonRef} = State) when is_reference(MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    {noreply, finish_generation(ChunkColumn, State)};

handle_info({wg_job_error, JobRef, Reason},
            #state{worker_pid = {scheduled, _SchedulerPid, JobRef}, worker_ref = MonRef} = State) when is_reference(MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    {noreply, fail_generation(Reason, State)};

handle_info({wg_stage_error, ReqRef, Reason},
            #state{worker_pid = {staged, _StagePid, ReqRef}, worker_ref = MonRef} = State) when is_reference(MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    {noreply, fail_generation(Reason, State)};

handle_info({'DOWN', MonRef, process, SchedulerPid, Reason},
            #state{worker_pid = {scheduled, SchedulerPid, _JobRef}, worker_ref = MonRef} = State) ->
    {noreply, fail_generation({scheduler_down, Reason}, State)};

handle_info({'DOWN', MonRef, process, StagePid, Reason},
            #state{worker_pid = {staged, StagePid, _ReqRef}, worker_ref = MonRef} = State) ->
    {noreply, fail_generation({stage_manager_down, Reason}, State)};

handle_info({'DOWN', MonRef, process, WorkerPid, Reason},
            #state{worker_pid = WorkerPid, worker_ref = MonRef} = State) ->
    {noreply, fail_generation(Reason, State)};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{worker_pid = WorkerPid, worker_ref = MonRef, chunk_x = CX, chunk_z = CZ} = State) ->
    case WorkerPid of
        undefined ->
            ok;
        {scheduled, SchedulerPid, JobRef} ->
            case MonRef of
                Ref when is_reference(Ref) -> erlang:demonitor(Ref, [flush]);
                undefined -> ok
            end,
            wg_scheduler:cancel(SchedulerPid, JobRef);
        {staged, _StagePid, _ReqRef} ->
            case MonRef of
                Ref when is_reference(Ref) -> erlang:demonitor(Ref, [flush]);
                undefined -> ok
            end;
        Pid when is_pid(Pid) ->
            case MonRef of
                Ref when is_reference(Ref) -> erlang:demonitor(Ref, [flush]);
                undefined -> ok
            end,
            exit(Pid, kill)
    end,
    lists:foreach(
        fun({From, _Req}) -> gen_server:reply(From, {error, stopping}) end,
        lists:reverse(State#state.waiters)
    ),
    lists:foreach(
        fun(SubPid) -> SubPid ! {chunk_error, {CX, CZ}, stopping} end,
        lists:reverse(State#state.subscribers)
    ),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% Internal helpers

start_generation(#state{chunk_x = CX, chunk_z = CZ, generator = Gen, use_staged = UseStaged} = State) ->
    StagePid = case UseStaged of
        true -> whereis(wg_stage_manager);
        false -> undefined
    end,
    case StagePid of
        SPid when is_pid(SPid) ->
            MonRef = erlang:monitor(process, SPid),
            {ok, ReqRef} = wg_stage_manager:request_chunk(SPid, {CX, CZ}, self()),
            State#state{
                status = generating,
                worker_pid = {staged, SPid, ReqRef},
                worker_ref = MonRef
            };
        _ ->
            case whereis(wg_scheduler) of
                SchedulerPid when is_pid(SchedulerPid) ->
                    MonRef = erlang:monitor(process, SchedulerPid),
                    {ok, JobRef} = wg_scheduler:submit(
                        SchedulerPid,
                        {CX, CZ},
                        fun() -> Gen(CX, CZ) end,
                        #{owner => self(), lease => single}
                    ),
                    State#state{
                        status = generating,
                        worker_pid = {scheduled, SchedulerPid, JobRef},
                        worker_ref = MonRef
                    };
                _ ->
                    Self = self(),
                    {WorkerPid, MonRef} = spawn_monitor(fun() ->
                        ChunkColumn = Gen(CX, CZ),
                        Self ! {chunk_generated, self(), ChunkColumn}
                    end),
                    State#state{
                        status = generating,
                        worker_pid = WorkerPid,
                        worker_ref = MonRef
                    }
            end
    end.

finish_generation(ChunkColumn, #state{chunk_x = CX, chunk_z = CZ} = State) ->
    try world_manager:save_chunk({CX, CZ}, ChunkColumn) catch _:_ -> ok end,
    Waiters = lists:reverse(State#state.waiters),
    Subscribers = lists:reverse(State#state.subscribers),
    State1 = State#state{
        status = ready,
        chunk = ChunkColumn,
        worker_pid = undefined,
        worker_ref = undefined,
        waiters = [],
        subscribers = []
    },
    FinalState = lists:foldl(
        fun({From, Req}, AccState) ->
            {Reply, NextState} = apply_waiter_op(Req, AccState),
            gen_server:reply(From, Reply),
            NextState
        end,
        State1,
        Waiters
    ),
    FinalChunk = FinalState#state.chunk,
    lists:foreach(
        fun(SubPid) -> SubPid ! {chunk_ready, {CX, CZ}, FinalChunk} end,
        Subscribers
    ),
    FinalState.

fail_generation(Reason, #state{chunk_x = CX, chunk_z = CZ} = State) ->
    Waiters = lists:reverse(State#state.waiters),
    Subscribers = lists:reverse(State#state.subscribers),
    lists:foreach(
        fun({From, _Req}) -> gen_server:reply(From, {error, {generation_failed, Reason}}) end,
        Waiters
    ),
    lists:foreach(
        fun(SubPid) -> SubPid ! {chunk_error, {CX, CZ}, Reason} end,
        Subscribers
    ),
    State#state{
        status = empty,
        worker_pid = undefined,
        worker_ref = undefined,
        waiters = [],
        subscribers = []
    }.

handle_get_chunk(_From, #state{status = ready, chunk = Chunk} = State) ->
    {reply, {ok, Chunk}, State};
handle_get_chunk(From, #state{status = generating, waiters = Waiters} = State) ->
    {noreply, State#state{waiters = [{From, get_chunk} | Waiters]}};
handle_get_chunk(From, #state{status = empty, waiters = Waiters} = State) ->
    State1 = start_generation(State),
    {noreply, State1#state{waiters = [{From, get_chunk} | Waiters]}}.

handle_block_request(Req, _From, #state{status = ready} = State) ->
    {Reply, NewState} = apply_block_op(Req, State),
    {reply, Reply, NewState};
handle_block_request(Req, From, #state{status = generating, waiters = Waiters} = State) ->
    {noreply, State#state{waiters = [{From, Req} | Waiters]}};
handle_block_request(Req, From, #state{status = empty, waiters = Waiters} = State) ->
    State1 = start_generation(State),
    {noreply, State1#state{waiters = [{From, Req} | Waiters]}}.

apply_waiter_op(get_chunk, #state{chunk = Chunk} = State) ->
    {{ok, Chunk}, State};
apply_waiter_op(Req, State) ->
    apply_block_op(Req, State).

apply_block_op({get_block, BlockX, BlockY, BlockZ}, #state{chunk = #chunk_records:chunk_column{} = ChunkColumn} = State)
  when is_integer(BlockX), is_integer(BlockY), is_integer(BlockZ) ->
    LocalX = BlockX band 15,
    LocalY = BlockY band 15,
    LocalZ = BlockZ band 15,
    Section = chunk:get_chunk_from_chunk_column(ChunkColumn, BlockY),
    BlockId = chunk:get_block_at_index(Section, LocalX, LocalY, LocalZ),
    {{ok, BlockId}, State};
apply_block_op({set_block, BlockX, BlockY, BlockZ, BlockId}, #state{chunk = #chunk_records:chunk_column{} = ChunkColumn} = State)
  when is_integer(BlockX), is_integer(BlockY), is_integer(BlockZ) ->
    LocalX = BlockX band 15,
    LocalY = BlockY band 15,
    LocalZ = BlockZ band 15,
    Section = chunk:get_chunk_from_chunk_column(ChunkColumn, BlockY),
    NewSection = chunk:set_block_at_index(LocalX, LocalY, LocalZ, BlockId, Section),
    NewChunkColumn = chunk:insert_chunk_into_chunk_column(ChunkColumn, BlockY, NewSection),
    {{ok, BlockId}, State#state{chunk = NewChunkColumn}}.

add_subscriber(Pid, Subs) ->
    case lists:member(Pid, Subs) of
        true -> Subs;
        false -> [Pid | Subs]
    end.

default_generator(X, Z) ->
    wg_config:ensure_initialized(),
    wg_pipeline:generate_chunk(X, Z).
