@tool
extends RefCounted
## Editor helpers: find the bake source for a node or file, save the bake
## output next to the source, and put the result into the scene with undo.

## Always offered. Anything else Godot can open as a scene or a mesh (Collada .dae, .tscn prefabs, formats added
## by other importer plugins...) is found at runtime by `source_extensions()`.
const SOURCE_EXTS := ["glb", "gltf", "obj", "fbx", "blend", "dae", "tscn", "scn", "tres", "res", "mesh"]

static var _ext_cache := PackedStringArray()

enum Kind { NONE, MESH, PART, REBAKE, FILE }


## What can be baked from a node. Returns a Dictionary:
## kind, name, entries ([[Mesh, Transform3D, overrides]]), node, dir, error,
## and for parts: skeleton, meshes (Array[MeshInstance3D]), bones, bone.
static func source_from_node(node: Node, want_part := false) -> Dictionary:
	var r := {"kind": Kind.NONE, "node": node, "name": "", "entries": [], "dir": "", "error": "", "settings": {}}
	if node == null:
		r.error = "Select a mesh in the scene."
		return r
	r.name = String(node.name).validate_filename().replace("/", "_")
	r.dir = _scene_dir(node)
	# Re-bake an existing destructible.
	var d := find_destructible(node)
	if d != null and not want_part:
		var data: DestructibleData = d.data
		if data == null:
			r.error = "This destructible has no baked data yet."
			return r
		var path: String = data.bake_settings.get("source_mesh_path", data.source_mesh_path)
		var mesh: Mesh = load(path) if path != "" and ResourceLoader.exists(path) else null
		if mesh == null:
			r.error = "Can't find the original mesh to re-bake (%s)." % path
			return r
		r.kind = Kind.REBAKE
		r.destructible = d
		r.entries = [[mesh, Transform3D.IDENTITY, []]]
		r.settings = _settings_from_dict(data.bake_settings)
		r.name = data.source_name if data.source_name != "" else r.name
		r.data_path = data.resource_path
		r.dir = data.resource_path.get_base_dir() if data.resource_path != "" else r.dir
		return r
	var part := find_destructible_part(node)
	if part != null:
		node = part.get_parent() if part.get_parent() is BoneAttachment3D else part
		want_part = true
	# Character parts.
	var sk := _skeleton_for(node)
	if want_part or (node is Skeleton3D) or (node is BoneAttachment3D):
		if sk == null:
			r.error = "Couldn't find the Skeleton3D for this node."
			return r
		var mis := skinned_meshes(sk)
		if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
			mis.erase(node)
			mis.push_front(node)
		if mis.is_empty():
			r.error = "No skinned mesh uses this skeleton."
			return r
		r.kind = Kind.PART
		r.skeleton = sk
		r.meshes = mis
		var bones := PackedStringArray()
		for b in sk.get_bone_count():
			bones.append(sk.get_bone_name(b))
		r.bones = bones
		var bone := ""
		if node is BoneAttachment3D:
			bone = (node as BoneAttachment3D).bone_name
		if bone == "":
			for b in bones:
				if b.to_lower().contains("head"):
					bone = b
					break
		if bone == "" and not bones.is_empty():
			bone = bones[0]
		r.bone = bone
		r.part_node = part
		r.name = String(sk.owner.name if sk.owner else sk.name).validate_filename()
		return r
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh == null:
			r.error = "This mesh node has no mesh."
			return r
		var ov := []
		for s in mi.mesh.get_surface_count():
			ov.append(mi.get_surface_override_material(s))
		if mi.material_override:
			ov = []
			for s in mi.mesh.get_surface_count():
				ov.append(mi.material_override)
		r.kind = Kind.MESH
		r.entries = [[mi.mesh, Transform3D.IDENTITY, ov]]
		r.mesh_path = mi.mesh.resource_path
		return r
	# Anything else with meshes under it: an imported model (.glb, .fbx, .obj, .blend...) dropped into the
	# scene, a group of meshes, or CSG. All its meshes are baked together and the node is replaced.
	if node is Node3D:
		_collect_meshes(node, node, Transform3D.IDENTITY, r.entries)
		if not r.entries.is_empty():
			r.kind = Kind.MESH
			r.mesh_path = ""
			return r
	r.error = "Nothing to break here: select a mesh, an imported model or CSG (or a Skeleton3D for character parts)."
	return r


