-module(registry_loader_tests).
-include_lib("eunit/include/eunit.hrl").

ensure_native_records_test_() ->
    app:ensure_native_records_loaded(),
    [].

json_to_nbt_and_registry_test_() ->
    [
        {"json_to_nbt converts all JSON types and round-trips through nbtea", fun test_json_to_nbt_roundtrip/0},
        {"json_to_nbt normalizes mixed numeric and heterogeneous lists", fun test_json_to_nbt_mixed_lists/0},
        {"registry_loader loads all 29 registries and encodes minecraft:registry_data", fun test_load_and_encode_all_registries/0},
        {"msg_to_record decodes status_request and ping_request", fun test_status_and_ping_msg_to_record/0}
    ].

test_json_to_nbt_roundtrip() ->
    Input = #{
        <<"asset_id">> => <<"minecraft:base">>,
        <<"translation_key">> => <<"block.minecraft.banner.base">>,
        <<"enabled">> => true,
        <<"disabled">> => false,
        <<"count">> => 42,
        <<"big">> => 5000000000,
        <<"weight">> => 1.25,
        <<"empty_list">> => [],
        <<"tags">> => [<<"a">>, <<"b">>],
        <<"nested">> => #{<<"inner">> => 7}
    },
    Nbt = json_to_nbt:json_to_nbt(Input),
    ?assertMatch([{tag_compound, "", _}], Nbt),
    Bin = nbt:encode(Nbt),
    ?assert(is_binary(Bin)),
    Decoded = nbt:decode(Bin),
    ?assertMatch([{tag_compound, "", _}], Decoded),
    [{tag_compound, "", DecodedFields}] = Decoded,
    ?assertEqual({tag_string, "asset_id", "minecraft:base"}, lists:keyfind("asset_id", 2, DecodedFields)),
    ?assertEqual({tag_byte, "enabled", 1}, lists:keyfind("enabled", 2, DecodedFields)),
    ?assertEqual({tag_byte, "disabled", 0}, lists:keyfind("disabled", 2, DecodedFields)),
    ?assertEqual({tag_int, "count", 42}, lists:keyfind("count", 2, DecodedFields)),
    ?assertEqual({tag_long, "big", 5000000000}, lists:keyfind("big", 2, DecodedFields)),
    ?assertEqual({tag_double, "weight", 1.25}, lists:keyfind("weight", 2, DecodedFields)),
    ?assertEqual({tag_list, "empty_list", []}, lists:keyfind("empty_list", 2, DecodedFields)),
    ?assertEqual({tag_list, "tags", [{tag_string, "a"}, {tag_string, "b"}]}, lists:keyfind("tags", 2, DecodedFields)).

test_json_to_nbt_mixed_lists() ->
    Input = #{
        <<"nums">> => [1, 2.5, 3],
        <<"mixed">> => [<<"hello">>, #{<<"k">> => 1}]
    },
    Nbt = json_to_nbt:json_to_nbt(Input),
    Decoded = nbt:decode(nbt:encode(Nbt)),
    [{tag_compound, "", Fields}] = Decoded,
    ?assertEqual(
        {tag_list, "nums", [{tag_double, 1.0}, {tag_double, 2.5}, {tag_double, 3.0}]},
        lists:keyfind("nums", 2, Fields)
    ),
    ?assertEqual(
        {tag_list, "mixed", [
            {tag_compound, [{tag_string, "", "hello"}]},
            {tag_compound, [{tag_int, "k", 1}]}
        ]},
        lists:keyfind("mixed", 2, Fields)
    ).

test_load_and_encode_all_registries() ->
    Registries = registry_loader:load_all_registries(),
    ?assertEqual(29, length(Registries)),
    TotalEntries = lists:sum([length(Entries) || {_RegId, Entries} <- Registries]),
    ?assertEqual(397, TotalEntries),
    lists:foreach(
        fun({RegId, Entries}) ->
            ?assert(length(Entries) > 0),
            Encoded = encode:encode_message({'minecraft:registry_data', [RegId, Entries]}, 'minecraft:registry_data', 4),
            ?assert(is_binary(Encoded)),
            ?assert(byte_size(Encoded) > 0)
        end,
        Registries
    ).

test_status_and_ping_msg_to_record() ->
    ?assertEqual(
        #packet_records:'minecraft:status_request'{},
        msg_to_record:msg_to_record({'minecraft:status_request', []})
    ),
    ?assertEqual(
        #packet_records:'minecraft:ping_request'{timestamp = 12345},
        msg_to_record:msg_to_record({'minecraft:ping_request', [#packet_records:long{long = 12345}]})
    ).
