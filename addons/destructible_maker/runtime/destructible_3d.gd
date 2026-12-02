@tool
@icon("res://addons/destructible_maker/icons/destructible_3d.svg")
class_name Destructible3D
extends Node3D
## A baked object that breaks into pieces with no in-game mesh building.
##
## Made by right-clicking a mesh and choosing "Make Destructible". The basic use
## needs no code: anything that calls DestructionServer.explode() (or this node's
## explode()) breaks it. All pieces live in one mesh; a small mask texture hides
## broken pieces, so a blast only flips texels and updates the texture once.

## Emitted with the ids of every piece that broke in one go (blast + collapse).
signal pieces_broken(ids: PackedStringArray)
## Emitted once when the last piece breaks.
signal fully_destroyed()

enum NetworkMode { OFF, HOST, CLIENT }
## What happens to broken pieces.
enum BrokenPieces {
	FALL_THEN_VANISH, ## They fall and tumble, then vanish after debris_life seconds.
	FALL_AND_STAY, ## They fall and stay on the ground as solid rubble.
	VANISH, ## They vanish at once (no falling pieces).
}
enum PhysicsMode {
	STATIC, ## One StaticBody3D per section (buildings, walls).
	RIGID_PARENT, ## The parent RigidBody3D collides; pieces only become debris (crates).
	NONE, ## No collision.
}

## The baked pieces. Made by the Bake button.
@export var data: DestructibleData:
	set(v):
		data = v
		if is_inside_tree():
			_rebuild()

@export_group("Breaking")
## Explosions break this object.
@export var break_on_explosions := true
## Hits (damage_at) break pieces once their HP runs out.
@export var break_on_hits := true
## Health of each piece for damage_at(). 0 = any hit breaks the piece.
@export var hp_per_piece := 30.0
## Pieces that lose their connection to the ground fall too.
@export var support_collapse := true
## Rigid objects: break everything once this share of pieces is gone.
@export_range(0.0, 1.0) var rigid_break_all_at := 0.5

@export_group("Debris")
## What broken pieces do: fall then vanish, fall and stay as solid rubble, or vanish at once.
@export var broken_pieces: BrokenPieces = BrokenPieces.FALL_THEN_VANISH
## Fall and stay: most rubble pieces kept for this object (the oldest go first).
@export_range(0, 2000) var rubble_max := 200
## Most debris chunks spawned by one blast.
@export_range(0, 64) var debris_max := 6
## Seconds a debris chunk lives.
@export var debris_life := 3.6
## Optional effect spawned once per blast (particles, sound...). Capped by the server.
@export var shatter_fx: PackedScene

@export_group("Physics")
@export var physics_mode: PhysicsMode = PhysicsMode.STATIC
@export_flags_3d_physics var collision_layer := 1
@export_flags_3d_physics var collision_mask := 1

@export_group("Multiplayer")
## Off: everything local. Host: this peer decides breaks and sends them.
## Client: ignores local blasts and applies what the host sends.
@export var network_mode: NetworkMode = NetworkMode.OFF

var _alive := PackedByteArray()
var _hp := PackedFloat32Array()
var _section_active := PackedByteArray()
var _alive_count := 0
var _index_of := {}
var _mask_img: Image
var _mask_tex: ImageTexture
var _pieces_mi: MeshInstance3D
var _intact_mis: Array[MeshInstance3D] = []
var _shapes: Array[CollisionShape3D] = []
var _bodies: Array[StaticBody3D] = []
var _built := false
var _rubble: StaticBody3D
var _rubble_items: Array = []          # {id, piece, xf, mi (until merged), cs}
var _rubble_mi: MeshInstance3D
var _rubble_next_id := 0
var _rubble_dirty := false
var _rubble_merge_at := 0
var _rubble_task := -1
var _rubble_job: Dictionary = {}
var _drop_queue := PackedInt32Array()
var _destroyed_emitted := false

static var _last_blast_usec := 0


func _ready() -> void:
	set_process(false)
	_rebuild()


