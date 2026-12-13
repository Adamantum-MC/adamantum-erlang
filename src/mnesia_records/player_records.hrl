%% First field is the mnesia key (player UUID binary).
-record(db_player, {
    uuid :: binary(),
    inventory :: #player_records:inventories{},
    position :: #player_records:player_position{}
}).