## True when `node` (or something under it) has a mesh that can be baked.
static func has_meshes(node: Node) -> bool:
	if node is MeshInstance3D:
		return (node as MeshInstance3D).mesh != null
	if node is CSGShape3D and (node as CSGShape3D).is_root_shape():
		return true
	if not (node is Node3D) or node is Destructible3D or node is Skeleton3D:
		return false
	for c in node.find_children("*", "GeometryInstance3D", true, false):
		if (c is MeshInstance3D and (c as MeshInstance3D).mesh != null) or (c is CSGShape3D and (c as CSGShape3D).is_root_shape()):
			return true
	return false


## Source from a FileSystem path (.glb/.gltf/.obj/.tres mesh...).
static func source_from_file(path: String) -> Dictionary:
	var r := {"kind": Kind.NONE, "path": path, "name": path.get_file().get_basename().validate_filename(), "entries": [], "dir": path.get_base_dir(), "error": "", "settings": {}}
	if not ResourceLoader.exists(path):
		r.error = _load_hint(path)
		return r
	var res := load(path)
	if res == null:
		r.error = _load_hint(path)
		return r
	if res is Mesh:
		r.kind = Kind.FILE
		r.entries = [[res, Transform3D.IDENTITY, []]]
		r.mesh_path = path
	elif res is PackedScene:
		var inst := (res as PackedScene).instantiate()
		_collect_meshes(inst, inst, Transform3D.IDENTITY, r.entries)
		inst.free()
		if r.entries.is_empty():
			r.error = "This file has no meshes."
		else:
			r.kind = Kind.FILE
	elif res is DestructibleData:
		r.error = "This is already baked. Select its node in a scene to re-bake."
	else:
		r.error = "This file isn't a mesh or a model."
	return r


static func _load_hint(path: String) -> String:
	match path.get_extension().to_lower():
		"blend":
			return "Godot couldn't import this .blend file. Set the Blender path in Editor Settings > FileSystem > Import > Blender, or export it as .glb."
		"fbx":
			return "Godot couldn't import this .fbx file. Check the Import dock for errors (Godot 4.3+ reads FBX by itself)."
	return "Godot couldn't open this file. Check the Import dock for errors."


static func _collect_meshes(root: Node, n: Node, xf: Transform3D, out: Array) -> void:
	var t := xf
	if n != root and n is Node3D:
		t = xf * (n as Node3D).transform
	if n is Node3D and not (n as Node3D).visible and n != root:
		return
	if n is CSGShape3D and (n as CSGShape3D).is_root_shape():
		# CSG: the combined result, with its materials.
		var csg := n as CSGShape3D
		if csg.has_method("bake_static_mesh"):
			var bm: Mesh = csg.call("bake_static_mesh")
			if bm != null and bm.get_surface_count() > 0:
				out.append([bm, t, []])
				return
		var got: Array = csg.get_meshes()
		if got.size() >= 2 and got[1] is Mesh:
			out.append([got[1], t * (got[0] as Transform3D), []])
		return
	if n is MeshInstance3D and (n as MeshInstance3D).mesh != null:
		var mi := n as MeshInstance3D
		var ov := []
		for s in mi.mesh.get_surface_count():
			ov.append(mi.material_override if mi.material_override else mi.get_surface_override_material(s))
		out.append([mi.mesh, t, ov])
	for c in n.get_children():
		_collect_meshes(root, c, t, out)


## Every file extension that can be made destructible: Godot's own list of scene and mesh formats (so a
## format added by an importer plugin works too) plus the usual model types.
static func source_extensions() -> PackedStringArray:
	if _ext_cache.is_empty():
		var seen := {}
		for e in SOURCE_EXTS:
			seen[e] = true
		for t in ["PackedScene", "Mesh"]:
			for e in ResourceLoader.get_recognized_extensions_for_type(t):
				seen[String(e).to_lower()] = true
		_ext_cache = PackedStringArray(seen.keys())
	return _ext_cache


static func is_source_file(path: String) -> bool:
	var ext := path.get_extension().to_lower()
	if ext == "":
		return false
	if SOURCE_EXTS.has(ext) or source_extensions().has(ext):
		# .res/.tres can be anything: only offer real meshes and scenes.
		if ext in ["res", "tres"] and ResourceLoader.exists(path):
			var t := _res_type(path)
			return t == "" or ClassDB.is_parent_class(t, "Mesh") or ClassDB.is_parent_class(t, "PackedScene")
		return true
	return false