func _enter_tree() -> void:
	if not Engine.is_editor_hint():
		var srv := _server()
		if srv:
			srv.register(self)


func _exit_tree() -> void:
	if _rubble_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_rubble_task)
		_rubble_task = -1
	if not Engine.is_editor_hint():
		var srv := _server()
		if srv:
			srv.unregister(self)


func _server() -> Node:
	if not is_inside_tree():
		return null
	var srv := get_tree().root.get_node_or_null("DestructionServer")
	if srv == null:
		srv = load("res://addons/destructible_maker/runtime/destruction_server.gd").new()
		srv.name = "DestructionServer"
		get_tree().root.add_child.call_deferred(srv)
	return srv


func _clear_built() -> void:
	var p := get_parent()
	if p is RigidBody3D:
		for c in p.get_children(true):
			if c.has_meta("_dm_internal"):
				p.remove_child(c)
				c.queue_free()
	for c in get_children(true):
		if c.has_meta("_dm_internal"):
			remove_child(c)
			c.queue_free()
	_intact_mis.clear()
	_rubble = null
	_rubble_mi = null
	_rubble_items.clear()
	_shapes.clear()
	_bodies.clear()
	_pieces_mi = null
	_built = false


func _rebuild() -> void:
	_clear_built()
	if data == null or data.piece_count() == 0:
		return
	var n := data.piece_count()
	_alive.resize(n)
	_alive.fill(1)
	_hp.resize(n)
	_hp.fill(hp_per_piece)
	_section_active.resize(data.section_count)
	_section_active.fill(0)
	_alive_count = n
	_destroyed_emitted = false
	_index_of.clear()
	for i in n:
		_index_of[data.piece_ids[i]] = i
	# Intact surface, one node per section.
	if data.intact:
		for s in data.intact.meshes.size():
			var mi := MeshInstance3D.new()
			mi.name = "Intact%d" % s
			mi.mesh = data.intact.meshes[s]
			_add_internal(mi)
			_intact_mis.append(mi)
	if Engine.is_editor_hint():
		return # the editor only shows the intact surface
	# Pieces mesh: always drawn, hidden pieces collapse in the vertex shader.
	# Keeping it visible also compiles its shader at load (no first-blast hitch).
	_mask_img = Image.create(data.mask_width, data.mask_height, false, Image.FORMAT_R8)
	_mask_img.fill(Color(0, 0, 0))
	_mask_tex = ImageTexture.create_from_image(_mask_img)
	_pieces_mi = MeshInstance3D.new()
	_pieces_mi.name = "Pieces"
	_pieces_mi.mesh = data.pieces_mesh
	_pieces_mi.custom_aabb = data.bounds.grow(0.05)
	if data.pieces_mesh:
		for s in data.pieces_mesh.get_surface_count():
			var m := data.pieces_mesh.surface_get_material(s)
			if m is ShaderMaterial:
				var own := (m as ShaderMaterial).duplicate() as ShaderMaterial
				own.set_shader_parameter("dm_piece_mask", _mask_tex)
				own.set_shader_parameter("dm_mask_width", data.mask_width)
				_pieces_mi.set_surface_override_material(s, own)
	_add_internal(_pieces_mi)
	# Collision: one StaticBody3D per section, one shape per piece. Exact shapes (the piece's own
	# triangles) when the bake made them, so nothing blocks where nothing is drawn.
	var exact := data.piece_static_shapes.size() == n
	if physics_mode == PhysicsMode.STATIC:
		_shapes.resize(n)
		for s in data.section_count:
			var body := StaticBody3D.new()
			body.name = "Section%d" % s
			body.collision_layer = collision_layer
			body.collision_mask = collision_mask
			body.set_meta("destructible", self)
			for k in range(data.section_offsets[s], data.section_offsets[s + 1]):
				var i := data.section_list[k]
				var cs := CollisionShape3D.new()
				cs.shape = data.piece_static_shapes[i] if exact else data.piece_shapes[i]
				cs.position = data.piece_centers[i]
				body.add_child(cs)
				_shapes[i] = cs
			_add_internal(body)
			_bodies.append(body)
	elif physics_mode == PhysicsMode.RIGID_PARENT and get_parent() is RigidBody3D:
		# One convex shape per piece on the body, so a crate with a corner shot off has no collision
		# where the corner was. (The single "Hull" shape is only for the editor.)
		_shapes.resize(n)
		_build_rigid_shapes.call_deferred()
	_built = true


