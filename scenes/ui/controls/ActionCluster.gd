extends Control
## ActionCluster.gd
## On-screen touch action cluster for Attack, Jump, Interact/Use, and Pause.
## Dispatches actions directly to the Godot InputMap with optional haptic feedback.

@onready var primary_button: Button = get_node_or_null("PrimaryButton") as Button
@onready var secondary_button: Button = get_node_or_null("SecondaryButton") as Button
@onready var jump_button: Button = get_node_or_null("JumpButton") as Button
@onready var pause_button: Button = get_node_or_null("PauseButton") as Button

func _ready() -> void:
	_wire_button(primary_button, "ability_primary")
	_wire_button(secondary_button, "ability_secondary")
	_wire_button(jump_button, "jump")
	_wire_button(pause_button, "pause_game")

func _wire_button(btn: Button, action_name: String) -> void:
	if btn == null:
		return
	btn.button_down.connect(func(): _on_action_down(action_name))
	btn.button_up.connect(func(): _on_action_up(action_name))

func _get_input_scheme_manager() -> Node:
	if is_inside_tree():
		return get_node_or_null("/root/InputSchemeManager")
	return null

func _trigger_haptic() -> void:
	var ism := _get_input_scheme_manager()
	if ism != null and ism.has_method("get_controls_config"):
		var cfg: Dictionary = ism.get_controls_config()
		if bool(cfg.get("touch_haptic_feedback", true)):
			Input.vibrate_handheld(35)

func _on_action_down(action_name: String) -> void:
	_trigger_haptic()
	if InputMap.has_action(action_name):
		Input.action_press(action_name)

func _on_action_up(action_name: String) -> void:
	if InputMap.has_action(action_name):
		Input.action_release(action_name)
