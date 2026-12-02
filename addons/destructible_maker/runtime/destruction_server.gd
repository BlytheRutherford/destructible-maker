extends Node
## DestructionServer (autoload added by the Destructible Maker plugin).
##
## - DestructionServer.explode(pos, radius, power) breaks every destructible in range.
## - Owns the pooled debris bodies (layer 16, mask 1: they never shove players).
## - Pre-warms debris materials and physics at load so the first blast doesn't hitch.
## - Sends host-authoritative breaks to clients and syncs late joiners.

## Emitted for every explode() call (host side), handy for camera shake or sound.
signal blast(position: Vector3, radius: float, power: float)

## Most debris chunks alive at once. Oldest chunks are recycled first.
@export var debris_pool_size := 28
## Most shatter effects alive at once.
@export var fx_max := 4
## Debris collision: layer 16 (value 32768), mask 1.
const DEBRIS_LAYER := 1 << 15
const DEBRIS_MASK := 1

var _registered: Array[Destructible3D] = []
var _parts: Array = []
var _pool: Array[RigidBody3D] = []
var _pool_expire := PackedFloat64Array()
var _pool_used_at := PackedFloat64Array()
var _pool_owner: Array = []                # "Fall and stay": the Destructible3D that keeps it as rubble
var _pool_still := PackedFloat32Array()    # seconds the chunk has been at rest
var _fx: Array[Node] = []
var _prewarm_queue: Array = []
var _prewarmed := {}
var _time := 0.0


func _ready() -> void:
	process_physics_priority = 100
	_build_pool()
	multiplayer.peer_connected.connect(_on_peer_connected)


## Radius rule used by the original game: 4 + 2.5 * power.
static func blast_radius(power: float) -> float:
	return 4.0 + 2.5 * power


func register(d: Destructible3D) -> void:
	if not _registered.has(d):
		_registered.append(d)
		_prewarm_queue.append(d)


func unregister(d: Destructible3D) -> void:
	_registered.erase(d)


func register_part(p: Node) -> void:
	if not _parts.has(p):
		_parts.append(p)


func unregister_part(p: Node) -> void:
	_parts.erase(p)


func get_destructibles() -> Array[Destructible3D]:
	return _registered


## Breaks every destructible in range. radius <= 0 uses 4 + 2.5 * power.
## Returns how many pieces broke in total.
func explode(world_pos: Vector3, radius := -1.0, power := 1.0) -> int:
	if radius <= 0.0:
		radius = blast_radius(power)
	blast.emit(world_pos, radius, power)
	var total := 0
	for d in _registered.duplicate():
		if not is_instance_valid(d) or not d.break_on_explosions:
			continue
		var wa: AABB = d.get_world_aabb()
		var q := world_pos.clamp(wa.position, wa.end)
		if q.distance_squared_to(world_pos) > radius * radius:
			continue
		total += d.explode(world_pos, radius, power).size()
	return total


# ---------------------------------------------------------------------------
# Debris pool
# ---------------------------------------------------------------------------

func _build_pool() -> void:
	for i in debris_pool_size:
		var b := RigidBody3D.new()
		b.name = "Debris%d" % i
		b.collision_layer = 0
		b.collision_mask = DEBRIS_MASK
		# Kinematic while parked: waking it is a cheap motion-type switch (static <-> dynamic made
		# each debris spawn cost ~0.2 ms in Jolt).
		b.freeze_mode = RigidBody3D.FREEZE_MODE_KINEMATIC
		b.freeze = true
		b.visible = false
		b.continuous_cd = false
		b.can_sleep = true
		var mi := MeshInstance3D.new()
		mi.name = "Mesh"
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		b.add_child(mi)
		var cs := CollisionShape3D.new()
		cs.name = "Shape"
		b.add_child(cs)
		add_child(b)
		b.global_position = Vector3(0, -10000 - i * 10, 0)
		_pool.append(b)
	_pool_expire.resize(debris_pool_size)
	_pool_expire.fill(-1.0)
	_pool_used_at.resize(debris_pool_size)
	_pool_used_at.fill(-1.0)
	_pool_owner.resize(debris_pool_size)
	_pool_owner.fill(null)
	_pool_still.resize(debris_pool_size)
	_pool_still.fill(0.0)


func _acquire() -> int:
	var best := -1
	var oldest := INF
	for i in _pool.size():
		if _pool_expire[i] < 0.0:
			return i
		if _pool_used_at[i] < oldest:
			oldest = _pool_used_at[i]
			best = i
	if best >= 0:
		_to_rubble(best)
	return best