func _build_rigid_shapes() -> void:
	var body := get_parent() as RigidBody3D
	if body == null or data == null:
		return
	# Baked scenes already hold "Piece<i>" shapes; older bakes have one "Hull", replaced here.
	var baked := {}
	for c in body.get_children():
		if c is CollisionShape3D and not c.has_meta("_dm_internal"):
			var nm := String(c.name)
			if nm.begins_with("Piece") and nm.substr(5).is_valid_int():
				baked[int(nm.substr(5))] = c
			else:
				(c as CollisionShape3D).disabled = true
	for i in data.piece_count():
		if baked.has(i):
			_shapes[i] = baked[i]
			(baked[i] as CollisionShape3D).disabled = _alive[i] == 0
			continue
		var cs := CollisionShape3D.new()
		cs.name = "DMPiece%d" % i
		cs.shape = data.piece_shapes[i]
		cs.transform = transform * Transform3D(Basis(), data.piece_centers[i])
		cs.disabled = _alive[i] == 0
		cs.set_meta("_dm_internal", true)
		body.add_child(cs, false, Node.INTERNAL_MODE_BACK)
		_shapes[i] = cs


func _add_internal(n: Node) -> void:
	n.set_meta("_dm_internal", true)
	add_child(n, false, Node.INTERNAL_MODE_BACK)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

## Breaks pieces near a world position. radius <= 0 uses 4 + 2.5 * power.
## Returns the ids of all pieces that broke (including collapsed ones).
func explode(world_pos: Vector3, radius: float, power := 1.0) -> PackedStringArray:
	if not _built or not break_on_explosions or network_mode == NetworkMode.CLIENT:
		return PackedStringArray()
	var t0 := Time.get_ticks_usec()
	if radius <= 0.0:
		radius = 4.0 + 2.5 * power
	var inv := global_transform.affine_inverse()
	var local := inv * world_pos
	var sc := global_transform.basis.get_scale()
	var r := radius / maxf((absf(sc.x) + absf(sc.y) + absf(sc.z)) / 3.0, 1e-6)
	var hits := PackedInt32Array()
	if not data.bounds.grow(r).has_point(local):
		return PackedStringArray()
	var r_in := r * 0.55
	var r2 := r * r
	var r_in2 := r_in * r_in
	for s in data.section_count:
		var sab := data.get_section_aabb(s)
		if _aabb_dist2(sab, local) > r2:
			continue
		for k in range(data.section_offsets[s], data.section_offsets[s + 1]):
			var i := data.section_list[k]
			if _alive[i] == 0:
				continue
			var d2 := data.piece_centers[i].distance_squared_to(local)
			if d2 <= r_in2:
				hits.append(i)
			elif d2 <= r2:
				var t := (sqrt(d2) / r - 0.55) / 0.45
				if _hash01(data.piece_ids[i]) >= t:
					hits.append(i)
	var ids := _apply_breaks(hits, local, power, true, true, true)
	_last_blast_usec = Time.get_ticks_usec() - t0
	return ids


## Breaks the given pieces by id (and whatever loses support).
func break_pieces(ids: PackedStringArray, play_fx := true) -> void:
	if not _built:
		return
	var idx := PackedInt32Array()
	for id in ids:
		if _index_of.has(id):
			idx.append(_index_of[id])
	var c := Vector3.ZERO
	for i in idx:
		c += data.piece_centers[i]
	if not idx.is_empty():
		c /= idx.size()
	_apply_breaks(idx, c, 1.0, network_mode != NetworkMode.CLIENT, play_fx, true)


