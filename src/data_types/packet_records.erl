-module(packet_records).
-export_type([
    ubyte/0,
    short/0,
    ushort/0,
    int/0,
    long/0,
    double/0,
    uuid/0,
    local_identifier/0,
    text_component/0,
    varint/0,
    varlong/0,
    optional/1,
    nbt/0,
    bitset/0,
    array/1,
    byte_array/0,
    properties/3,
    enum/1,
    game_profile/0,
    profile/0,
    type/0,
    prefixed_array/1
]).
-export_record([
    bool,
    byte,
    ubyte,
    short,
    ushort,
    int,
    long,
    float,
    double,
    string,
    text_component,
    json_text_component,
    identifier,
    varint,
    varlong,
    entity_metadata,
    slot,
    hashed_slot,
    nbt,
    position,
    angle,
    uuid,
    bitset,
    fixed_bitset,
    optional,
    prefixed_optional,
    array,
    prefixed_array,
    enum,
    byte_array,
    id_or_x,
    id_set,
    sound_event,
    teleport_flags,
    light_data,
    either_x_or_y,
    game_profile,
    resolvable_profile,
    debug_subscription_event,
    lp_vec3,
    empty,
    any_fuel,
    with_any_potion,
    only_with_component,
    item,
    item_stack,
    tag,
    dyed,
    smithing_trim,
    with_remainder,
    composite,
    crafting_shapeless,
    crafting_shaped,
    furnace,
    stonecutter,
    smithing,
    dedicated_server_tick_time,
    bee,
    villager_brain,
    breeze,
    goal_selector,
    entity_path,
    entity_block_intersection,
    bee_hive,
    poi,
    redstone_wire_orientation,
    village_section,
    raid,
    structure,
    game_event_listener,
    neighbor_update,
    game_event,
    debug_path_node,
    debug_structure_info,
    debug_structure_piece,
    seen_advancements,
    boss_bar,
    node,
    delete_chat,
    chat_type,
    player_info_update,
    player_info_entry,
    set_equipment,
    set_objective,
    set_player_team,
    waypoint_data,
    stop_sound,
    set_score,
    update_advancements,
    advancement,
    advancement_display,
    advancement_progress,
    'minecraft:intention',
    'minecraft:status_response',
    'minecraft:pong_response',
    'minecraft:status_request',
    'minecraft:ping_request',
    'minecraft:hello_serverbound',
    'minecraft:key',
    'minecraft:login_acknowledged',
    'minecraft:cookie_response',
    'minecraft:custom_payload',
    'minecraft:client_information',
    'minecraft:disconnect_login',
    'minecraft:hello_clientbound',
    'minecraft:login_finished',
    'minecraft:login_compression',
    'minecraft:custom_query',
    'minecraft:registry_data',
    'minecraft:finish_configuration',
    'minecraft:select_known_packs',
    'minecraft:update_tags',
    'minecraft:login',
    'minecraft:game_event',
    'minecraft:player_info_update',
    'minecraft:player_position',
    'minecraft:accept_teleportation',
    'minecraft:move_player_pos',
    'minecraft:move_player_pos_rot',
    'minecraft:move_player_rot',
    'minecraft:move_player_status_only',
    'minecraft:client_tick_end',
    'minecraft:set_chunk_cache_center',
    'minecraft:forget_level_chunk',
    'minecraft:player_loaded',
    'minecraft:move_entity_pos_rot',
    'minecraft:move_entity_pos',
    'minecraft:move_entity_rot',
    'minecraft:add_entity',
    'minecraft:remove_entities',
    'minecraft:rotate_head',
    'minecraft:player_input',
    'minecraft:teleport_entity',
    'minecraft:container_set_content',
    'minecraft:container_close',
    'minecraft:container_click',
    'minecraft:container_set_slot',
    'minecraft:set_cursor_item',
    'minecraft:set_creative_mode_slot',
    'minecraft:player_action',
    'minecraft:block_changed_ack',
    'minecraft:block_update',
    'minecraft:block_destruction'
]).

