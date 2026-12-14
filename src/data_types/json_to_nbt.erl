-module(json_to_nbt).
-moduledoc """
Convert decoded JSON terms into `nbtea` NBT tag trees.

Used by `registry_loader` to convert `registry/*.json` definitions into
`[nbt:nbt_tag()]` values suitable for `minecraft:registry_data` packets.
""".

-export([json_to_nbt/1]).

-define(INT32_MIN, -2147483648).
-define(INT32_MAX, 2147483647).

-doc """
Convert a decoded JSON map into an `nbtea` root compound tag list
`[{tag_compound, "", Fields}]`.
""".
-spec json_to_nbt(map()) -> [nbt:nbt_tag()].
json_to_nbt(Map) when is_map(Map) ->
    [{tag_compound, "", map_to_fields(Map)}].

%%====================================================================
%% Internal Helpers
%%====================================================================

-spec map_to_fields(map()) -> [nbt:nbt_tag()].
map_to_fields(Map) ->
    maps:fold(
        fun(Key, Val, Acc) ->
            KeyStr = key_to_string(Key),
            case encode_field(KeyStr, Val) of
                none -> Acc;
                {ok, Tag} -> [Tag | Acc]
            end
        end,
        [],
        Map
    ).

-spec key_to_string(binary() | atom() | string()) -> string().
key_to_string(Key) when is_binary(Key) ->
    binary_to_list(Key);
key_to_string(Key) when is_atom(Key) ->
    atom_to_list(Key);
key_to_string(Key) when is_list(Key) ->
    Key.

-spec encode_field(string(), term()) -> none | {ok, nbt:nbt_tag()}.
encode_field(_Name, null) ->
    none;
encode_field(_Name, undefined) ->
    none;
encode_field(Name, true) ->
    {ok, {tag_byte, Name, 1}};
encode_field(Name, false) ->
    {ok, {tag_byte, Name, 0}};
encode_field(Name, Val) when is_integer(Val), Val >= ?INT32_MIN, Val =< ?INT32_MAX ->
    {ok, {tag_int, Name, Val}};
encode_field(Name, Val) when is_integer(Val) ->
    {ok, {tag_long, Name, Val}};
encode_field(Name, Val) when is_float(Val) ->
    {ok, {tag_double, Name, Val}};
encode_field(Name, Val) when is_binary(Val) ->
    {ok, {tag_string, Name, binary_to_list(Val)}};
encode_field(Name, Val) when is_map(Val) ->
    {ok, {tag_compound, Name, map_to_fields(Val)}};
encode_field(Name, Val) when is_list(Val) ->
    {ok, {tag_list, Name, list_to_items(Val)}}.

-spec list_to_items([term()]) -> [nbt:unnamed_tag()].
list_to_items([]) ->
    [];
list_to_items(Items) ->
    Converted = lists:filtermap(fun encode_unnamed/1, Items),
    normalize_list(Converted).

-spec encode_unnamed(term()) -> false | {true, nbt:unnamed_tag()}.
encode_unnamed(null) ->
    false;
encode_unnamed(undefined) ->
    false;
encode_unnamed(true) ->
    {true, {tag_byte, 1}};
encode_unnamed(false) ->
    {true, {tag_byte, 0}};
encode_unnamed(Val) when is_integer(Val), Val >= ?INT32_MIN, Val =< ?INT32_MAX ->
    {true, {tag_int, Val}};
encode_unnamed(Val) when is_integer(Val) ->
    {true, {tag_long, Val}};
encode_unnamed(Val) when is_float(Val) ->
    {true, {tag_double, Val}};
encode_unnamed(Val) when is_binary(Val) ->
    {true, {tag_string, binary_to_list(Val)}};
encode_unnamed(Val) when is_map(Val) ->
    {true, {tag_compound, map_to_fields(Val)}};
encode_unnamed(Val) when is_list(Val) ->
    {true, {tag_list, list_to_items(Val)}}.

-spec normalize_list([nbt:unnamed_tag()]) -> [nbt:unnamed_tag()].
normalize_list([]) ->
    [];
normalize_list([First | Rest] = Items) ->
    FirstType = element(1, First),
    AllSame = lists:all(fun(Item) -> element(1, Item) =:= FirstType end, Rest),
    case AllSame of
        true ->
            Items;
        false ->
            AllNumeric = lists:all(
                fun(Item) ->
                    T = element(1, Item),
                    T =:= tag_int orelse T =:= tag_long orelse T =:= tag_double
                end,
                Items
            ),
            case AllNumeric of
                true ->
                    HasDouble = lists:any(fun(Item) -> element(1, Item) =:= tag_double end, Items),
                    case HasDouble of
                        true -> [{tag_double, float(element(2, Item))} || Item <- Items];
                        false -> [{tag_long, element(2, Item)} || Item <- Items]
                    end;
                false ->
                    [wrap_as_compound(Item) || Item <- Items]
            end
    end.

-spec wrap_as_compound(nbt:unnamed_tag()) -> {tag_compound, [nbt:nbt_tag()]}.
wrap_as_compound({tag_compound, Fields}) ->
    {tag_compound, Fields};
wrap_as_compound({tag_byte, V}) ->
    {tag_compound, [{tag_byte, "", V}]};
wrap_as_compound({tag_short, V}) ->
    {tag_compound, [{tag_short, "", V}]};
wrap_as_compound({tag_int, V}) ->
    {tag_compound, [{tag_int, "", V}]};
wrap_as_compound({tag_long, V}) ->
    {tag_compound, [{tag_long, "", V}]};
wrap_as_compound({tag_float, V}) ->
    {tag_compound, [{tag_float, "", V}]};
wrap_as_compound({tag_double, V}) ->
    {tag_compound, [{tag_double, "", V}]};
wrap_as_compound({tag_byte_array, V}) ->
    {tag_compound, [{tag_byte_array, "", V}]};
wrap_as_compound({tag_string, V}) ->
    {tag_compound, [{tag_string, "", V}]};
wrap_as_compound({tag_list, V}) ->
    {tag_compound, [{tag_list, "", V}]};
wrap_as_compound({tag_int_array, V}) ->
    {tag_compound, [{tag_int_array, "", V}]};
wrap_as_compound({tag_long_array, V}) ->
    {tag_compound, [{tag_long_array, "", V}]}.