## Damages the piece nearest to a world position. It breaks when its HP runs out.
func damage_at(world_pos: Vector3, amount: float) -> PackedStringArray:
	if not _built or not break_on_hits or network_mode == NetworkMode.CLIENT:
		return PackedStringArray()
	var local := global_transform.affine_inverse() * world_pos
	var best := -1
	var best_d := INF
	var sc := global_transform.basis.get_scale()
	var reach := 0.5 / maxf((absf(sc.x) + absf(sc.y) + absf(sc.z)) / 3.0, 1e-6)
	var reach2 := reach * reach
	for s in data.section_count:
		if _aabb_dist2(data.get_section_aabb(s), local) > reach2:
			continue
		for k in range(data.section_offsets[s], data.section_offsets[s + 1]):
			var i := data.section_list[k]
			if _alive[i] == 0:
				continue
			var d := _aabb_dist2(data.get_piece_aabb(i), local)
			if d < best_d:
				best_d = d
				best = i
	if best < 0 or best_d > reach2:
		return PackedStringArray()
	_hp[best] -= amount
	if _hp[best] > 0.0 and hp_per_piece > 0.0:
		return PackedStringArray()
	return _apply_breaks(PackedInt32Array([best]), local, maxf(amount / 50.0, 0.3), true, true, true)


## Applies a list of broken ids from the host (or a save game). No collapse is
## computed here: the list already holds everything that fell.
## play_fx = false for late joiners and loading (no debris burst).
func apply_state(ids: PackedStringArray, play_fx := true) -> void:
	if not _built:
		return
	var idx := PackedInt32Array()
	for id in ids:
		var i: int = _index_of.get(id, -1)
		if i >= 0 and _alive[i] == 1:
			idx.append(i)
	if idx.is_empty():
		return
	var c := Vector3.ZERO
	for i in idx:
		c += data.piece_centers[i]
	c /= idx.size()
	_apply_breaks(idx, c, 1.0, false, play_fx, false)


## Ids of every broken piece (send this to late joiners).
func get_destroyed() -> PackedStringArray:
	var out := PackedStringArray()
	if not _built:
		return out
	for i in _alive.size():
		if _alive[i] == 0:
			out.append(data.piece_ids[i])
	return out


## Puts every piece back.
func reset() -> void:
	if not _built or data == null:
		return
	_alive.fill(1)
	_hp.fill(hp_per_piece)
	_section_active.fill(0)
	_alive_count = data.piece_count()
	_destroyed_emitted = false
	for mi in _intact_mis:
		mi.visible = true
	if _mask_img:
		_mask_img.fill(Color(0, 0, 0))
		_mask_tex.update(_mask_img)
	for cs in _shapes:
		if cs:
			cs.set_deferred("disabled", false)
	clear_rubble()
	if network_mode == NetworkMode.HOST:
		var srv := _server()
		if srv and srv.has_method("net_send_reset"):
			srv.net_send_reset(self)


## Removes the rubble left by "Fall and stay".
func clear_rubble() -> void:
	if _rubble and is_instance_valid(_rubble):
		_rubble.queue_free()
	_rubble = null
	_rubble_mi = null
	_rubble_items.clear()
	_rubble_dirty = false
	_drop_queue.clear()