-type ubyte() :: integer().
-type short() :: integer().
-type ushort() :: integer().
-type int() :: integer().
-type long() :: integer().
-type double() :: number().


-type uuid() :: bitstring().
-type local_identifier() :: string().
-type text_component() :: map().
-type varint() :: integer().
-type varlong() :: integer().
-type optional(V) :: V | undefined.
-type nbt() :: [nbt:nbt_tag()].
-type bitset() :: integer().
-type array(V) :: list(V).
-type byte_array() :: binary().
-type properties(A,B,C) :: list({A, B, C}).
-type enum(T) :: T.
-type game_profile() :: {uuid(), string(), properties(string(), string(), optional(string()))}.
-type profile() :: {optional(string()), optional(uuid()), properties(string(), string(), optional(string()))}.
-type type() :: atom().
-type prefixed_array(V) :: list(V).

-record #bool{
	       bool:: boolean()
	      }.
-record #byte{
	       byte:: integer()
	      }.
-record #ubyte{
		ubyte:: integer()
	       }.
-record #short{
		short:: integer()
	       }.
-record #ushort{
		 ushort:: integer()
		}.
-record #int{
	      int:: integer()
	     }.
-record #long{
	       long:: integer()
	      }.
-record #float{
		float:: number()
	       }.
-record #double{
		 double:: number()
		}.
-record #string{
		 string:: string()
		}.
-record #text_component{
			 component_map:: text_component()
			}.
-record #json_text_component{
			      json_component_map:: text_component() | json:decode_value()
			     }.
-record #identifier{
		     identifier:: local_identifier()
		    }.
-record #varint{
		 varint :: varint()
		}.
-record #varlong{
		  varlong:: varlong()
		 }.
-record #entity_metadata{}. %todo
-record #slot{
	       item_count:: varint()
	      , itemID = undefined :: optional(varint())
	      , components_to_add = [] :: list()
	      , components_to_remove = [] :: list()
	      }.
-record #hashed_slot{
		      item_count:: varint()
		     , itemID = undefined :: optional(varint())
		     , components_to_add = [] :: list()
		     , components_to_remove = [] :: list()
		     }.
-record #nbt{
	      nbt:: nbt()
	     }.
-record #position{
		   x :: integer()
		  , y :: integer()
		  , z :: integer()
		  }.
-record #angle{
		angle:: number()
	       }.
-record #uuid{
	       uuid:: uuid()
	      }.
-record #bitset{
		 bitset:: bitset()
		}.
-record #fixed_bitset{
		       fixed_bitset:: bitset()
		      }.
-record #optional{
		   some:: atom()
		  , optional:: optional(any())
		  }.
-record #prefixed_optional{
			    some:: atom()
			   , prefixed_optional:: optional(any())
			   }.
-record #array{
		array:: array(any())
	       }.
-record #prefixed_array{
			 prefixed_array:: array(any())
			}.
-record #enum{
	       enum:: enum(any())
	      }.
-record #byte_array{
		     byte_array:: byte_array()
		    }.
-record #id_or_x{
		  id_or_x :: any()
		 }.
-record #id_set{
		 id_set:: string() | array(varint())
		}.
-record #sound_event{
		      sound_name:: local_identifier()
		     , has_fixed_value:: boolean()
		     , fixed_range:: optional(number())
		     }.

-record #teleport_flags{
			 flagsmap:: map()
			}.
-record #light_data{
    sky_light_mask,
    block_light_mask,
    empty_sky_light_mask,
    empty_block_light_mask,
    sky_light_arrays,
    block_light_arrays
}.
-record #either_x_or_y{
			x:: undefined | any()
		       , y:: undefined | any()
		       }.
-record #game_profile{
		       uuid:: uuid()
		      , username:: string()
		      , properties:: properties(string(), string(), optional(string()))
		      }.
