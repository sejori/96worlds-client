extends Node
## NetworkManager.gd
## ENet UDP (Port 7777+), WebSocketPeer (Cloudflare workerd Durable Objects),
## and authoritative server guards.

signal room_joined(room_code: String, peer_id: int)
signal player_connected(peer_id: int)
signal player_disconnected(peer_id: int)
signal ws_connected(peer_id: String)
signal ws_state_received(peer_id: String, pos: Vector3, rot_y: float)
signal ws_player_joined(peer_id: String, name: String)
signal ws_player_left(peer_id: String)

const DEFAULT_SERVER_PORT: int = 7777
const MAX_CLIENTS: int = 32

var active_room_code: String = ""
var is_authority: bool = false
var _ws_peer: WebSocketPeer = null
var _ws_open_emitted: bool = false
var _ws_local_peer_id: String = ""

func _process(_delta: float) -> void:
	if _ws_peer == null:
		return
	_ws_peer.poll()
	var state: WebSocketPeer.State = _ws_peer.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		while _ws_peer.get_available_packet_count() > 0:
			var pkt: PackedByteArray = _ws_peer.get_packet()
			_handle_ws_message(pkt.get_string_from_utf8())
	elif state == WebSocketPeer.STATE_CLOSED:
		_ws_peer = null
		_ws_open_emitted = false

func connect_workerd_room(ws_url: String, player_id: String = "", player_name: String = "Player") -> Error:
	disconnect_workerd_room()
	var url_to_open: String = ws_url
	var sep: String = "&" if ws_url.contains("?") else "?"
	if not player_id.is_empty():
		url_to_open += "%splayer_id=%s" % [sep, player_id.uri_encode()]
		sep = "&"
	if not player_name.is_empty():
		url_to_open += "%sname=%s" % [sep, player_name.uri_encode()]
	var peer := WebSocketPeer.new()
	var err: Error = peer.connect_to_url(url_to_open)
	if err != OK:
		return err
	_ws_peer = peer
	_ws_open_emitted = false
	return OK

func disconnect_workerd_room() -> void:
	if _ws_peer != null:
		_ws_peer.close()
		_ws_peer = null
		_ws_open_emitted = false
		_ws_local_peer_id = ""

func send_player_state(pos: Vector3, rot_y: float) -> void:
	if _ws_peer == null or _ws_peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	if not is_finite(pos.x) or not is_finite(pos.y) or not is_finite(pos.z) or not is_finite(rot_y):
		return
	var payload: String = JSON.stringify({
		"t": "move",
		"pos": [pos.x, pos.y, pos.z],
		"rot_y": rot_y,
	})
	_ws_peer.send_text(payload)

func send_ability_event(ability_name: String, target_pos: Vector3) -> void:
	if _ws_peer == null or _ws_peer.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	var payload: String = JSON.stringify({
		"t": "ability",
		"name": ability_name,
		"pos": [target_pos.x, target_pos.y, target_pos.z],
	})
	_ws_peer.send_text(payload)

func _handle_ws_message(raw_text: String) -> void:
	var parsed: Variant = JSON.parse_string(raw_text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	var msg: Dictionary = parsed as Dictionary
	var msg_type: String = str(msg.get("t", ""))
	match msg_type:
		"welcome":
			_ws_local_peer_id = str(msg.get("peer_id", ""))
			if not _ws_open_emitted:
				_ws_open_emitted = true
				ws_connected.emit(_ws_local_peer_id)
		"player_joined":
			ws_player_joined.emit(str(msg.get("peer_id", "")), str(msg.get("name", "Player")))
		"player_left":
			ws_player_left.emit(str(msg.get("peer_id", "")))
		"state":
			var pos_arr: Variant = msg.get("pos", [])
			if pos_arr is Array and (pos_arr as Array).size() >= 3:
				var a: Array = pos_arr as Array
				var p := Vector3(float(a[0]), float(a[1]), float(a[2]))
				ws_state_received.emit(str(msg.get("peer_id", "")), p, float(msg.get("rot_y", 0.0)))

func start_authoritative_server(port: int = DEFAULT_SERVER_PORT, max_players: int = MAX_CLIENTS, room_code: String = "TEST-4821") -> Error:
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_server(port, max_players)
	if err != OK:
		return err
	multiplayer.multiplayer_peer = peer
	active_room_code = room_code
	is_authority = true
	multiplayer.peer_connected.connect(func(id: int): player_connected.emit(id))
	multiplayer.peer_disconnected.connect(func(id: int): player_disconnected.emit(id))
	return OK

func join_room_by_endpoint(host: String, port: int, room_code: String) -> Error:
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_client(host, port)
	if err != OK:
		return err
	multiplayer.multiplayer_peer = peer
	active_room_code = room_code
	is_authority = false
	room_joined.emit(room_code, multiplayer.get_unique_id())
	return OK

func can_execute_authoritative_mutation() -> bool:
	return is_authority or not multiplayer.has_multiplayer_peer() or multiplayer.is_server()
