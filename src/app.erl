%%%-------------------------------------------------------------------
%% @doc mylib public API
%% @end
%%%-------------------------------------------------------------------

-module(app).

-behaviour(application).

-export([start/2, stop/1, setup/0, ensure_native_records_loaded/0]).

ensure_native_records_loaded() ->
    code:ensure_modules_loaded([
        player_records,
        chunk_records,
        component_records,
        inventory_records,
        packet_records,
        worldgen_records
    ]).

start(_StartType, _StartArgs) ->
    ensure_native_records_loaded(),
    application:start(ecli),
    ssl:start(),
    mnesia:start(),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    player_manager:setup(),
%%    player_manager:clear_player_table(),
    sup:start_link().

stop(_State) ->
    ok.

%% internal functions

setup() ->
    mnesia:stop(),
    mnesia:delete_schema([node()]),
    mnesia:create_schema([node()]).
