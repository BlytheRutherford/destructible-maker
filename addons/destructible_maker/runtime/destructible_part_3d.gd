@tool
@icon("res://addons/destructible_maker/icons/destructible_part_3d.svg")
class_name DestructiblePart3D
extends Node3D
## A breakable part of an animated character (for example a head).
##
## Put it under a BoneAttachment3D (the "Make Destructible Part" menu does this).
## pop() hides that region of the skinned mesh and throws its baked pieces from
## the bone's current pose, while the rest of the character keeps animating.
## reset() brings it back (respawn). pop() gives the same result on every peer,
## so it can be called from an RPC; in Host mode it is sent to clients for you.

signal popped(direction: Vector3, strength: float)
signal restored()

## Baked pieces, in bone space.
@export var data: DestructibleData
## Bone to hide. Empty = the parent BoneAttachment3D's bone (or the baked bone).
@export var bone_name := ""
## Skeleton to use. Empty = found through the parent BoneAttachment3D.
@export_node_path("Skeleton3D") var skeleton_path: NodePath

@export_group("Pop")
## Most debris chunks spawned (the rest of the pieces are skipped).
@export_range(0, 64) var debris_max := 12
@export var debris_life := 3.6
## Add the bone's own movement to the chunks.
@export var inherit_velocity := true
## How much the chunks spread out from the part's centre.
@export var spread := 2.5
## Optional burst (particles, blood...). Spawned at the bone.
@export var burst_scene: PackedScene
## Optional sound played at the bone.
@export var sound: AudioStream

@export_group("Multiplayer")
@export var network_mode: Destructible3D.NetworkMode = Destructible3D.NetworkMode.OFF

var _popped := false
var _skeleton: Skeleton3D
var _bone := -1
var _hider: DMBoneHider
var _prev_pos := Vector3.ZERO
var _vel := Vector3.ZERO
var _has_prev := false
var _audio: AudioStreamPlayer3D


func _ready() -> void:
	if Engine.is_editor_hint():
		return
	_resolve()
	var srv := get_tree().root.get_node_or_null("DestructionServer")
	if srv:
		srv.register_part(self)
		srv._prewarm_queue.append(self)


func _exit_tree() -> void:
	if Engine.is_editor_hint():
		return
	var srv := get_tree().root.get_node_or_null("DestructionServer") if is_inside_tree() else null
	if srv:
		srv.unregister_part(self)


func _resolve() -> void:
	var ba := get_parent() as BoneAttachment3D
	if not skeleton_path.is_empty():
		_skeleton = get_node_or_null(skeleton_path) as Skeleton3D
	elif ba:
		_skeleton = ba.get_parent() as Skeleton3D
		if ba.has_method("get_use_external_skeleton") and ba.get_use_external_skeleton():
			_skeleton = ba.get_node_or_null(ba.get_external_skeleton()) as Skeleton3D
	var bn := bone_name
	if bn == "" and ba:
		bn = ba.bone_name
	if bn == "" and data:
		bn = data.bone_name
	_bone = _skeleton.find_bone(bn) if _skeleton else -1


func _physics_process(delta: float) -> void:
	if Engine.is_editor_hint() or _popped or delta <= 0.0:
		return
	var p := _bone_xform().origin
	if _has_prev:
		_vel = (p - _prev_pos) / delta
	_prev_pos = p
	_has_prev = true


func _bone_xform() -> Transform3D:
	if _skeleton and _bone >= 0:
		return _skeleton.global_transform * _skeleton.get_bone_global_pose(_bone)
	return global_transform


func is_popped() -> bool:
	return _popped


## Breaks the part: hides it and throws its pieces. Same result on every peer.
func pop(impulse_dir := Vector3.UP, strength := 5.0) -> void:
	if network_mode == Destructible3D.NetworkMode.CLIENT:
		return
	pop_remote(impulse_dir, strength)
	if network_mode == Destructible3D.NetworkMode.HOST:
		var srv := get_tree().root.get_node_or_null("DestructionServer")
		if srv:
			srv.net_send_pop(self, impulse_dir, strength)


## Applies a pop without the network checks (used by RPCs and late-join sync).
func pop_remote(impulse_dir: Vector3, strength: float, effects := true) -> void:
	if _popped or Engine.is_editor_hint():
		return
	if _skeleton == null:
		_resolve()
	_popped = true
	var bx := _bone_xform()
	# Hide the region: shrink the bone (and its children) after animation runs.
	if _skeleton and _bone >= 0:
		if _hider == null or not is_instance_valid(_hider):
			_hider = DMBoneHider.new()
			_hider.name = "DMBoneHider_%s" % _skeleton.get_bone_name(_bone)
			_skeleton.add_child(_hider, false, Node.INTERNAL_MODE_BACK)
		_hider.hide_bone(_bone)
		_hider.active = true
	var srv := get_tree().root.get_node_or_null("DestructionServer")
	if effects and srv and data:
		var n := data.piece_count()
		var dir := impulse_dir.normalized() if impulse_dir.length() > 0.0 else Vector3.UP
		var mid := data.bounds.get_center()
		var basis := bx.basis
		var base_vel := _vel if inherit_velocity else Vector3.ZERO
		var count := mini(n, debris_max)
		for k in count:
			# Spread picks evenly over all pieces.
			var i := int(floor(float(k) * n / count))
			var c := data.piece_centers[i]
			var out := basis * (c - mid)
			var h := Destructible3D._hash01(data.piece_ids[i])
			var vel := base_vel + dir * strength * (0.75 + 0.5 * h) + out.normalized() * spread * (0.5 + h)
			var spin := Vector3(h - 0.5, 0.5 - h * h, h * 0.7 - 0.35) * 10.0
			srv.spawn_debris(data.piece_meshes[i], data.piece_shapes[i], bx * Transform3D(Basis(), c), vel, spin, debris_life)
	if effects and burst_scene:
		if srv:
			srv.spawn_fx(burst_scene, bx.origin)
	if effects and sound:
		if _audio == null:
			_audio = AudioStreamPlayer3D.new()
			add_sibling(_audio)
		_audio.stream = sound
		_audio.global_position = bx.origin
		_audio.play()
	popped.emit(impulse_dir, strength)


## Brings the part back (for respawn).
func reset() -> void:
	if not _popped:
		return
	_popped = false
	_has_prev = false
	if _hider and is_instance_valid(_hider):
		_hider.show_bone(_bone)
		if _hider.bones.is_empty():
			_hider.active = false
		# Put the normal scale back right away; animation keeps driving it after.
		if _skeleton and _bone >= 0:
			_skeleton.set_bone_pose_scale(_bone, _skeleton.get_bone_rest(_bone).basis.get_scale())
	restored.emit()
	if network_mode == Destructible3D.NetworkMode.HOST:
		var srv := get_tree().root.get_node_or_null("DestructionServer")
		if srv:
			srv.net_send_part_reset(self)


func _get_configuration_warnings() -> PackedStringArray:
	var w := PackedStringArray()
	if data == null:
		w.append("No baked data. Select the character's mesh or skeleton and use \"Make Destructible Part\".")
	if not (get_parent() is BoneAttachment3D) and skeleton_path.is_empty():
		w.append("Put this node under a BoneAttachment3D, or set Skeleton Path.")
	return w