static func _res_type(path: String) -> String:
	if Engine.is_editor_hint():
		var fs := EditorInterface.get_resource_filesystem()
		if fs:
			return fs.get_file_type(path)
	return ""


static func find_destructible(n: Node) -> Destructible3D:
	if n is Destructible3D:
		return n
	if n == null:
		return null
	for c in n.get_children():
		if c is Destructible3D:
			return c
	return null


static func find_destructible_part(n: Node) -> DestructiblePart3D:
	if n is DestructiblePart3D:
		return n
	if n is BoneAttachment3D:
		for c in n.get_children():
			if c is DestructiblePart3D:
				return c
	return null


static func _skeleton_for(n: Node) -> Skeleton3D:
	if n is Skeleton3D:
		return n
	if n is BoneAttachment3D:
		var ba := n as BoneAttachment3D
		if ba.get_use_external_skeleton():
			return ba.get_node_or_null(ba.get_external_skeleton()) as Skeleton3D
		return ba.get_parent() as Skeleton3D
	if n is MeshInstance3D:
		return mesh_skeleton(n as MeshInstance3D)
	if n is DestructiblePart3D:
		return _skeleton_for(n.get_parent())
	return null


static func skinned_meshes(sk: Skeleton3D) -> Array:
	var out: Array = []
	var root := sk.owner if sk.owner else sk.get_parent()
	if root == null:
		root = sk
	for mi in root.find_children("*", "MeshInstance3D", true, false):
		var m := mi as MeshInstance3D
		if m.mesh != null and mesh_skeleton(m) == sk:
			out.append(m)
	return out


## The Skeleton3D a mesh is skinned to. An empty skeleton path means "the parent" when the parent is a
## skeleton (how imported characters and some Godot versions save it).
static func mesh_skeleton(m: MeshInstance3D) -> Skeleton3D:
	if not m.skeleton.is_empty():
		var s := m.get_node_or_null(m.skeleton) as Skeleton3D
		if s:
			return s
	if m.skin != null or _has_bone_arrays(m.mesh):
		return m.get_parent() as Skeleton3D
	return null


static func _has_bone_arrays(mesh: Mesh) -> bool:
	if mesh == null:
		return false
	for s in mesh.get_surface_count():
		if mesh is ArrayMesh and ((mesh as ArrayMesh).surface_get_format(s) & Mesh.ARRAY_FORMAT_BONES):
			return true
	return false


static func is_skinned(mi: MeshInstance3D) -> bool:
	return mi.mesh != null and mesh_skeleton(mi) != null


static func _scene_dir(n: Node) -> String:
	var root := n.owner if n.owner else n
	if root.scene_file_path != "":
		return root.scene_file_path.get_base_dir()
	var ed := EditorInterface.get_edited_scene_root() if Engine.is_editor_hint() else null
	if ed and ed.scene_file_path != "":
		return ed.scene_file_path.get_base_dir()
	return "res://"


static func _settings_from_dict(bs: Dictionary) -> Dictionary:
	var s := {}
	for k in bs:
		var v = bs[k]
		if k == "impact_point" and v is Array and v.size() == 3:
			v = Vector3(v[0], v[1], v[2])
		elif k == "interior_material" and v is String:
			v = load(v) if v != "" and ResourceLoader.exists(v) else null
		s[k] = v
	return s


# ---------------------------------------------------------------------------
# Saving
# ---------------------------------------------------------------------------

## Output folder: <source folder>/<name>_destructible/
static func output_dir(src: Dictionary) -> String:
	if src.kind == Kind.REBAKE and src.get("data_path", "") != "":
		return src.data_path.get_base_dir()
	var base: String = src.dir
	if src.get("mesh_path", "") != "" and not String(src.mesh_path).contains("::"):
		base = String(src.mesh_path).get_base_dir()
	elif src.kind == Kind.FILE:
		base = String(src.path).get_base_dir()
	return base.path_join("%s_destructible" % src.name)


