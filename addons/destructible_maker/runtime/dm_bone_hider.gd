@tool
class_name DMBoneHider
extends SkeletonModifier3D
## Shrinks bones to almost nothing after animation runs, so the skinned mesh
## region they drive disappears (children bones shrink with them).
## Added by DestructiblePart3D at runtime; you don't need to add it yourself.

var bones := PackedInt32Array()
var hide_scale := 0.0001


func hide_bone(idx: int) -> void:
	if idx >= 0 and not bones.has(idx):
		bones.append(idx)


func show_bone(idx: int) -> void:
	var k := bones.find(idx)
	if k >= 0:
		bones.remove_at(k)


func _apply() -> void:
	var sk := get_skeleton()
	if sk == null:
		return
	for b in bones:
		if b >= 0 and b < sk.get_bone_count():
			sk.set_bone_pose_scale(b, Vector3.ONE * hide_scale)


# Godot 4.3 / 4.4
func _process_modification() -> void:
	_apply()


# Godot 4.5+ (the older callback is deprecated there)
func _process_modification_with_delta(_delta: float) -> void:
	_apply()