## Spawns one pooled debris chunk. Uses the piece's own mesh and convex shape.
## `keeper`: a Destructible3D that keeps the chunk as solid rubble once it comes to rest ("Fall and stay").
func spawn_debris(mesh: Mesh, shape: Shape3D, xform: Transform3D, lin_vel: Vector3, ang_vel: Vector3, life: float, keeper: Node = null) -> RigidBody3D:
	if _pool.is_empty():
		return null
	var i := _acquire()
	var b := _pool[i]
	var mi: MeshInstance3D = b.get_child(0)
	var cs: CollisionShape3D = b.get_child(1)
	mi.mesh = mesh
	cs.shape = shape
	var sc := xform.basis.get_scale()
	mi.scale = sc
	cs.scale = sc
	b.global_transform = Transform3D(xform.basis.orthonormalized(), xform.origin)
	b.freeze = false
	b.visible = true
	b.collision_layer = DEBRIS_LAYER
	b.linear_velocity = lin_vel
	b.angular_velocity = ang_vel
	b.sleeping = false
	_pool_expire[i] = _time + life
	_pool_used_at[i] = _time
	_pool_owner[i] = keeper
	_pool_still[i] = 0.0
	return b


## Hands a "Fall and stay" chunk to its object as rubble, where it lies now.
func _to_rubble(i: int) -> void:
	var keeper = _pool_owner[i]
	_pool_owner[i] = null
	if _pool_expire[i] < 0.0 or keeper == null or not is_instance_valid(keeper):
		return
	var b := _pool[i]
	var mi: MeshInstance3D = b.get_child(0)
	var cs: CollisionShape3D = b.get_child(1)
	keeper.add_rubble(mi.mesh, cs.shape, b.global_transform * Transform3D(Basis.from_scale(mi.scale), Vector3.ZERO))


func _release(i: int) -> void:
	var b := _pool[i]
	b.freeze = true
	b.visible = false
	b.collision_layer = 0
	b.linear_velocity = Vector3.ZERO
	b.angular_velocity = Vector3.ZERO
	b.global_position = Vector3(0, -10000 - i * 10, 0)
	_pool_expire[i] = -1.0
	_pool_owner[i] = null


func get_debris_alive() -> int:
	var c := 0
	for e in _pool_expire:
		if e >= 0.0:
			c += 1
	return c


## Hides all debris at once (e.g. on round restart).
func clear_debris() -> void:
	for i in _pool.size():
		if _pool_expire[i] >= 0.0:
			_release(i)


func spawn_fx(scene: PackedScene, world_pos: Vector3) -> void:
	for f in _fx.duplicate():
		if not is_instance_valid(f):
			_fx.erase(f)
	if _fx.size() >= fx_max:
		var oldest: Node = _fx.pop_front()
		if is_instance_valid(oldest):
			oldest.queue_free()
	var n := scene.instantiate()
	var parent := get_tree().current_scene if get_tree().current_scene else self
	parent.add_child(n)
	if n is Node3D:
		(n as Node3D).global_position = world_pos
	if n is GPUParticles3D:
		(n as GPUParticles3D).emitting = true
	elif n is CPUParticles3D:
		(n as CPUParticles3D).emitting = true
	_fx.append(n)
	get_tree().create_timer(5.0).timeout.connect(func() -> void:
		if is_instance_valid(n):
			n.queue_free())


func _physics_process(delta: float) -> void:
	_time += delta
	for i in _pool.size():
		if _pool_expire[i] < 0.0:
			continue
		if _pool_owner[i] != null:
			# "Fall and stay": becomes rubble once it has been at rest a moment.
			var b := _pool[i]
			if b.sleeping or (b.linear_velocity.length_squared() < 0.01 and b.angular_velocity.length_squared() < 0.09):
				_pool_still[i] += delta
			else:
				_pool_still[i] = 0.0
			if _pool_still[i] > 0.4 or _time >= _pool_expire[i]:
				_to_rubble(i)
				_release(i)
			continue
		if _time >= _pool_expire[i]:
			_release(i)


func _process(_delta: float) -> void:
	if not _prewarm_queue.is_empty():
		_run_prewarm()


# ---------------------------------------------------------------------------
# Pre-warm: draw each debris material once, tiny, in front of the camera, and
# wake one pooled body once, so the first real blast doesn't stutter.
# ---------------------------------------------------------------------------

