@tool
class_name DestructibleData
extends Resource
## Baked fracture data: the piece graph plus the meshes and shapes a
## Destructible3D or DestructiblePart3D needs at runtime. Made by the bake button.

enum Preset { STATIC, RIGID, CHARACTER_PART }

@export var format_version := 3
## Name of the node or file the pieces were baked from. Piece ids start with it.
@export var source_name := ""
## Path of the source mesh, used for re-baking.
@export var source_mesh_path := ""
@export var preset: Preset = Preset.STATIC
## Bone the pieces belong to (character parts only). Pieces are stored in bone space.
@export var bone_name := ""

@export_group("Pieces")
@export var piece_ids := PackedStringArray()
@export var piece_centers := PackedVector3Array()
@export var piece_aabb_pos := PackedVector3Array()
@export var piece_aabb_size := PackedVector3Array()
@export var piece_volumes := PackedFloat32Array()
@export var piece_sections := PackedInt32Array()
@export var piece_kinds := PackedStringArray()
@export var piece_foundation := PackedByteArray()
@export var piece_structural := PackedByteArray()
## Neighbours in CSR form: neighbours of piece i are neighbor_list[neighbor_offsets[i] .. neighbor_offsets[i+1]].
@export var neighbor_offsets := PackedInt32Array()
@export var neighbor_list := PackedInt32Array()
## Convex collision shape per piece, centred on the piece centre.
@export var piece_shapes: Array[Shape3D] = []
## Collision of a standing piece, centred on the piece centre: its own triangles (exact, no invisible walls).
## Empty when baked with convex-hull collision (piece_shapes are used then).
@export var piece_static_shapes: Array[Shape3D] = []
## Each piece's mesh data ([[material slot, mesh arrays], ...]), kept so rubble ("Fall and stay") can be
## merged into one mesh on a worker thread, without reading meshes back from the GPU.
@export var piece_surfaces: Array = []
## The materials piece_surfaces' slots refer to.
@export var piece_materials: Array[Material] = []
## Small mesh per piece, centred on the piece centre, used for debris.
@export var piece_meshes: Array[Mesh] = []

@export_group("Sections")
@export var section_count := 0
@export var section_aabb_pos := PackedVector3Array()
@export var section_aabb_size := PackedVector3Array()
## Pieces per section in CSR form.
@export var section_offsets := PackedInt32Array()
@export var section_list := PackedInt32Array()

@export_group("Render")
## All pieces in one mesh. UV2.x = piece index. Materials read the piece mask.
@export var pieces_mesh: Mesh
## Clean outer surface per section, shown until the section is first hit.
@export var intact: DestructibleIntactSet
## Mask texture size: one texel per piece.
@export var mask_width := 1
@export var mask_height := 1
## Convex hull of the whole object (rigid preset).
@export var hull_shape: Shape3D

@export_group("Info")
@export var bounds := AABB()
@export var bake_settings := {}
@export var warnings := PackedStringArray()


func piece_count() -> int:
	return piece_ids.size()


func get_piece_aabb(i: int) -> AABB:
	return AABB(piece_aabb_pos[i], piece_aabb_size[i])


func get_section_aabb(s: int) -> AABB:
	return AABB(section_aabb_pos[s], section_aabb_size[s])


## The piece graph as a plain Dictionary (saved as JSON next to the bake).
func to_graph_dict() -> Dictionary:
	var pieces: Array = []
	for i in piece_count():
		var nb: Array = []
		for k in range(neighbor_offsets[i], neighbor_offsets[i + 1]):
			nb.append(piece_ids[neighbor_list[k]])
		var c := piece_centers[i]
		var ap := piece_aabb_pos[i]
		var asz := piece_aabb_size[i]
		pieces.append({
			"id": piece_ids[i],
			"index": i,
			"section": piece_sections[i],
			"kind": piece_kinds[i],
			"center": [snappedf(c.x, 0.0001), snappedf(c.y, 0.0001), snappedf(c.z, 0.0001)],
			"aabb": [snappedf(ap.x, 0.0001), snappedf(ap.y, 0.0001), snappedf(ap.z, 0.0001), snappedf(asz.x, 0.0001), snappedf(asz.y, 0.0001), snappedf(asz.z, 0.0001)],
			"volume": snappedf(piece_volumes[i], 0.000001),
			"neighbors": nb,
			"foundation": piece_foundation[i] != 0,
			"structural": piece_structural[i] != 0,
		})
	return {
		"format_version": format_version,
		"source": source_name,
		"preset": ["static", "rigid", "character_part"][preset],
		"bone": bone_name,
		"section_count": section_count,
		"settings": bake_settings,
		"pieces": pieces,
	}