-record #resolvable_profile{
			     profile_kind:: enum(varint())
			    , profile:: game_profile() | profile() | any()
			    , body:: optional(local_identifier()) | any()
			    , cape:: optional(local_identifier()) | any()
			    , elytra:: optional(local_identifier()) | any()
			    , model:: optional(varint()) | any()
			    }.
-record #debug_subscription_event{
				   debug_subscription_type:: enum(varint())
				  , data:: any()
				  }.
-record #lp_vec3{
		  x :: float()
		 , y :: float()
		 , z :: float()
		 }.



%% slot display records
-record #empty{
		type :: type()
	       }.
-record #any_fuel{
		   type :: type()
		  }.
-record #with_any_potion{
			  type :: type()
			 , base
			 }.
-record #only_with_component{
			      type :: type()
			     , base
			     , component_type_id
			     }.
-record #item{
	       type :: type()
	      , item_type
	      }.
-record #item_stack{
		     type :: type()
		    , item_stack
		    }.
-record #tag{
	      type :: type()
	     , tag
	     }.
-record #dyed{
	       type :: type()
	      , dye
	      , target
	      }.
-record #smithing_trim{
			type :: type()
		       , base
		       , material
		       , pattern
		       }.
-record #with_remainder{
			 type :: type()
			, ingredient
			, remainder
			}.
-record #composite{
		    type :: type()
		   , options_count 
		   , options
		   }.


%% recipe display records
-record #crafting_shapeless{
			     type :: type()
			    , ingredients_count
			    , ingredients
			    , result
			    , crafting_station
			    }.
-record #crafting_shaped{
			  type :: type()
			 , width
			 , height
			 , ingredients_count
			 , ingredients
			 , result
			 , crafting_station
			 }.
-record #furnace{
		  type :: type()
		 , ingredient
		 , fuel
		 , result
		 , crafting_station
		 , cooking_time
		 , experience
		 }.
-record #stonecutter{
		      type :: type()
		     , ingredient
		     , result
		     , crafting_station
		     }.
-record #smithing{
		   type :: type()
		  , template
		  , base
		  , addition
		  , result
		  , crafting_station
		  }.

%% debug subscription data records
-record #dedicated_server_tick_time{
				     type :: type()
				    }.
-record #bee{
	      type :: type()
	     , hive_position
	     , flower_position
	     , travel_ticks
	     , blacklisted_hives
	     }.
-record #villager_brain{
			 type :: type()
			, name
			, profession
			, xp
			, health
			, max_health
			, inventory
			, wants_golem
			, anger_level
			, activities
			, behaviors
			, memories
			, gossips
			, pois
			, potential_pois
			}.
-record #breeze{
		 type :: type()
		, attack_target
		, jump_target
		}.
-record #goal_selector{
			type :: type()
		       , priority
		       , is_running
		       , name
		       }.
-record #entity_path{
		      type :: type()
		     , reached
		     , next_block_index
		     , block_position
		     , nodes
		     , target_nodes
		     , open_set
		     , closed_set
		     , max_node_distance
		     }.
-record #entity_block_intersection{
				    type
				   , id
				   }.
-record #bee_hive{
		   type :: type()
		  , hive_type
		  , occupant_count
		  , honey_level
		  , sedated
		  }.
-record #poi{
	      type :: type()
	     , position
	     , poi_type
	     , free_ticket_count
	     }.
-record #redstone_wire_orientation{
				    type :: type()
				   , id
				   }.
-record #village_section{
			  type :: type()
			 }.
-record #raid{
	       type :: type()
	      , positions
	      }.
-record #structure{
		    type :: type()
		   , structures
		   }.
-record #game_event_listener{
			      type :: type()
			     , listener_radius
			     }.
-record #neighbor_update{
			  type :: type()
			 , position
			 }.
-record #game_event{
		     type :: type()
		    , event
		    , x
		    , y
		    , z
		    }.