func _run_prewarm() -> void:
	var cam := get_viewport().get_camera_3d() if get_viewport() else null
	var meshes: Array[Mesh] = []
	for d in _prewarm_queue:
		var data: DestructibleData = null
		if d is Destructible3D:
			data = d.data
		elif is_instance_valid(d) and d.get("data") is DestructibleData:
			data = d.get("data")
		if data == null or _prewarmed.has(data) or data.piece_meshes.is_empty():
			continue
		_prewarmed[data] = true
		# The piece with the most surfaces covers the most materials.
		var best: Mesh = data.piece_meshes[0]
		for m in data.piece_meshes:
			if m.get_surface_count() > best.get_surface_count():
				best = m
		meshes.append(best)
	_prewarm_queue.clear()
	if meshes.is_empty():
		return
	var holder := Node3D.new()
	holder.name = "DMPrewarm"
	if cam:
		cam.add_child(holder)
		holder.position = Vector3(0, 0, -1.0)
	else:
		add_child(holder)
	for m in meshes:
		var mi := MeshInstance3D.new()
		mi.mesh = m
		mi.scale = Vector3.ONE * 0.0005
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		holder.add_child(mi)
	# Physics: wake one pooled body far away for a moment.
	if not _pool.is_empty() and _pool_expire[_pool.size() - 1] < 0.0:
		var b := _pool[_pool.size() - 1]
		b.freeze = false
		get_tree().create_timer(0.1).timeout.connect(func() -> void:
			if _pool_expire[_pool.size() - 1] < 0.0:
				b.freeze = true)
	await get_tree().process_frame
	await get_tree().process_frame
	await get_tree().process_frame
	holder.queue_free()


# ---------------------------------------------------------------------------
# Multiplayer (host-authoritative). Uses this autoload's fixed path, so the
# destructible nodes themselves need no RPC setup. Node paths must match on
# every peer (same scene).
# ---------------------------------------------------------------------------

func _is_host() -> bool:
	return multiplayer.has_multiplayer_peer() and multiplayer.is_server()


## Called by a Destructible3D in Host mode after it breaks pieces.
func net_send_breaks(d: Destructible3D, ids: PackedStringArray) -> void:
	if _is_host() and multiplayer.get_peers().size() > 0:
		_rpc_breaks.rpc(d.get_path(), ids)


## Called by a DestructiblePart3D in Host mode after pop().
func net_send_pop(part: Node, dir: Vector3, strength: float) -> void:
	if _is_host() and multiplayer.get_peers().size() > 0:
		_rpc_pop.rpc(part.get_path(), dir, strength)


## Called by a Destructible3D in Host mode when reset() puts every piece back.
func net_send_reset(d: Destructible3D) -> void:
	if _is_host() and multiplayer.get_peers().size() > 0:
		_rpc_reset.rpc(d.get_path())


func net_send_part_reset(part: Node) -> void:
	if _is_host() and multiplayer.get_peers().size() > 0:
		_rpc_part_reset.rpc(part.get_path())


## Sends the full broken state to one peer (also done automatically on connect).
func sync_peer(peer_id: int) -> void:
	if not _is_host():
		return
	for d in _registered:
		if is_instance_valid(d) and d.network_mode == Destructible3D.NetworkMode.HOST:
			var ids := d.get_destroyed()
			if not ids.is_empty():
				_rpc_state.rpc_id(peer_id, d.get_path(), ids)
	for p in _parts:
		if is_instance_valid(p) and p.network_mode == Destructible3D.NetworkMode.HOST and p.is_popped():
			_rpc_part_state.rpc_id(peer_id, p.get_path(), true)


func _on_peer_connected(id: int) -> void:
	if _is_host():
		sync_peer(id)


@rpc("authority", "call_remote", "reliable")
func _rpc_breaks(path: NodePath, ids: PackedStringArray) -> void:
	var d := get_node_or_null(path) as Destructible3D
	if d:
		d.apply_state(ids)


@rpc("authority", "call_remote", "reliable")
func _rpc_reset(path: NodePath) -> void:
	var d := get_node_or_null(path) as Destructible3D
	if d:
		d.reset()


@rpc("authority", "call_remote", "reliable")
func _rpc_state(path: NodePath, ids: PackedStringArray) -> void:
	var d := get_node_or_null(path) as Destructible3D
	if d:
		d.apply_state(ids, false)


@rpc("authority", "call_remote", "reliable")
func _rpc_pop(path: NodePath, dir: Vector3, strength: float) -> void:
	var p := get_node_or_null(path)
	if p and p.has_method("pop_remote"):
		p.pop_remote(dir, strength)


@rpc("authority", "call_remote", "reliable")
func _rpc_part_reset(path: NodePath) -> void:
	var p := get_node_or_null(path)
	if p and p.has_method("reset"):
		p.reset()


@rpc("authority", "call_remote", "reliable")
func _rpc_part_state(path: NodePath, popped: bool) -> void:
	var p := get_node_or_null(path)
	if p and popped and p.has_method("pop_remote") and not p.is_popped():
		p.pop_remote(Vector3.UP, 0.0, false)