## Keeps a piece as solid rubble at `xf` (world space, may include scale). Used by "Fall and stay".
## Collision is added at once. The look is merged into one mesh per material on a worker thread
## shortly after (so 200 rubble pieces cost one or two draw calls); until then the piece is drawn alone.
func add_rubble(mesh: Mesh, shape: Shape3D, xf: Transform3D, piece := -1) -> void:
	if rubble_max <= 0 or not is_inside_tree() or mesh == null:
		return
	if _rubble == null or not is_instance_valid(_rubble):
		_rubble = StaticBody3D.new()
		_rubble.name = "Rubble"
		_rubble.top_level = true
		_rubble.collision_layer = collision_layer
		_rubble.collision_mask = 0
		_add_internal(_rubble)
		_rubble.global_transform = Transform3D.IDENTITY
		_rubble_mi = MeshInstance3D.new()
		_rubble_mi.name = "Merged"
		_rubble.add_child(_rubble_mi)
		_rubble_items.clear()
	while _rubble_items.size() >= rubble_max:
		var old: Dictionary = _rubble_items.pop_front()
		for k in ["mi", "cs"]:
			if old.get(k) and is_instance_valid(old[k]):
				old[k].queue_free()
		_rubble_dirty = true
	if piece < 0:
		piece = data.piece_meshes.find(mesh) if data else -1
	var item := {"id": _rubble_next_id, "piece": piece, "xf": xf}
	_rubble_next_id += 1
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.transform = xf
	_rubble.add_child(mi)
	item["mi"] = mi
	if shape:
		var cs := CollisionShape3D.new()
		cs.shape = shape
		cs.transform = xf
		_rubble.add_child(cs)
		item["cs"] = cs
	_rubble_items.append(item)
	if piece >= 0 and piece < data.piece_surfaces.size():
		_rubble_dirty = true
		_rubble_merge_at = Time.get_ticks_msec() + 400
		set_process(true)


func _process(_delta: float) -> void:
	if not _drop_queue.is_empty():
		_drop_some()
	if _rubble_task >= 0:
		if not WorkerThreadPool.is_task_completed(_rubble_task):
			return
		WorkerThreadPool.wait_for_task_completion(_rubble_task)
		_rubble_task = -1
		_apply_rubble_merge()
	if _rubble_dirty and Time.get_ticks_msec() >= _rubble_merge_at:
		_start_rubble_merge()
	if _rubble_task < 0 and not _rubble_dirty and _drop_queue.is_empty():
		set_process(false)


func _start_rubble_merge() -> void:
	_rubble_dirty = false
	if data == null or _rubble == null or not is_instance_valid(_rubble):
		return
	var list: Array = []
	for it: Dictionary in _rubble_items:
		if it.piece >= 0 and it.piece < data.piece_surfaces.size():
			list.append([it.id, data.piece_surfaces[it.piece], it.xf])
	var job := {"list": list, "out": {}, "ids": {}}
	_rubble_job = job
	_rubble_task = WorkerThreadPool.add_task(_merge_rubble.bind(job), false, "Destructible rubble merge")