-record #debug_path_node{
			  x
			 , y
			 , z
			 , walk_cost
			 , penalty
			 , open
			 , type
			 , heap_index
			 }.
-record #debug_structure_info{
			       min_x
			      , min_y
			      , min_z
			      , max_x
			      , max_y
			      , max_z
			      , pieces
			      }.
-record #debug_structure_piece{
				min_x
			       , min_y
			       , min_z
			       , max_x
			       , max_y
			       , max_z
			       , is_start
			       }.


%% custom packet records
-record #seen_advancements{type = undefined, action, tab_id = undefined}.
-record #boss_bar{
		   type = undefined
		  , uuid
		  , action
		  , title = undefined
		  , health = undefined
		  , color = undefined
		  , division = undefined
		  , flags = undefined
		  }.
-record #node{
	       flags
	      , children_count = undefined
	      , children
	      , redirect_node = undefined
	      , name = undefined
	      , parser_id = undefined
	      , properties = undefined
	      , suggestions_type = undefined
	      }.
-record #delete_chat{
		      message_id
		     , signature
		     }.
-record #chat_type{
		    translation_key
		   , parameters
		   , style
		   }.
-record #player_info_update{
			     actions
			    , players
			    }.
-record #player_info_entry{
			    uuid
			   , actions
			   }.
-record #set_equipment{
			entity_id
		       , equipment
		       }.
-record #set_objective{
			objective_name
		       , mode
		       , objective_value = undefined
		       , type = undefined
		       , number_format = undefined
		       }.
-record #set_player_team{
			  team_name
			 , method
			 , team_display_name = undefined
			 , team_prefix = undefined
			 , team_suffix = undefined
			 , name_tag_visibility = undefined
			 , collision_rule = undefined
			 , team_color = undefined
			 , friendly_flags = undefined
			 , entities = undefined
			 }.
-record #waypoint_data{
			waypoint_type
		       , x = undefined
		       , y = undefined
		       , z = undefined
		       , angle = undefined
		       }.
-record #stop_sound{
		     flags = undefined
		    , source = undefined
		    , sound = undefined
		    }.
-record #set_score{
		    entity_name
		   , objective_name
		   , value
		   , display_name = undefined
		   , number_format = undefined
		   }.

-record #update_advancements{
			      reset
			     , advancement_mapping
			     , identifiers
			     , progress_mapping
			     }.
-record #advancement{
		      parent_id
		     , display_data
		     , requirements
		     , sends_telemetry
		     }.
-record #advancement_display{
			      title
			     , description
			     , icon
			     , frame_type
			     , flags
			     , background_texture
			     , x
			     , y
			     }.
-record #advancement_progress{
			       criteria
			      }.



%% Message Records

%% handshake
-record #'minecraft:intention'{
				protocol_version:: varint()
			       , server_address:: string()
			       , server_port:: ushort()
			       , next_state:: enum(varint())
			       }.

%% Status
-record #'minecraft:status_response'{
				      json_response :: string() | binary()
				     }.
-record #'minecraft:pong_response'{
				    timestamp :: long()
				   }.
-record #'minecraft:status_request'{}.
-record #'minecraft:ping_request'{
				   timestamp::long()
				  }.


%% Login
%% Serverbound
-record #'minecraft:hello_serverbound'{
    name:: string()
    , uuid :: uuid()
}.
-record #'minecraft:key'{
    public_key :: prefixed_array(byte())
    , nonce :: prefixed_array(byte())
}.

-record #'minecraft:login_acknowledged'{}.
-record #'minecraft:cookie_response'{
    cookie :: local_identifier()
    , data :: optional(prefixed_array(byte()))
}.
-record #'minecraft:custom_payload'{
    channel :: string()
    , data :: byte_array() | any()
}.

%% Configuration / Play
-record #'minecraft:client_information'{
    locale :: string()
    , view_distance :: byte()
    , chat_mode :: enum(varint())
    , chat_colors :: boolean()
    , displayed_skin_parts :: ubyte()
    , main_hand :: enum(varint())
    , enable_text_filtering :: boolean()
    , allow_server_listings :: boolean()
    , particle_status :: enum(varint())
}.