## Keeps a copy of the source mesh next to the bake so re-baking always works.
static func ensure_source_mesh(src: Dictionary, dir: String) -> String:
	var p: String = src.get("mesh_path", "")
	if p != "" and not p.contains("::") and ResourceLoader.exists(p):
		return p
	if src.kind == Kind.REBAKE:
		return src.settings.get("source_mesh_path", "")
	# Merge all entries into one mesh in the source space.
	var st := SurfaceTool.new()
	var out := ArrayMesh.new()
	for e in src.entries:
		var mesh: Mesh = e[0]
		var xf: Transform3D = e[1]
		var ov: Array = e[2]
		for s in mesh.get_surface_count():
			st.clear()
			st.create_from(mesh, s)
			var arr := st.commit_to_arrays()
			if xf != Transform3D.IDENTITY:
				var v: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
				for i in v.size():
					v[i] = xf * v[i]
				arr[Mesh.ARRAY_VERTEX] = v
				if arr[Mesh.ARRAY_NORMAL] != null:
					var nb := xf.basis.inverse().transposed()
					var nn: PackedVector3Array = arr[Mesh.ARRAY_NORMAL]
					for i in nn.size():
						nn[i] = (nb * nn[i]).normalized()
					arr[Mesh.ARRAY_NORMAL] = nn
				arr[Mesh.ARRAY_TANGENT] = null
			arr[Mesh.ARRAY_BONES] = null
			arr[Mesh.ARRAY_WEIGHTS] = null
			out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			var m: Material = ov[s] if s < ov.size() and ov[s] != null else mesh.surface_get_material(s)
			out.surface_set_material(out.get_surface_count() - 1, m)
	var path := dir.path_join("source_mesh.res")
	_save(out, path)
	return path


## Writes the bake files. Returns the data path ("" on failure).
## Files: <name>_data.res (graph + piece meshes/shapes), pieces.res,
## intact.res, <name>_graph.json and (not for parts) <name>.tscn.
static func save_outputs(data: DestructibleData, src: Dictionary, dir: String, scene_settings: Dictionary) -> Dictionary:
	var out := {"ok": false, "data_path": "", "scene_path": "", "error": ""}
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var nm: String = src.name
	var data_path := dir.path_join("%s_data.res" % nm)
	# Sub-resources as their own files so they are easy to find and reuse.
	if data.pieces_mesh:
		_save(data.pieces_mesh, dir.path_join("pieces.res"))
	if data.intact:
		_save(data.intact, dir.path_join("intact.res"))
	var err := _save(data, data_path)
	if err != OK:
		out.error = "Couldn't save %s (error %d)." % [data_path, err]
		return out
	var f := FileAccess.open(dir.path_join("%s_graph.json" % nm), FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(data.to_graph_dict(), "\t"))
		f.close()
	out.data_path = data_path
	if data.preset != DestructibleData.Preset.CHARACTER_PART:
		var scene_path := dir.path_join("%s.tscn" % nm)
		var root := build_scene_root(data, nm, scene_settings)
		var ps := PackedScene.new()
		var perr := ps.pack(root)
		root.free()
		if perr != OK:
			out.error = "Couldn't pack the scene (error %d)." % perr
			return out
		err = _save(ps, scene_path)
		if err != OK:
			out.error = "Couldn't save %s (error %d)." % [scene_path, err]
			return out
		out.scene_path = scene_path
	out.ok = true
	return out


static func _save(res: Resource, path: String) -> int:
	# take_over_path makes already-open scenes see the new version (clean re-bake).
	res.take_over_path(path)
	return ResourceSaver.save(res, path)


## The node tree saved into <name>.tscn.
static func build_scene_root(data: DestructibleData, nm: String, s: Dictionary) -> Node3D:
	var d := Destructible3D.new()
	_apply_node_settings(d, s)
	d.data = data
	if data.preset == DestructibleData.Preset.RIGID:
		var body := RigidBody3D.new()
		body.name = nm
		# One convex shape per piece (not one hull round the whole object, which is much bigger than a
		# chair, an L-shaped crate or a gun). The runtime turns each off as its piece breaks.
		for i in data.piece_count():
			var cs := CollisionShape3D.new()
			cs.name = "Piece%d" % i
			cs.shape = data.piece_shapes[i]
			cs.position = data.piece_centers[i]
			body.add_child(cs)
			cs.owner = body
		d.name = "Destructible"
		d.physics_mode = Destructible3D.PhysicsMode.RIGID_PARENT
		body.mass = maxf(0.5, data.bounds.get_volume() * 400.0)
		body.add_child(d)
		d.owner = body
		return body
	d.name = nm
	d.physics_mode = Destructible3D.PhysicsMode.STATIC
	return d


static func _apply_node_settings(d: Node, s: Dictionary) -> void:
	for k in ["break_on_explosions", "break_on_hits", "hp_per_piece", "support_collapse", "debris_max", "broken_pieces", "network_mode"]:
		if s.has(k):
			d.set(k, s[k])


