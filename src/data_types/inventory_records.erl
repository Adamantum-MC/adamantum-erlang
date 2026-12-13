-module(inventory_records).
-export_record([
    player_inventory,
    grid_inventory,
    dispenser_inventory,
    crafter_inventory,
    furnace_inventory,
    brewing_stand_inventory,
    hopper_inventory,
    crafting_inventory,
    anvil_inventory,
    beacon_inventory,
    enchantment_inventory,
    grindstone_inventory,
    lectern_inventory,
    loom_inventory,
    merchant_inventory,
    smithing_inventory,
    cartography_inventory,
    stonecutter_inventory,
    horse_inventory,
    llama_inventory
]).

%% inventory records
-record #player_inventory{
    crafting_output:: #packet_records:slot{},       % ephemeral result
    crafting_input :: array:array(), % size 4 (2x2, index 1+x+2*y in window)
    armor          :: array:array(), % size 4 (head, chest, legs, feet)
    main           :: array:array(), % size 27
    hotbar         :: array:array(), % size 9
    offhand        :: #packet_records:slot{}
}.

%% generic_9x1 .. generic_9x6, chest, barrel, ender chest, large chest, shulker_box.
%% rows*9 slots; large chest is two of these (or rows = 6).
-record #grid_inventory{
    rows  :: 1..6,
    slots :: array:array()  % size = rows * 9
}.

%% dispenser, dropper — generic_3x3 contents (x + 3*y).
-record #dispenser_inventory{
    slots :: array:array()  % size 9
}.

%% crafter_3x3 — 3x3 input, per-slot disabled flags, result.
-record #crafter_inventory{
    slots    :: array:array(), % size 9 input
    disabled :: array:array(), % size 9 booleans
    result   :: #packet_records:slot{}        % ephemeral / output
}.

%% furnace, blast_furnace, smoker.
-record #furnace_inventory{
    ingredient :: #packet_records:slot{},
    fuel       :: #packet_records:slot{},
    output     :: #packet_records:slot{}
}.

%% brewing_stand.
-record #brewing_stand_inventory{
    bottles    :: array:array(), % size 3
    ingredient :: #packet_records:slot{},
    fuel       :: #packet_records:slot{}        % blaze powder
}.

%% hopper, minecart with hopper.
-record #hopper_inventory{
    slots :: array:array()  % size 5
}.

%% crafting table (3x3); distinct from player 2x2 crafting.
-record #crafting_inventory{
    output :: #packet_records:slot{},
    input  :: array:array()  % size 9 (1+x+3*y in window after output)
}.

%% anvil.
-record #anvil_inventory{
    first  :: #packet_records:slot{},
    second :: #packet_records:slot{},
    result :: #packet_records:slot{}  % ephemeral
}.

%% beacon.
-record #beacon_inventory{
    payment :: #packet_records:slot{}
}.

%% enchantment table.
-record #enchantment_inventory{
    item  :: #packet_records:slot{},
    lapis :: #packet_records:slot{}
}.

%% grindstone.
-record #grindstone_inventory{
    first  :: #packet_records:slot{},
    second :: #packet_records:slot{},
    result :: #packet_records:slot{}  % ephemeral
}.

%% lectern (player inventory not shown in this window).
-record #lectern_inventory{
    book :: #packet_records:slot{}
}.

%% loom.
-record #loom_inventory{
    banner  :: #packet_records:slot{},
    dye     :: #packet_records:slot{},
    pattern :: #packet_records:slot{},
    result  :: #packet_records:slot{}  % ephemeral
}.

%% merchant (villager / wandering trader).
-record #merchant_inventory{
    input1 :: #packet_records:slot{},
    input2 :: #packet_records:slot{},
    result :: #packet_records:slot{}  % ephemeral
}.

%% smithing table.
-record #smithing_inventory{
    template   :: #packet_records:slot{},
    base       :: #packet_records:slot{},
    additional :: #packet_records:slot{},
    result     :: #packet_records:slot{}  % ephemeral
}.

%% cartography table.
-record #cartography_inventory{
    map    :: #packet_records:slot{},
    paper  :: #packet_records:slot{},
    output :: #packet_records:slot{}  % ephemeral
}.

%% stonecutter.
-record #stonecutter_inventory{
    input  :: #packet_records:slot{},
    result :: #packet_records:slot{}  % ephemeral
}.

%% horse, skeleton/zombie horse, camel — saddle + armor; no chest.
%% donkey / mule — same plus optional chest (up to 15 slots when chested).
-record #horse_inventory{
    saddle :: #packet_records:slot{},
    armor  :: #packet_records:slot{},
    chest  :: undefined | array:array()  % undefined if unchested; size 15 when chested
}.

%% llama / trader llama — carpet + strength-scaled chest (3 * strength, max 15).
-record #llama_inventory{
    saddle   :: #packet_records:slot{},  % present in protocol layout but unused
    carpet   :: #packet_records:slot{},
    strength :: 1..5,
    chest    :: array:array()  % size = 3 * strength
}.