%% Clientbound
-record #'minecraft:disconnect_login'{
    reason
}.

-record #'minecraft:hello_clientbound'{
    server_id :: string()
    , public_key :: prefixed_array(byte())
    , verify_token :: prefixed_array(byte())
    , should_authenticate :: boolean()
}.
-record #'minecraft:login_finished'{
    profile :: #game_profile{} | game_profile()
    , session_id :: uuid()
}.
-record #'minecraft:login_compression'{
    threshold :: varint()
}.
-record #'minecraft:custom_query'{
    message_id :: varint()
    , channel :: local_identifier()
    , data
}.
-record #'minecraft:registry_data'{
    registry_id :: string()
    , entries :: list()
}.
-record #'minecraft:finish_configuration'{}.
-record #'minecraft:select_known_packs'{
    known_packs = [] :: list()
}.
-record #'minecraft:update_tags'{
    tags = [] :: list()
}.

-record #'minecraft:login'{
    entity_id :: int()
    , is_hardcore :: boolean()
    , dimension_names = [] :: prefixed_array(local_identifier())
    , max_players :: varint()
    , view_distance :: varint()
    , simulation_distance :: varint()
    , reduced_debug_info :: boolean()
    , enable_respawn_screen :: boolean()
    , do_limited_crafting :: boolean()
    , dimension_type :: varint()
    , dimension_name :: local_identifier()
    , hashed_seed :: long()
    , game_mode :: ubyte()
    , previous_game_mode :: byte()
    , is_debug :: boolean()
    , is_flat :: boolean()
    , death_location = undefined :: optional(any())
    , portal_cooldown :: varint()
    , sea_level :: varint()
    , online_mode :: boolean()
    , enforces_secure_chat :: boolean()
}.

-record #'minecraft:game_event'{
    event :: ubyte()
    , value :: float()
}.

-record #'minecraft:player_info_update'{
    actions :: ubyte()
    , players = [] :: list()
}.

-record #'minecraft:player_position'{
    teleport_id :: varint()
    , x :: double()
    , y :: double()
    , z :: double()
    , velocity_x :: double()
    , velocity_y :: double()
    , velocity_z :: double()
    , yaw :: float()
    , pitch :: float()
    , flags :: any()
}.
-record #'minecraft:accept_teleportation'{
    teleport_id :: varint()
}.
-record #'minecraft:move_player_pos'{
    x :: double()
    , y :: double()
    , z :: double()
    , flags :: byte()
}.
-record #'minecraft:move_player_pos_rot'{
    x :: double()
    , y :: double()
    , z :: double()
    , yaw :: float()
    , pitch :: float()
    , flags :: byte()
}.
-record #'minecraft:move_player_rot'{
    yaw :: float()
    , pitch :: float()
    , flags :: byte()
}.
-record #'minecraft:move_player_status_only'{
    flags :: byte()
}.

-record #'minecraft:client_tick_end'{}.

-record #'minecraft:set_chunk_cache_center'{
    chunk_x :: varint()
    , chunk_z :: varint()
}.

-record #'minecraft:forget_level_chunk'{
    chunk_z :: int()
    , chunk_x :: int()
}.


-record #'minecraft:player_loaded'{}.

-record #'minecraft:move_entity_pos_rot'{
    entity_id :: varint()
    , delta_x :: short()
    , delta_y :: short()
    , delta_z :: short()
    , yaw :: float()
    , pitch :: float()
    , on_ground :: boolean()
}.

-record #'minecraft:move_entity_pos'{
    entity_id :: varint()
    , delta_x :: short()
    , delta_y :: short()
    , delta_z :: short()
    , on_ground :: boolean()
}.

-record #'minecraft:move_entity_rot'{
    entity_id :: varint()
    , yaw :: float()
    , pitch :: float()
    , on_ground :: boolean()
}.