# ---------------------------------------------------------------------------
# Scene changes (undoable)
# ---------------------------------------------------------------------------

## Replaces `old` with an instance of the baked scene.
static func replace_with_scene(old: Node3D, scene_path: String, undo: EditorUndoRedoManager, helper: Object) -> Node:
	var root := EditorInterface.get_edited_scene_root()
	var parent := old.get_parent()
	if parent == null or root == null:
		return null
	if old == root:
		return null
	var ps: PackedScene = load(scene_path)
	var inst := ps.instantiate(PackedScene.GEN_EDIT_STATE_INSTANCE) as Node3D
	inst.name = old.name
	inst.transform = old.transform
	var idx := old.get_index()
	var owners := _owner_map(old)
	undo.create_action("Make Destructible: %s" % old.name, UndoRedo.MERGE_DISABLE, root)
	undo.add_do_method(parent, "remove_child", old)
	undo.add_do_method(parent, "add_child", inst, true)
	undo.add_do_method(parent, "move_child", inst, idx)
	undo.add_do_method(helper, "_dm_set_owner", inst, root)
	undo.add_do_method(EditorInterface.get_selection(), "clear")
	undo.add_do_method(EditorInterface.get_selection(), "add_node", inst)
	undo.add_undo_method(parent, "remove_child", inst)
	undo.add_undo_method(parent, "add_child", old, true)
	undo.add_undo_method(parent, "move_child", old, idx)
	undo.add_undo_method(helper, "_dm_restore_owners", old, owners)
	undo.add_undo_method(EditorInterface.get_selection(), "clear")
	undo.add_undo_method(EditorInterface.get_selection(), "add_node", old)
	undo.add_do_reference(inst)
	undo.add_undo_reference(old)
	undo.commit_action()
	return inst


## Adds a DestructiblePart3D (under a BoneAttachment3D) for a character bone.
static func add_part(sk: Skeleton3D, bone: String, data_path: String, existing_part: Node, undo: EditorUndoRedoManager, helper: Object, settings: Dictionary) -> Node:
	var root := EditorInterface.get_edited_scene_root()
	var data: DestructibleData = load(data_path)
	if existing_part != null and is_instance_valid(existing_part):
		undo.create_action("Re-bake Destructible Part", UndoRedo.MERGE_DISABLE, root)
		undo.add_do_property(existing_part, "data", data)
		undo.add_undo_property(existing_part, "data", existing_part.data)
		undo.commit_action()
		return existing_part
	var ba: BoneAttachment3D = null
	for c in sk.get_children():
		if c is BoneAttachment3D and (c as BoneAttachment3D).bone_name == bone:
			ba = c
			break
	var new_ba := ba == null
	if new_ba:
		ba = BoneAttachment3D.new()
		ba.name = "%sAttachment" % bone.validate_node_name()
		ba.bone_name = bone
	var part := DestructiblePart3D.new()
	part.name = "Destructible%s" % bone.validate_node_name().capitalize().replace(" ", "")
	part.data = data
	part.bone_name = bone
	if settings.has("debris_max"):
		part.debris_max = maxi(int(settings.debris_max), 1) * 2
	if settings.has("network_mode"):
		part.network_mode = settings.network_mode
	undo.create_action("Make Destructible Part: %s" % bone, UndoRedo.MERGE_DISABLE, root)
	if new_ba:
		undo.add_do_method(sk, "add_child", ba, true)
		undo.add_do_method(helper, "_dm_set_owner", ba, root)
		undo.add_do_reference(ba)
		undo.add_undo_method(sk, "remove_child", ba)
	undo.add_do_method(ba, "add_child", part, true)
	undo.add_do_method(helper, "_dm_set_owner", part, root)
	undo.add_do_method(EditorInterface.get_selection(), "clear")
	undo.add_do_method(EditorInterface.get_selection(), "add_node", part)
	undo.add_do_reference(part)
	undo.add_undo_method(ba, "remove_child", part)
	undo.commit_action()
	return part


static func _owner_map(n: Node) -> Array:
	var out: Array = []
	_collect_owners(n, n, out)
	return out


static func _collect_owners(base: Node, n: Node, out: Array) -> void:
	out.append([base.get_path_to(n), n.owner])
	for c in n.get_children():
		_collect_owners(base, c, out)
