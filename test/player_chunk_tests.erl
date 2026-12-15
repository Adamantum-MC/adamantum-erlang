-module(player_chunk_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

player_chunk_management_test_() ->
    {setup,
     fun setup/0,
     fun cleanup/1,
     fun(_SetupData) ->
         {timeout, 30,
          [
           {"Get surrounding chunk managers", fun test_get_chunk_managers/0},
           {"Get specific chunk manager", fun test_get_chunk_manager/0},
           {"Query chunk column", fun test_query_chunk/0},
           {"Get and set block state", fun test_get_and_set_block/0}
          ]}
     end}.

setup() ->
    wg_config:ensure_initialized(),
    application:start(mnesia),
    world_manager:setup(),
    world_manager:clear_chunk_table(),
    {ok, SupPid} = chunk_sup:start_link(),
    {ok, WorldPid} = world_manager:start_link(),
    {SupPid, WorldPid}.

cleanup({_SupPid, _WorldPid}) ->
    try world_manager:stop() catch _:_ -> ok end,
    try gen_server:stop(chunk_sup) catch _:_ -> ok end,
    application:stop(mnesia).

test_get_chunk_managers() ->
    %% Player at global block position (0, 0)
    Managers = player:get_surrounding_chunk_managers(0, 0),
    ?assertEqual(9, length(Managers)),
    ?assertEqual(9, length(lists:usort(Managers))),
    lists:foreach(fun(Pid) -> ?assert(is_pid(Pid) andalso is_process_alive(Pid)) end, Managers).

test_query_chunk() ->
    [ManagerPid | _] = player:get_surrounding_chunk_managers(0, 0),
    %% The first manager in the 3x3 surrounding list around (0, 0) is chunk (-1, -1)
    {ok, ChunkColumn} = player:query_chunk(ManagerPid, -1, -1),
    ?assertMatch(#chunk_records:chunk_column{}, ChunkColumn),
    ?assertEqual({ok, ChunkColumn}, chunk_manager:get_chunk(ManagerPid)),
    ?assertEqual({error, not_found}, player:query_chunk(ManagerPid, 0, 0)).

test_get_and_set_block() ->
    [ManagerPid | _] = player:get_surrounding_chunk_managers(0, 0),
    %% Block (-16, 64, -16) is owned by chunk (-1, -1)
    BlockX = -16,
    BlockY = 64,
    BlockZ = -16,

    %% Query block before modification
    {ok, _InitialBlock} = player:query_block(ManagerPid, BlockX, BlockY, BlockZ),
    {ok, InitialAdjacent} = player:query_block(ManagerPid, BlockX, 64, -15),

    %% Modify block to Stone (ID = 1)
    StoneId = 1,
    {ok, StoneId} = player:modify_block(ManagerPid, BlockX, BlockY, BlockZ, StoneId),

    %% Query block after modification to verify update
    {ok, UpdatedBlock} = player:query_block(ManagerPid, BlockX, BlockY, BlockZ),
    ?assertEqual(StoneId, UpdatedBlock),

    %% Verify adjacent block at (-16, 64, -15) remains unchanged
    {ok, AdjacentBlock} = player:query_block(ManagerPid, BlockX, 64, -15),
    ?assertEqual(InitialAdjacent, AdjacentBlock),

    %% Out-of-bounds block returns not_found
    ?assertEqual({error, not_found}, player:query_block(ManagerPid, 0, 64, 0)).

test_get_chunk_manager() ->
    Pid1 = world_manager:get_chunk_manager(0, 0),
    ?assert(is_pid(Pid1) andalso is_process_alive(Pid1)),
    %% Same chunk returns same manager
    ?assertEqual(Pid1, world_manager:get_chunk_manager(0, 0)),
    %% Different chunks return different chunk managers (1 chunk per process)
    Pid2 = world_manager:get_chunk_manager(15, 15),
    ?assert(is_pid(Pid2) andalso is_process_alive(Pid2)),
    ?assertNotEqual(Pid1, Pid2),
    Pid3 = world_manager:get_chunk_manager(1, 0),
    ?assert(is_pid(Pid3) andalso is_process_alive(Pid3)),
    ?assertNotEqual(Pid1, Pid3).
