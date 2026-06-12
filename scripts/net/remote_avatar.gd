class_name RemoteAvatar
extends Node3D

## Visual stand-in for a remote player. Parented under the PLANET node and
## driven in planet-LOCAL coordinates (the frame the network states travel
## in), so the planet's spin/orbit never smears remote players around.
##
## Carries the same 3-rig CharacterRig as the local player (so remote players
## animate: idle/walk/run, armed variants, sit when piloting) plus a name tag.
## States arrive ~12 Hz unreliable; position/rotation are smoothed toward the
## newest target. No physics body — remote players are display-only; all
## gameplay effects (edits, destruction) replicate as events instead.

var peer_name := "Player"

var _rig : CharacterRig
var _label : Label3D
var _target_pos := Vector3.ZERO
var _target_q := Quaternion.IDENTITY
var _loco := "idle"           # latest state from the network
var _applied_loco := ""        # what the rig is actually playing
var _have_state := false


func _ready() -> void:
	_rig = CharacterRig.new()
	_rig.name = "Rig"
	_rig.rotation = Vector3(0.0, PI, 0.0)   # Mixamo +Z forward → -Z forward
	add_child(_rig)

	_label = Label3D.new()
	_label.text = peer_name
	_label.font_size = 64
	_label.pixel_size = 0.004
	_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_label.no_depth_test = true
	_label.modulate = Color(1.0, 1.0, 1.0, 0.9)
	_label.outline_size = 16
	_label.position = Vector3(0.0, 2.1, 0.0)
	add_child(_label)


func push_state(state: Dictionary) -> void:
	_target_pos = state.get("p", _target_pos)
	_target_q = state.get("q", _target_q)
	var loco : String = state.get("loco", "")
	# Pilots read as sitting; on-foot states pass straight through to the rig.
	if state.has("vid"):
		loco = "sit"
	elif not bool(state.get("walk", true)) or loco.is_empty():
		loco = "idle"
	_loco = loco   # applied in _process once the rig is ready (it builds async)
	if not _have_state:
		# First packet: snap, don't glide in from the planet origin.
		_have_state = true
		position = _target_pos
		quaternion = _target_q


func _process(delta: float) -> void:
	# Apply the latest locomotion state as soon as the rig can take it (the
	# 3-rig build is async; states that arrived earlier would otherwise leave
	# a T-pose).
	if _loco != _applied_loco and _rig != null and _rig.is_rig_ready():
		_applied_loco = _loco
		_rig.play_state(_loco)
	if not _have_state:
		return
	# Exponential smoothing toward the freshest network target. ~12 Hz states
	# with a 14/s pull keeps remote players within centimetres at walk speed.
	var t := clampf(14.0 * delta, 0.0, 1.0)
	position = position.lerp(_target_pos, t)
	quaternion = quaternion.slerp(_target_q, t)
