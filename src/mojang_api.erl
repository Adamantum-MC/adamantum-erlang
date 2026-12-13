-module(mojang_api).
-export([get_profile/1,
        get_player_uuid/1]).

get_profile(UUID) ->

    Request = string:concat("https://sessionserver.mojang.com/session/minecraft/profile/", UUID),

    case httpc:request(get, {Request, []}, [], []) of   
        {error, Reason} -> 
            io:format("Error: ~p~n", [Reason]),
            {error, Reason};


        {ok, {{_Version, 200, _ReasonPhrase}, _Headers, Body}} ->
            BodyBin = if is_binary(Body) -> Body; is_list(Body) -> list_to_binary(Body) end,
            Json = case json:decode(BodyBin) of
                M when is_map(M) -> M
            end,
            [Properties] = maps:get(<<"properties">>, Json),
            case Properties of
                PropMap when is_map(PropMap) ->
                    Name = maps:get(<<"name">>, PropMap),
                    Value = maps:get(<<"value">>, PropMap),
                    {Name, Value}
            end
    end.

get_player_uuid(Username) ->
    Request = string:concat("https://api.mojang.com/users/profiles/minecraft/", Username),
    case httpc:request(get, {Request, []}, [], []) of   
        {error, _Reason} -> 
            error;
        {ok, {{_Version, 200, _ReasonPhrase}, _Headers, Body}} ->
            BodyBin = if is_binary(Body) -> Body; is_list(Body) -> list_to_binary(Body) end,
            Json = case json:decode(BodyBin) of
                M when is_map(M) -> M
            end,
            maps:get(<<"id">>, Json)
    end.