## Worker thread: one set of arrays per material slot, every piece moved to where it lies.
static func _merge_rubble(job: Dictionary) -> void:
	var out: Dictionary = job.out
	for e in job.list:
		job.ids[e[0]] = true
		var xf: Transform3D = e[2]
		var nb := xf.basis.inverse().transposed()
		for sv in e[1]:
			var slot: int = sv[0]
			var a: Array = sv[1]
			var src_v: PackedVector3Array = a[Mesh.ARRAY_VERTEX]
			if not out.has(slot):
				out[slot] = {"v": PackedVector3Array(), "n": PackedVector3Array(), "t": PackedFloat32Array(), "uv": PackedVector2Array(), "c": PackedColorArray(), "i": PackedInt32Array(), "has_c": a[Mesh.ARRAY_COLOR] != null}
			var o: Dictionary = out[slot]
			var base: int = (o.v as PackedVector3Array).size()
			var nv := src_v.size()
			var v: PackedVector3Array = o.v
			var n: PackedVector3Array = o.n
			var t: PackedFloat32Array = o.t
			var uv: PackedVector2Array = o.uv
			# Let go of the dictionary's copy so appends don't copy the whole array each time.
			o.v = PackedVector3Array()
			o.n = PackedVector3Array()
			o.t = PackedFloat32Array()
			o.uv = PackedVector2Array()
			var src_n: PackedVector3Array = a[Mesh.ARRAY_NORMAL] if a[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
			var src_t: PackedFloat32Array = a[Mesh.ARRAY_TANGENT] if a[Mesh.ARRAY_TANGENT] != null else PackedFloat32Array()
			var src_uv: PackedVector2Array = a[Mesh.ARRAY_TEX_UV] if a[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
			for k in nv:
				v.append(xf * src_v[k])
				n.append((nb * src_n[k]).normalized() if k < src_n.size() else Vector3.UP)
				if k * 4 + 3 < src_t.size():
					var tv := (xf.basis * Vector3(src_t[k * 4], src_t[k * 4 + 1], src_t[k * 4 + 2])).normalized()
					t.append_array([tv.x, tv.y, tv.z, src_t[k * 4 + 3]])
				else:
					t.append_array([1.0, 0.0, 0.0, 1.0])
				uv.append(src_uv[k] if k < src_uv.size() else Vector2.ZERO)
			if o.has_c:
				var cc: PackedColorArray = o.c
				o.c = PackedColorArray()
				var src_c: PackedColorArray = a[Mesh.ARRAY_COLOR] if a[Mesh.ARRAY_COLOR] != null else PackedColorArray()
				for k in nv:
					cc.append(src_c[k] if k < src_c.size() else Color.WHITE)
				o.c = cc
			var idx: PackedInt32Array = o.i
			o.i = PackedInt32Array()
			if a[Mesh.ARRAY_INDEX] != null:
				for q in (a[Mesh.ARRAY_INDEX] as PackedInt32Array):
					idx.append(base + q)
			else:
				for k in nv:
					idx.append(base + k)
			o.v = v
			o.n = n
			o.t = t
			o.uv = uv
			o.i = idx


func _apply_rubble_merge() -> void:
	var job := _rubble_job
	_rubble_job = {}
	if job.is_empty() or _rubble == null or not is_instance_valid(_rubble) or not is_instance_valid(_rubble_mi):
		return
	var am := ArrayMesh.new()
	for slot in job.out:
		var o: Dictionary = job.out[slot]
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = o.v
		arr[Mesh.ARRAY_NORMAL] = o.n
		arr[Mesh.ARRAY_TANGENT] = o.t
		arr[Mesh.ARRAY_TEX_UV] = o.uv
		if o.has_c:
			arr[Mesh.ARRAY_COLOR] = o.c
		arr[Mesh.ARRAY_INDEX] = o.i
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		if slot < data.piece_materials.size():
			am.surface_set_material(am.get_surface_count() - 1, data.piece_materials[slot])
	_rubble_mi.mesh = am
	# The merged mesh now draws these pieces: drop their single-piece instances.
	for it: Dictionary in _rubble_items:
		if job.ids.has(it.id) and it.get("mi") and is_instance_valid(it.mi):
			it.mi.queue_free()
			it.erase("mi")


func get_rubble_count() -> int:
	return _rubble_items.size()


## Pieces that didn't get a falling body drop straight down onto whatever is under them.
## Queued and done a few per frame, so a big collapse never makes one slow frame.
func _drop_rubble(pieces: PackedInt32Array) -> void:
	_drop_queue.append_array(pieces)
	if _drop_queue.size() > rubble_max:
		_drop_queue = _drop_queue.slice(_drop_queue.size() - rubble_max)
	set_process(true)


const DROPS_PER_FRAME := 8


func _drop_some() -> void:
	if not is_inside_tree() or data == null:
		_drop_queue.clear()
		return
	var pieces := _drop_queue.slice(0, DROPS_PER_FRAME)
	_drop_queue = _drop_queue.slice(pieces.size())
	var space := get_world_3d().direct_space_state
	var exclude: Array[RID] = []
	if get_parent() is CollisionObject3D:
		exclude.append((get_parent() as CollisionObject3D).get_rid())
	for k in pieces.size():
		var i := pieces[k]
		var xf := global_transform * Transform3D(Basis(), data.piece_centers[i])
		var lowest := INF
		var ab := data.piece_meshes[i].get_aabb() if data.piece_meshes[i] else AABB()
		for c in 8:
			lowest = minf(lowest, (xf.basis * ab.get_endpoint(c)).y)
		var q := PhysicsRayQueryParameters3D.create(xf.origin, xf.origin + Vector3.DOWN * 500.0, collision_mask)
		q.exclude = exclude
		var hit := space.intersect_ray(q)
		if hit:
			xf.origin.y = (hit.position as Vector3).y - lowest  # bottom resting on what it hit
		add_rubble(data.piece_meshes[i], data.piece_shapes[i], xf, i)


func is_piece_alive(id: String) -> bool:
	var i: int = _index_of.get(id, -1)
	return i >= 0 and _alive[i] == 1


func get_alive_count() -> int:
	return _alive_count


## Time the last explode() call took on the CPU, in microseconds.
static func get_last_blast_usec() -> int:
	return _last_blast_usec


## World-space bounds, for broadphase.
func get_world_aabb() -> AABB:
	if data == null:
		return AABB()
	return global_transform * data.bounds


# ---------------------------------------------------------------------------
# Internals
# ---------------------------------------------------------------------------

static func _aabb_dist2(ab: AABB, p: Vector3) -> float:
	var q := p.clamp(ab.position, ab.end)
	return q.distance_squared_to(p)


## Deterministic 0..1 value per piece id (FNV-1a). Same on every machine.
static func _hash01(id: String) -> float:
	var h := 2166136261
	for b in id.to_utf8_buffer():
		h = ((h ^ b) * 16777619) & 0xFFFFFFFF
	return float(h & 0xFFFFFF) / float(0x1000000)


static func _should_break(id: String, dist: float, radius: float) -> bool:
	if dist <= radius * 0.55:
		return true
	if dist > radius:
		return false
	return _hash01(id) >= (dist / radius - 0.55) / 0.45


func _apply_breaks(hits: PackedInt32Array, origin_local: Vector3, power: float, cascade: bool, play_fx: bool, broadcast: bool) -> PackedStringArray:
	var broken := PackedInt32Array()
	for i in hits:
		if _alive[i] == 1:
			_alive[i] = 0
			broken.append(i)
	if broken.is_empty():
		return PackedStringArray()
	var direct_count := broken.size()
	if cascade and support_collapse and physics_mode == PhysicsMode.STATIC:
		broken.append_array(_support_check())
	# Rigid objects come apart once enough is gone.
	var rigid_parent := get_parent() as RigidBody3D if physics_mode == PhysicsMode.RIGID_PARENT else null
	if rigid_parent and cascade:
		var gone := data.piece_count() - (_alive_count - broken.size())
		if float(gone) / data.piece_count() >= rigid_break_all_at:
			for i in data.piece_count():
				if _alive[i] == 1:
					_alive[i] = 0
					broken.append(i)
	_alive_count -= broken.size()
	# Visuals: activate touched sections, clear broken texels, one texture update.
	for i in broken:
		var s := data.piece_sections[i]
		if _section_active[s] == 0:
			_section_active[s] = 1
			if s < _intact_mis.size():
				_intact_mis[s].visible = false
			for k in range(data.section_offsets[s], data.section_offsets[s + 1]):
				var j := data.section_list[k]
				if _alive[j] == 1:
					_set_texel(j, 1)
		_set_texel(i, 0)
	_mask_tex.update(_mask_img)
	# Collision: disable, never free.
	for i in broken:
		if i < _shapes.size() and _shapes[i]:
			_shapes[i].set_deferred("disabled", true)
	# Debris: closest direct hits first, then the biggest fallen pieces.
	var srv := _server()
	var stay := broken_pieces == BrokenPieces.FALL_AND_STAY
	var fall_max := 0 if broken_pieces == BrokenPieces.VANISH else debris_max
	var dropped := PackedInt32Array()
	if play_fx and srv and fall_max > 0:
		var direct: Array = []
		for k in direct_count:
			var i := broken[k]
			direct.append([data.piece_centers[i].distance_squared_to(origin_local), i])
		direct.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
		var fallen: Array = []
		for k in range(direct_count, broken.size()):
			var i := broken[k]
			fallen.append([-data.piece_volumes[i], i])
		fallen.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
		var base_vel := rigid_parent.linear_velocity if rigid_parent else Vector3.ZERO
		var budget := fall_max
		for e in direct + fallen:
			if budget <= 0:
				if stay:
					dropped.append(e[1])
				continue
			budget -= 1
			var i: int = e[1]
			var c := data.piece_centers[i]
			var out := (c - origin_local)
			var is_fall: bool = e[0] < 0.0
			var vel := base_vel
			if not is_fall:
				vel += global_transform.basis * (out.normalized() * (3.0 + 2.0 * power) + Vector3.UP * 2.0)
			srv.spawn_debris(data.piece_meshes[i], data.piece_shapes[i], global_transform * Transform3D(Basis(), c), vel, _spin_for(i, power), debris_life * 2.5 if stay else debris_life, self if stay else null)
	elif stay:
		dropped = broken.duplicate()
	if play_fx and srv and shatter_fx:
		srv.spawn_fx(shatter_fx, global_transform * origin_local)
	if not dropped.is_empty():
		# After the broken shapes are off, so pieces land on what is still standing.
		_drop_rubble.call_deferred(dropped)
	var ids := PackedStringArray()
	for i in broken:
		ids.append(data.piece_ids[i])
	pieces_broken.emit(ids)
	if broadcast and network_mode == NetworkMode.HOST and srv:
		srv.net_send_breaks(self, ids)
	if _alive_count == 0 and not _destroyed_emitted:
		_destroyed_emitted = true
		fully_destroyed.emit()
	return ids


func _spin_for(i: int, power: float) -> Vector3:
	var h := _hash01(data.piece_ids[i])
	var h2 := _hash01(data.piece_ids[i] + "#")
	return Vector3(h - 0.5, h2 - 0.5, (h * h2) - 0.25) * (4.0 + power * 2.0)


func _set_texel(i: int, v: int) -> void:
	_mask_img.set_pixel(i % data.mask_width, i / data.mask_width, Color(v, 0, 0))


## Support cascade: BFS from living foundation pieces through living structural
## neighbours. Returns pieces that lost support (already marked broken).
func _support_check() -> PackedInt32Array:
	var n := data.piece_count()
	var fallen := PackedInt32Array()
	var has_found := false
	var reach := PackedByteArray()
	reach.resize(n)
	var queue := PackedInt32Array()
	for i in n:
		if _alive[i] == 1 and data.piece_foundation[i] == 1 and data.piece_structural[i] == 1:
			reach[i] = 1
			queue.append(i)
			has_found = true
	if not has_found:
		var any_found := false
		for i in n:
			if data.piece_foundation[i] == 1:
				any_found = true
				break
		if not any_found:
			return fallen # nothing is anchored by design: no collapse
	var head := 0
	var offs := data.neighbor_offsets
	var lst := data.neighbor_list
	while head < queue.size():
		var i := queue[head]
		head += 1
		for k in range(offs[i], offs[i + 1]):
			var j := lst[k]
			if reach[j] == 0 and _alive[j] == 1 and data.piece_structural[j] == 1:
				reach[j] = 1
				queue.append(j)
	for i in n:
		if _alive[i] == 1 and data.piece_structural[i] == 1 and reach[i] == 0:
			_alive[i] = 0
			fallen.append(i)
	# Non-structural pieces with no living structural neighbour fall too.
	for i in n:
		if _alive[i] == 1 and data.piece_structural[i] == 0:
			var held := false
			for k in range(offs[i], offs[i + 1]):
				var j := lst[k]
				if _alive[j] == 1 and data.piece_structural[j] == 1:
					held = true
					break
			if not held:
				_alive[i] = 0
				fallen.append(i)
	return fallen


func _get_configuration_warnings() -> PackedStringArray:
	var w := PackedStringArray()
	if data == null:
		w.append("No baked data. Right-click a mesh and choose \"Make Destructible\", or pick a DestructibleData file.")
	if physics_mode == PhysicsMode.RIGID_PARENT and not (get_parent() is RigidBody3D):
		w.append("Rigid mode needs a RigidBody3D parent.")
	return w
