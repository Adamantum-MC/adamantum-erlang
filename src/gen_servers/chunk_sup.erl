-module(chunk_sup).
-behaviour(supervisor).

-export([start_link/0, start_chunk/2, start_chunk/3]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_chunk(ChunkX, ChunkZ) ->
    start_chunk(ChunkX, ChunkZ, #{}).

start_chunk(ChunkX, ChunkZ, Opts) ->
    supervisor:start_child(?MODULE, [{ChunkX, ChunkZ}, Opts]).

init([]) ->
    SupFlags = #{strategy => simple_one_for_one, intensity => 10, period => 5},
    ChildSpec = #{
        id => chunk_manager,
        start => {chunk_manager, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [chunk_manager]
    },
    {ok, {SupFlags, [ChildSpec]}}.
