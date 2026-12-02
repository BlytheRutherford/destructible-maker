@tool
class_name DMVoronoi
extends RefCounted
## Seed placement and Voronoi cells (convex polyhedra) for Destructible Maker.

enum Pattern { UNIFORM, IMPACT, LAYERED }

const BOX_TAG_BASE := -100 # box faces use tags -100..-95


## Places up to `count` seeds inside the mesh volume. Deterministic for a given seed.
static func make_seeds(bounds: AABB, count: int, rng_seed: int, pattern: int, impact_point: Vector3, inside: DMGeometry.InsideTester) -> PackedVector3Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(rng_seed) ^ 0x5EED
	count = maxi(count, 1)
	var seeds := PackedVector3Array()
	var use_inside := inside != null and inside.any_closed
	var vol := maxf(bounds.size.x, 1e-3) * maxf(bounds.size.y, 1e-3) * maxf(bounds.size.z, 1e-3)
	var spacing := pow(vol / count, 1.0 / 3.0)
	if pattern == Pattern.LAYERED:
		return _layered(bounds, count, rng, inside if use_inside else null)
	var min_d := spacing * 0.22
	var grid := {}
	var tries := 0
	var max_tries := count * 400
	while seeds.size() < count and tries < max_tries:
		tries += 1
		var q := Vector3(
			bounds.position.x + rng.randf() * bounds.size.x,
			bounds.position.y + rng.randf() * bounds.size.y,
			bounds.position.z + rng.randf() * bounds.size.z)
		var p := q
		if pattern == Pattern.IMPACT:
			var t := pow(rng.randf(), 1.8)
			p = impact_point + (q - impact_point) * (0.08 + 0.92 * t)
			p = p.clamp(bounds.position, bounds.end)
		if use_inside and not inside.is_inside(p):
			continue
		var md := min_d
		if pattern == Pattern.IMPACT:
			md = min_d * clampf(p.distance_to(impact_point) / maxf(spacing * 2.0, 1e-4), 0.15, 1.0)
		if _too_close(grid, p, md, spacing):
			continue
		_grid_add(grid, p, spacing, seeds.size())
		seeds.append(p)
	if seeds.is_empty():
		seeds.append(bounds.get_center())
	return seeds


static func _gkey(p: Vector3, cell: float) -> Vector3i:
	return Vector3i(floori(p.x / cell), floori(p.y / cell), floori(p.z / cell))


static func _grid_add(grid: Dictionary, p: Vector3, cell: float, _i: int) -> void:
	var k := _gkey(p, cell)
	if not grid.has(k):
		grid[k] = PackedVector3Array()
	var arr: PackedVector3Array = grid[k]
	arr.append(p)
	grid[k] = arr


static func _too_close(grid: Dictionary, p: Vector3, md: float, cell: float) -> bool:
	var k := _gkey(p, cell)
	for x in range(-1, 2):
		for y in range(-1, 2):
			for z in range(-1, 2):
				var arr = grid.get(k + Vector3i(x, y, z), null)
				if arr == null:
					continue
				for q in arr:
					if q.distance_squared_to(p) < md * md:
						return true
	return false


static func _layered(bounds: AABB, count: int, rng: RandomNumberGenerator, inside: DMGeometry.InsideTester) -> PackedVector3Array:
	var vol := maxf(bounds.size.x, 1e-3) * maxf(bounds.size.y, 1e-3) * maxf(bounds.size.z, 1e-3)
	var cell := pow(vol / count, 1.0 / 3.0)
	var best := PackedVector3Array()
	for attempt in 6:
		# Brick-like cells: wider than tall.
		var sx := cell * 1.6
		var sy := cell * 0.7
		var sz := cell * 1.6
		var nx := maxi(1, roundi(bounds.size.x / sx))
		var ny := maxi(1, roundi(bounds.size.y / sy))
		var nz := maxi(1, roundi(bounds.size.z / sz))
		var step := Vector3(bounds.size.x / nx, bounds.size.y / ny, bounds.size.z / nz)
		var pts := PackedVector3Array()
		for iy in ny:
			var off := 0.5 if iy % 2 == 1 else 0.0
			var cx := nx + (1 if off > 0.0 else 0)
			for ix in cx:
				for iz in nz:
					var fx := (ix + 0.5 - off) * step.x
					var p := bounds.position + Vector3(fx, (iy + 0.5) * step.y, (iz + 0.5) * step.z)
					p += Vector3(rng.randf_range(-0.12, 0.12) * step.x, rng.randf_range(-0.08, 0.08) * step.y, rng.randf_range(-0.12, 0.12) * step.z)
					p = p.clamp(bounds.position, bounds.end)
					if inside == null or inside.is_inside(p):
						pts.append(p)
		best = pts
		if pts.size() >= count * 0.8 or attempt == 5:
			break
		cell *= pow(maxf(pts.size(), 1.0) / count, 1.0 / 3.0)
	# Thin out deterministically if we got too many.
	while best.size() > count:
		best.remove_at(rng.randi_range(0, best.size() - 1))
	if best.is_empty():
		best.append(bounds.get_center())
	return best


# ---------------------------------------------------------------------------
# Convex cells
# ---------------------------------------------------------------------------

## A convex cell: faces = Array of {tag:int, poly:PackedVector3Array}.
## tag >= 0 is the neighbouring seed index; tag <= -95 is a box face.
## planes = Array of [normal, d, tag] used to build it (box planes first).
class Cell:
	extends RefCounted
	var seed_index := 0
	var faces: Array = []
	var planes: Array = []
	var neighbors := PackedInt32Array()

	func vertices() -> PackedVector3Array:
		var out := PackedVector3Array()
		for f in faces:
			out.append_array(f.poly)
		return out

	func get_aabb() -> AABB:
		var v := vertices()
		if v.is_empty():
			return AABB()
		var a := AABB(v[0], Vector3.ZERO)
		for p in v:
			a = a.expand(p)
		return a