-record #'minecraft:add_entity'{
    entity_id :: varint()
    , uuid :: uuid()
    , type :: varint()
    , x :: double()
    , y :: double()
    , z :: double()
    , velocity :: #lp_vec3{} | {float(), float(), float()}
    , pitch = 0.0 :: float()
    , yaw = 0.0 :: float()
    , head_yaw = 0.0 :: float()
    , data = 0 :: varint()
}.

-record #'minecraft:remove_entities'{
    entity_ids = [] :: list(varint())
}.

-record #'minecraft:rotate_head'{
    entity_id :: varint()
    , head_yaw :: float()
}.

-record #'minecraft:player_input'{
    forward = false :: boolean()
    , backward = false :: boolean()
    , left = false :: boolean()
    , right = false :: boolean()
    , jump = false :: boolean()
    , sneak = false :: boolean()
    , sprint = false :: boolean()
    , flags = 0 :: ubyte()
}.

-record #'minecraft:teleport_entity'{
    entity_id :: varint()
    , x :: double()
    , y :: double()
    , z :: double()
    , vx = 0.0 :: double()
    , vy = 0.0 :: double()
    , vz = 0.0 :: double()
    , yaw = 0.0 :: float()
    , pitch = 0.0 :: float()
    , flags = 0 :: integer()
    , on_ground = false :: boolean()
}.

%% Clientbound Set Container Content (Play ID 18)
-record #'minecraft:container_set_content'{
    window_id :: varint()
    , state_id = undefined :: optional(varint())
    , slot_data = [] :: list(#slot{})
    , carried_item :: #slot{}
}.

%% Serverbound / Clientbound Close Container
-record #'minecraft:container_close'{
    window_id :: varint()
}.

%% Serverbound Click Container (Play ID 18)
-record #'minecraft:container_click'{
    window_id :: varint()
    , state_id :: varint()
    , slot :: short()
    , button :: byte()
    , mode :: varint()
    , changed_slots = [] :: list({short(), #hashed_slot{}})
    , carried_item :: #hashed_slot{}
}.

%% Clientbound Set Container Slot (Play ID 20)
-record #'minecraft:container_set_slot'{
    window_id :: varint()
    , state_id = undefined :: optional(varint())
    , slot :: short()
    , slot_data :: #slot{}
}.

%% Clientbound Set Cursor Item (Play ID 96)
-record #'minecraft:set_cursor_item'{
    carried_item :: #slot{}
}.

%% Serverbound Set Creative Mode Slot (Play ID 56 / 0x38)
%% Slot -1 = drop outside window (spawn item entity); 0..45 = player inv.
-record #'minecraft:set_creative_mode_slot'{
    slot :: short()
    , clicked_item :: #slot{}
}.

%% Serverbound Player Action (Play ID 41 / 0x29)
%% Status: 0 started dig, 1 cancel dig, 2 finish dig, 3 drop stack,
%%         4 drop item, 5 shoot arrow / finish eating, 6 swap hands, 7 stab
%% Face: 0 -Y bottom, 1 +Y top, 2 -Z north, 3 +Z south, 4 -X west, 5 +X east
-record #'minecraft:player_action'{
    status :: varint()
    , location :: #position{}
    , face = 0 :: byte()
    , sequence = 0 :: varint()
}.

%% Clientbound Acknowledge Block Change / block_changed_ack (Play ID 4)
-record #'minecraft:block_changed_ack'{
    sequence :: varint()
}.

%% Clientbound Block Update (Play ID 8)
-record #'minecraft:block_update'{
    location :: #position{}
    , block_id = 0 :: varint()
}.

%% Clientbound Set Block Destroy Stage / block_destruction (Play ID 5)
%% Destroy stage 0–9 = progress, 10+ = remove overlay.
-record #'minecraft:block_destruction'{
    entity_id :: varint()
    , location :: #position{}
    , destroy_stage = 0 :: ubyte()
}.




