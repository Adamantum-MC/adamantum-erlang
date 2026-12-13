%%%-------------------------------------------------------------------
%% @doc mylib top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(sup).

-behaviour(supervisor).

-export([start_link/0]).

-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

%% sup_flags() = #{strategy => strategy(),         % optional
%%                 intensity => non_neg_integer(), % optional
%%                 period => pos_integer()}        % optional
%% child_spec() = #{id => child_id(),       % mandatory
%%                  start => mfargs(),      % mandatory
%%                  restart => restart(),   % optional
%%                  shutdown => shutdown(), % optional
%%                  type => worker(),       % optional
%%                  modules => modules()}   % optional
init([]) ->
    {ok, {{one_for_all, 0, 1}, [
        {pg,
            {pg, start_link, [minecraft_players]},
            permanent, 5000, worker, [pg]},
        {wg_config_init,
            {wg_config, start_link, []},
            transient, 5000, worker, [wg_config]},
        {chunk_sup,
            {chunk_sup, start_link, []},
            permanent, infinity, supervisor, [chunk_sup]},
        {world_manager,
            {world_manager, start_link, []},
            permanent, 5000, worker, [world_manager]},
        {wg_scheduler,
            {wg_scheduler, start_link, []},
            permanent, 5000, worker, [wg_scheduler]},
        {listen,
            {listen, start_link, [listen, {25565}]},
            permanent, brutal_kill, worker, [listen]}
    ]}}.

%% internal functions
