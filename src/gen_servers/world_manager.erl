-module(world_manager).
-behaviour(gen_server).
-include("src/mnesia_records/world_records.hrl").

%% API
-export([stop/0, start_link/0, start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([
    setup/0,
    clear_chunk_table/0,
    check_if_chunk_exists/2,
    save_chunk/2,
    get_chunk_managers/2,
    get_chunk_manager/2,
    request_chunk/3,
    unload_chunk/2,
    loaded_chunk_count/0
]).

-define(SERVER, ?MODULE).
-define(CHUNK_TABLE, world_chunks).

-record #state{
    db_id = db_chunks,
    monitors = #{} :: #{reference() => {{integer(), integer()}, pid()}},
    chunk_opts = #{} :: map()
}.


%% API


check_if_chunk_exists(X, Z) ->
    try mnesia:dirty_read({db_chunks, {X, Z}}) of
        [] -> {false, undefined};
        [Chunk] -> {true, Chunk}
    catch
        exit:{aborted, _} -> {false, undefined}
    end.

save_chunk({X, Z}, ChunkColumn) ->
    mnesia:dirty_write(#db_chunks{coordinates = {X, Z}, chunk_column = ChunkColumn}).

get_chunk_managers(X, Z) ->
    gen_server:call(?SERVER, {get_chunk_managers, X, Z}, 30000).

get_chunk_manager(ChunkX, ChunkZ) ->
    Key = {ChunkX, ChunkZ},
    case ets:lookup(?CHUNK_TABLE, Key) of
        [{Key, Pid}] when is_pid(Pid) ->
            case is_process_alive(Pid) of
                true -> Pid;
                false -> gen_server:call(?SERVER, {ensure_chunk_manager, ChunkX, ChunkZ}, 30000)
            end;
        _ ->
            gen_server:call(?SERVER, {ensure_chunk_manager, ChunkX, ChunkZ}, 30000)
    end.

request_chunk(ChunkX, ChunkZ, ReplyTo) ->
    Pid = get_chunk_manager(ChunkX, ChunkZ),
    chunk_manager:request_chunk(Pid, ReplyTo).

unload_chunk(ChunkX, ChunkZ) ->
    gen_server:call(?SERVER, {unload_chunk, ChunkX, ChunkZ}, 30000).

loaded_chunk_count() ->
    case ets:info(?CHUNK_TABLE, size) of
        undefined -> 0;
        Size -> Size
    end.

stop() ->
    gen_server:stop(?SERVER).

start_link() ->
    start_link(#{}).

start_link(Opts) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [Opts], []).


%% gen_server callbacks


init([Opts]) when is_map(Opts) ->
    ets:new(?CHUNK_TABLE, [named_table, set, protected, {read_concurrency, true}]),
    ChunkOpts = case maps:get(chunk_opts, Opts, #{}) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    {ok, #state{chunk_opts = ChunkOpts}}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

handle_call(stop, _From, State) ->
    {stop, normal, stopped, State};

handle_call({ensure_chunk_manager, ChunkX, ChunkZ}, _From, State)
  when is_integer(ChunkX), is_integer(ChunkZ) ->
    {Pid, NewState} = ensure_chunk_loaded({ChunkX, ChunkZ}, State),
    {reply, Pid, NewState};

handle_call({get_chunk_managers, X, Z}, _From, State)
  when is_integer(X), is_integer(Z) ->
    {CenterCX, CenterCZ} = global_xz_to_chunk_xz(X, Z),
    Keys = [
        {CX, CZ}
        || CX <- lists:seq(CenterCX - 1, CenterCX + 1),
           CZ <- lists:seq(CenterCZ - 1, CenterCZ + 1)
    ],
    {Pids, NewState} = lists:foldl(
        fun(Key, {AccPids, AccState}) ->
            {Pid, NextState} = ensure_chunk_loaded(Key, AccState),
            {[Pid | AccPids], NextState}
        end,
        {[], State},
        Keys
    ),
    {reply, lists:reverse(Pids), NewState};

handle_call({unload_chunk, ChunkX, ChunkZ}, _From, State) ->
    Key = {ChunkX, ChunkZ},
    case ets:lookup(?CHUNK_TABLE, Key) of
        [{Key, Pid}] when is_pid(Pid) ->
            ets:delete_object(?CHUNK_TABLE, {Key, Pid}),
            try chunk_manager:stop(Pid) catch _:_ -> ok end,
            {reply, ok, State};
        _ ->
            {reply, ok, State}
    end;

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', MonRef, process, Pid, _Reason}, State)
  when is_reference(MonRef), is_pid(Pid) ->
    case maps:find(MonRef, State#state.monitors) of
        {ok, {Key, Pid}} ->
            ets:delete_object(?CHUNK_TABLE, {Key, Pid}),
            {noreply, State#state{monitors = maps:remove(MonRef, State#state.monitors)}};
        error ->
            {noreply, State}
    end;

handle_info(_Info, State) ->
    {noreply, State}.


%% Mnesia setup


setup() ->
    case mnesia:create_table(db_chunks,
                        [{attributes, record_info(fields, db_chunks)},
                         {type, set}, {disc_copies, [node()]}]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, db_chunks}} -> ok;
        {aborted, _Reason} ->
            mnesia:create_table(db_chunks,
                        [{attributes, record_info(fields, db_chunks)},
                         {type, set}, {ram_copies, [node()]}])
    end,
    mnesia:wait_for_tables([db_chunks], 5000).

clear_chunk_table() ->
    mnesia:clear_table(db_chunks).


%% Internal helpers


ensure_chunk_loaded(Key = {ChunkX, ChunkZ}, State) ->
    case ets:lookup(?CHUNK_TABLE, Key) of
        [{Key, Pid}] when is_pid(Pid) ->
            case is_process_alive(Pid) of
                true ->
                    {Pid, State};
                false ->
                    ets:delete_object(?CHUNK_TABLE, {Key, Pid}),
                    start_and_track_chunk(Key, ChunkX, ChunkZ, State)
            end;
        _ ->
            start_and_track_chunk(Key, ChunkX, ChunkZ, State)
    end.

start_and_track_chunk(Key, ChunkX, ChunkZ, State) ->
    {ok, NewPid} = case chunk_sup:start_chunk(ChunkX, ChunkZ, State#state.chunk_opts) of
        {ok, P} when is_pid(P) -> {ok, P}
    end,
    MonRef = erlang:monitor(process, NewPid),
    ets:insert(?CHUNK_TABLE, {Key, NewPid}),
    {NewPid, State#state{monitors = maps:put(MonRef, {Key, NewPid}, State#state.monitors)}}.

global_xz_to_chunk_xz(X, Z) ->
    ChunkX = X bsr 4,
    ChunkZ = Z bsr 4,
    {ChunkX, ChunkZ}.