static func _box_cell(box: AABB) -> Cell:
	var c := Cell.new()
	var mn := box.position
	var mx := box.end
	var corners := [
		Vector3(mn.x, mn.y, mn.z), Vector3(mx.x, mn.y, mn.z), Vector3(mx.x, mx.y, mn.z), Vector3(mn.x, mx.y, mn.z),
		Vector3(mn.x, mn.y, mx.z), Vector3(mx.x, mn.y, mx.z), Vector3(mx.x, mx.y, mx.z), Vector3(mn.x, mx.y, mx.z)]
	var quads := [[0, 3, 7, 4], [1, 5, 6, 2], [0, 4, 5, 1], [3, 2, 6, 7], [0, 1, 2, 3], [4, 7, 6, 5]]
	var normals := [Vector3.LEFT, Vector3.RIGHT, Vector3.DOWN, Vector3.UP, Vector3.FORWARD, Vector3.BACK]
	for i in 6:
		var poly := PackedVector3Array()
		for k in quads[i]:
			poly.append(corners[k])
		var n: Vector3 = normals[i]
		c.faces.append({"tag": BOX_TAG_BASE + i, "poly": poly})
		c.planes.append([n, n.dot(poly[0]), BOX_TAG_BASE + i])
	return c


## Clips a convex cell with the half-space dot(n, p) <= d. Returns true if it changed.
static func clip_cell(cell: Cell, n: Vector3, d: float, tag: int) -> bool:
	var eps := 1e-6
	var any_out := false
	for f in cell.faces:
		for p in f.poly:
			if n.dot(p) - d > eps:
				any_out = true
				break
		if any_out:
			break
	if not any_out:
		return false
	var new_faces: Array = []
	var cut := PackedVector3Array()
	for f in cell.faces:
		var poly: PackedVector3Array = f.poly
		var out := PackedVector3Array()
		var m := poly.size()
		for i in m:
			var a := poly[i]
			var b := poly[(i + 1) % m]
			var da := n.dot(a) - d
			var db := n.dot(b) - d
			if da <= eps:
				out.append(a)
				if absf(da) <= eps:
					cut.append(a)
			if (da < -eps and db > eps) or (da > eps and db < -eps):
				var ip := a.lerp(b, da / (da - db))
				out.append(ip)
				cut.append(ip)
		if out.size() >= 3:
			new_faces.append({"tag": f.tag, "poly": out})
	# Cap face from the cut points.
	var cap := _convex_sort(cut, n)
	if cap.size() >= 3:
		new_faces.append({"tag": tag, "poly": cap})
		cell.planes.append([n, d, tag])
	cell.faces = new_faces
	return true


static func _convex_sort(pts: PackedVector3Array, n: Vector3) -> PackedVector3Array:
	# Dedupe.
	var uniq := PackedVector3Array()
	for p in pts:
		var dup := false
		for q in uniq:
			if q.distance_squared_to(p) < 1e-12:
				dup = true
				break
		if not dup:
			uniq.append(p)
	if uniq.size() < 3:
		return PackedVector3Array()
	var c := Vector3.ZERO
	for p in uniq:
		c += p
	c /= uniq.size()
	var basis := DMGeometry.plane_basis(n)
	var u: Vector3 = basis[0]
	var v: Vector3 = basis[1]
	var arr: Array = []
	for p in uniq:
		var e := p - c
		arr.append([atan2(v.dot(e), u.dot(e)), p])
	arr.sort_custom(func(a, b): return a[0] < b[0])
	var out := PackedVector3Array()
	for e in arr:
		out.append(e[1])
	return out


## Builds Voronoi cells for all seeds, bounded by `box`.
## progress_cb(fraction) is optional; returns null when cancelled through cancel_cb.
static func build_cells(seeds: PackedVector3Array, box: AABB, progress_cb := Callable(), cancel_cb := Callable()) -> Array:
	var cells: Array = []
	var n := seeds.size()
	for i in n:
		if cancel_cb.is_valid() and cancel_cb.call():
			return []
		var si := seeds[i]
		var cell := _box_cell(box)
		cell.seed_index = i
		# Other seeds sorted by distance.
		var order: Array = []
		for j in n:
			if j != i:
				order.append([si.distance_squared_to(seeds[j]), j])
		order.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
		var max_r2 := _max_dist2(cell, si)
		for e in order:
			var dist2: float = e[0]
			if dist2 * 0.25 > max_r2:
				break
			var j: int = e[1]
			var sj := seeds[j]
			var nrm := (sj - si).normalized()
			var mid := (si + sj) * 0.5
			if clip_cell(cell, nrm, nrm.dot(mid), j):
				max_r2 = _max_dist2(cell, si)
		var nb := PackedInt32Array()
		for f in cell.faces:
			if f.tag >= 0 and _poly_area(f.poly) > 1e-10:
				nb.append(f.tag)
		cell.neighbors = nb
		cells.append(cell)
		if progress_cb.is_valid() and (i % 4 == 0):
			progress_cb.call(float(i + 1) / n)
	return cells


static func _max_dist2(cell: Cell, s: Vector3) -> float:
	var m := 0.0
	for f in cell.faces:
		for p in f.poly:
			m = maxf(m, p.distance_squared_to(s))
	return m


static func _poly_area(poly: PackedVector3Array) -> float:
	var s := Vector3.ZERO
	for i in range(1, poly.size() - 1):
		s += (poly[i] - poly[0]).cross(poly[i + 1] - poly[0])
	return s.length() * 0.5
