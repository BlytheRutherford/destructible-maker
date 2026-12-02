@tool
class_name DMGeometry
extends RefCounted
## Geometry helpers for Destructible Maker: triangle soups, plane clipping with
## capping (holes supported), ear clipping, connected components and a
## ray-parity inside test. Pure math, safe to run on a worker thread.

const EPS := 1e-5
const WELD := 1e-4
## Material slot used for interior (cap) faces.
const INTERIOR := -1


## A triangle soup with per-vertex attributes. Three vertices per triangle.
class TriSet:
	extends RefCounted
	var pos := PackedVector3Array()
	var nrm := PackedVector3Array()
	var uv := PackedVector2Array()
	var col := PackedColorArray()
	## Per triangle: source surface index, or INTERIOR (-1) for cap faces.
	var mat := PackedInt32Array()
	## Per triangle: -1 for original outer faces, otherwise the cap plane tag.
	var tag := PackedInt32Array()

	func tri_count() -> int:
		return mat.size()

	func add_tri(p: Array, n: Array, t: Array, c: Array, material: int, tg: int) -> void:
		for k in 3:
			pos.append(p[k])
			nrm.append(n[k])
			uv.append(t[k])
			col.append(c[k])
		mat.append(material)
		tag.append(tg)

	func append_from(o: TriSet, tri: int) -> void:
		var b := tri * 3
		for k in 3:
			pos.append(o.pos[b + k])
			nrm.append(o.nrm[b + k])
			uv.append(o.uv[b + k])
			col.append(o.col[b + k])
		mat.append(o.mat[tri])
		tag.append(o.tag[tri])

	func duplicate_set() -> TriSet:
		var r := TriSet.new()
		r.pos = pos.duplicate()
		r.nrm = nrm.duplicate()
		r.uv = uv.duplicate()
		r.col = col.duplicate()
		r.mat = mat.duplicate()
		r.tag = tag.duplicate()
		return r

	func get_aabb() -> AABB:
		if pos.is_empty():
			return AABB()
		var a := AABB(pos[0], Vector3.ZERO)
		for p in pos:
			a = a.expand(p)
		return a

	func transformed(xf: Transform3D) -> TriSet:
		var r := duplicate_set()
		var nb := xf.basis.inverse().transposed()
		for i in r.pos.size():
			r.pos[i] = xf * r.pos[i]
			r.nrm[i] = (nb * r.nrm[i]).normalized()
		return r


# ---------------------------------------------------------------------------
# Mesh extraction
# ---------------------------------------------------------------------------

## Reads all triangle surfaces of a mesh into a TriSet. Material index = surface index.
static func triset_from_mesh(mesh: Mesh, xf := Transform3D.IDENTITY) -> TriSet:
	var ts := TriSet.new()
	if mesh == null:
		return ts
	var nb := xf.basis.inverse().transposed()
	# A mirrored transform (negative scale, common in FBX files) turns triangles inside out: swap two corners.
	var order := [0, 2, 1] if xf.basis.determinant() < 0.0 else [0, 1, 2]
	for s in mesh.get_surface_count():
		if mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_primitive_type(s) != Mesh.PRIMITIVE_TRIANGLES:
			continue
		var arr := mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		if verts.is_empty():
			continue
		var norms: PackedVector3Array = arr[Mesh.ARRAY_NORMAL] if arr[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
		var uvs: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV] if arr[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
		var cols: PackedColorArray = arr[Mesh.ARRAY_COLOR] if arr[Mesh.ARRAY_COLOR] != null else PackedColorArray()
		var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX] if arr[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
		var count := idx.size() if not idx.is_empty() else verts.size()
		var i := 0
		while i + 2 < count:
			for k in order:
				var vi: int = idx[i + k] if not idx.is_empty() else i + k
				ts.pos.append(xf * verts[vi])
				var n := norms[vi] if vi < norms.size() else Vector3.ZERO
				ts.nrm.append((nb * n).normalized() if n != Vector3.ZERO else Vector3.ZERO)
				ts.uv.append(uvs[vi] if vi < uvs.size() else Vector2.ZERO)
				ts.col.append(cols[vi] if vi < cols.size() else Color.WHITE)
			ts.mat.append(s)
			ts.tag.append(-1)
			i += 3
	_fill_missing_normals(ts)
	return ts


## Triangle count of a mesh (triangle surfaces only), without copying its arrays when it has an index.
static func mesh_tri_count(mesh: Mesh) -> int:
	if mesh == null:
		return 0
	var n := 0
	for s in mesh.get_surface_count():
		if mesh is ArrayMesh:
			var am := mesh as ArrayMesh
			if am.surface_get_primitive_type(s) != Mesh.PRIMITIVE_TRIANGLES:
				continue
			var ic := am.surface_get_array_index_len(s)
			n += (ic if ic > 0 else am.surface_get_array_len(s)) / 3
		else:
			var arr := mesh.surface_get_arrays(s)
			var idx = arr[Mesh.ARRAY_INDEX]
			n += (idx.size() if idx != null else (arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
	return n


## A lighter copy of a mesh with about `ratio` of its triangles (0..1), made with Godot's own LOD simplifier
## (meshoptimizer, which keeps UV seams and silhouettes). Returns the mesh itself when it can't be simplified.
static func simplified_mesh(mesh: Mesh, ratio: float) -> Mesh:
	if mesh == null or ratio >= 0.999:
		return mesh
	var im := ImporterMesh.new()
	for s in mesh.get_surface_count():
		if mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_primitive_type(s) != Mesh.PRIMITIVE_TRIANGLES:
			continue
		var arr := mesh.surface_get_arrays(s)
		arr[Mesh.ARRAY_BONES] = null
		arr[Mesh.ARRAY_WEIGHTS] = null
		if arr[Mesh.ARRAY_INDEX] == null:
			var ix := PackedInt32Array()
			ix.resize((arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size())
			for i in ix.size():
				ix[i] = i
			arr[Mesh.ARRAY_INDEX] = ix
		im.add_surface(Mesh.PRIMITIVE_TRIANGLES, arr, [], {}, mesh.surface_get_material(s))
	if im.get_surface_count() == 0:
		return mesh
	# The signature changed over 4.x; both forms take the merge angle first.
	if im.has_method("generate_lods"):
		var argc := 3
		for m in im.get_method_list():
			if m.name == "generate_lods":
				argc = (m.args as Array).size()
		if argc >= 3:
			im.call("generate_lods", 25.0, 60.0, [])
		else:
			im.call("generate_lods", 25.0, [])
	var out := ArrayMesh.new()
	var changed := false
	for s in im.get_surface_count():
		var arr := im.get_surface_arrays(s)
		var full: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
		var want := int(full.size() * ratio)
		var best := full
		for l in im.get_surface_lod_count(s):
			var li := im.get_surface_lod_indices(s, l)
			if li.size() >= 3 and li.size() < best.size():
				best = li
				if li.size() <= want:
					break
		if best.size() < full.size():
			changed = true
		arr[Mesh.ARRAY_INDEX] = best
		# Godot's simplifier stops where it would bend the shape too much; dense scans can stay far
		# over budget. Then merge nearby vertices on a grid until the budget fits.
		if best.size() > want * 1.5 and want >= 3:
			arr = _cluster_simplify(arr, want / 3)
			changed = true
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		out.surface_set_material(out.get_surface_count() - 1, im.get_surface_material(s))
	return out if changed else mesh


## Vertex clustering: vertices in the same grid cell (and facing roughly the same way, so sharp edges and
## the two sides of thin parts stay apart) become one. The cell size is searched so about `target_tris` remain.
static func _cluster_simplify(arr: Array, target_tris: int) -> Array:
	var V: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
	var N: PackedVector3Array = arr[Mesh.ARRAY_NORMAL] if arr[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
	var I: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
	if V.is_empty() or I.size() < 3:
		return arr
	var ab := AABB(V[0], Vector3.ZERO)
	for p in V:
		ab = ab.expand(p)
	var diag := maxf(ab.size.length(), 1e-6)
	var lo := diag / 4096.0
	var hi := diag / 4.0
	var best_i := I
	var best_map := PackedInt32Array()
	for it in 10:
		var cell := sqrt(lo * hi)
		var res := _cluster_once(V, N, I, ab.position, cell)
		var tris: int = (res[1] as PackedInt32Array).size() / 3
		if tris > target_tris:
			lo = cell
		else:
			hi = cell
			best_i = res[1]
			best_map = res[0]
		if absf(tris - target_tris) < target_tris * 0.1:
			best_i = res[1]
			best_map = res[0]
			break
	if best_map.is_empty():
		return arr
	# Each cluster keeps its first vertex's attributes, moved to the cluster's average position.
	var out := arr.duplicate()
	var keep := PackedInt32Array()
	keep.resize(V.size())
	keep.fill(-1)
	var sum := {}
	for vi in V.size():
		var c := best_map[vi]
		if not sum.has(c):
			sum[c] = [V[vi], 1, vi]
		else:
			var e: Array = sum[c]
			e[0] += V[vi]
			e[1] += 1
	var newpos := V.duplicate()
	for c in sum:
		var e: Array = sum[c]
		newpos[e[2]] = e[0] / float(e[1])
	var I2 := PackedInt32Array()
	I2.resize(best_i.size())
	for k in best_i.size():
		I2[k] = (sum[best_map[best_i[k]]] as Array)[2]
	out[Mesh.ARRAY_VERTEX] = newpos
	out[Mesh.ARRAY_INDEX] = I2
	out[Mesh.ARRAY_TANGENT] = null
	return out


static func _cluster_once(V: PackedVector3Array, N: PackedVector3Array, I: PackedInt32Array, origin: Vector3, cell: float) -> Array:
	var ids := {}
	var map := PackedInt32Array()
	map.resize(V.size())
	for vi in V.size():
		var q := ((V[vi] - origin) / cell).floor()
		var nk := 0
		if vi < N.size():
			var n := N[vi]
			var ax := absf(n.x)
			var ay := absf(n.y)
			var az := absf(n.z)
			nk = (0 if n.x >= 0.0 else 1) if ax >= ay and ax >= az else ((2 if n.y >= 0.0 else 3) if ay >= az else (4 if n.z >= 0.0 else 5))
		var key := Vector4i(int(q.x), int(q.y), int(q.z), nk)
		if not ids.has(key):
			ids[key] = ids.size()
		map[vi] = ids[key]
	var out := PackedInt32Array()
	for t in range(0, I.size() - 2, 3):
		var a := map[I[t]]
		var b := map[I[t + 1]]
		var c := map[I[t + 2]]
		if a == b or b == c or a == c:
			continue
		out.append(I[t])
		out.append(I[t + 1])
		out.append(I[t + 2])
	return [map, out]


static func _fill_missing_normals(ts: TriSet) -> void:
	for t in ts.tri_count():
		var b := t * 3
		if ts.nrm[b] != Vector3.ZERO and ts.nrm[b + 1] != Vector3.ZERO and ts.nrm[b + 2] != Vector3.ZERO:
			continue
		var fn := face_normal(ts.pos[b], ts.pos[b + 1], ts.pos[b + 2])
		for k in 3:
			if ts.nrm[b + k] == Vector3.ZERO:
				ts.nrm[b + k] = fn


## Outward normal of a Godot front-facing triangle (Godot uses clockwise front faces).
static func face_normal(a: Vector3, b: Vector3, c: Vector3) -> Vector3:
	var n := (c - a).cross(b - a)
	var l := n.length()
	return n / l if l > 1e-20 else Vector3.UP


# ---------------------------------------------------------------------------
# Plane clipping
# ---------------------------------------------------------------------------

static func _lex_less(a: Vector3, b: Vector3) -> bool:
	if a.x != b.x:
		return a.x < b.x
	if a.y != b.y:
		return a.y < b.y
	return a.z < b.z


## Clips a triangle set by the plane dot(n, p) = d and keeps the side dot(n, p) <= d.
## Cut segments (pairs of points on the plane) are appended to out_segments.
static func clip_by_plane(src: TriSet, n: Vector3, d: float, out_segments: PackedVector3Array) -> TriSet:
	var dst := TriSet.new()
	var tc := src.tri_count()
	var dist := [0.0, 0.0, 0.0]
	for t in tc:
		var b := t * 3
		var on := 0
		var neg := 0
		var posc := 0
		for k in 3:
			var dv := n.dot(src.pos[b + k]) - d
			if absf(dv) < EPS:
				dv = 0.0
				on += 1
			elif dv < 0.0:
				neg += 1
			else:
				posc += 1
			dist[k] = dv
		if posc == 0:
			dst.append_from(src, t)
			if on == 2:
				for k in 3:
					if dist[k] != 0.0:
						out_segments.append(src.pos[b + (k + 1) % 3])
						out_segments.append(src.pos[b + (k + 2) % 3])
			continue
		if neg == 0:
			continue
		# Mixed triangle: build the kept polygon.
		var pp: Array = []
		var pn: Array = []
		var pt: Array = []
		var pc: Array = []
		var on_plane: Array = []
		for k in 3:
			var ia := b + k
			var ib := b + (k + 1) % 3
			var da: float = dist[k]
			var db: float = dist[(k + 1) % 3]
			if da <= 0.0:
				pp.append(src.pos[ia])
				pn.append(src.nrm[ia])
				pt.append(src.uv[ia])
				pc.append(src.col[ia])
				on_plane.append(da == 0.0)
			if (da < 0.0 and db > 0.0) or (da > 0.0 and db < 0.0):
				# Canonical order so shared edges give bit-identical points.
				var i0 := ia
				var i1 := ib
				var d0 := da
				var d1 := db
				if _lex_less(src.pos[ib], src.pos[ia]):
					i0 = ib
					i1 = ia
					d0 = db
					d1 = da
				var f := d0 / (d0 - d1)
				pp.append(src.pos[i0].lerp(src.pos[i1], f))
				pn.append(src.nrm[i0].lerp(src.nrm[i1], f).normalized())
				pt.append(src.uv[i0].lerp(src.uv[i1], f))
				pc.append(src.col[i0].lerp(src.col[i1], f))
				on_plane.append(true)
		var m := pp.size()
		if m < 3:
			continue
		for k in range(1, m - 1):
			dst.add_tri([pp[0], pp[k], pp[k + 1]], [pn[0], pn[k], pn[k + 1]], [pt[0], pt[k], pt[k + 1]], [pc[0], pc[k], pc[k + 1]], src.mat[t], src.tag[t])
		var seg: Array = []
		for k in m:
			if on_plane[k]:
				seg.append(pp[k])
		if seg.size() == 2 and not seg[0].is_equal_approx(seg[1]):
			out_segments.append(seg[0])
			out_segments.append(seg[1])
	return dst


## Orthonormal basis (u, v) on a plane with normal n, such that u x v = n.
static func plane_basis(n: Vector3) -> Array:
	var helper := Vector3.UP if absf(n.y) < 0.9 else Vector3.RIGHT
	var u := helper.cross(n).normalized()
	var v := n.cross(u)
	return [u, v]


static func _qkey(p: Vector3) -> Vector3i:
	return Vector3i(roundi(p.x / WELD), roundi(p.y / WELD), roundi(p.z / WELD))


static func _vi_less(a: Vector3i, b: Vector3i) -> bool:
	if a.x != b.x:
		return a.x < b.x
	if a.y != b.y:
		return a.y < b.y
	return a.z < b.z


## Segments where the plane dot(n, p) = d cuts the given triangles (pairs of points).
## Shared edges give bit-identical points, so loops close exactly.
static func slice_segments(ts: TriSet, tris: PackedInt32Array, n: Vector3, d: float) -> PackedVector3Array:
	var out := PackedVector3Array()
	var dist := [0.0, 0.0, 0.0]
	for t in tris:
		var b := t * 3
		var on := 0
		var neg := 0
		var posc := 0
		for k in 3:
			var dv := n.dot(ts.pos[b + k]) - d
			if absf(dv) < EPS:
				dv = 0.0
				on += 1
			elif dv < 0.0:
				neg += 1
			else:
				posc += 1
			dist[k] = dv
		if on == 3:
			continue
		if on == 2:
			if neg == 1:
				for k in 3:
					if dist[k] != 0.0:
						out.append(ts.pos[b + (k + 1) % 3])
						out.append(ts.pos[b + (k + 2) % 3])
			continue
		if neg == 0 or posc == 0:
			continue
		var pts: Array = []
		for k in 3:
			var da: float = dist[k]
			var db: float = dist[(k + 1) % 3]
			if da == 0.0:
				pts.append(ts.pos[b + k])
			elif db != 0.0 and ((da < 0.0) != (db < 0.0)):
				var i0 := b + k
				var i1 := b + (k + 1) % 3
				var d0 := da
				var d1 := db
				if _lex_less(ts.pos[i1], ts.pos[i0]):
					i0 = b + (k + 1) % 3
					i1 = b + k
					d0 = db
					d1 = da
				pts.append(ts.pos[i0].lerp(ts.pos[i1], d0 / (d0 - d1)))
		if pts.size() == 2:
			out.append(pts[0])
			out.append(pts[1])
	return out


static func _weld(p: Vector3, grid: Dictionary, positions: Array, tol: float) -> int:
	var k := Vector3i(floori(p.x / tol), floori(p.y / tol), floori(p.z / tol))
	for x in range(-1, 2):
		for y in range(-1, 2):
			for z in range(-1, 2):
				var lst = grid.get(k + Vector3i(x, y, z), null)
				if lst == null:
					continue
				for id in lst:
					if (positions[id] as Vector3).distance_squared_to(p) <= tol * tol:
						return id
	var nid := positions.size()
	positions.append(p)
	if not grid.has(k):
		grid[k] = []
	grid[k].append(nid)
	return nid


## Chains segments into closed loops (Array of PackedVector3Array).
## Sets out_info["open"] when some chain could not be closed.
static func chain_loops(segments: PackedVector3Array, out_info: Dictionary, tol := 1e-6) -> Array:
	var grid := {}
	var positions: Array = []
	var toggle := {}
	var i := 0
	while i + 1 < segments.size():
		var a := _weld(segments[i], grid, positions, tol)
		var b := _weld(segments[i + 1], grid, positions, tol)
		i += 2
		if a == b:
			continue
		var ek := Vector2i(mini(a, b), maxi(a, b))
		if toggle.has(ek):
			toggle.erase(ek)
		else:
			toggle[ek] = true
	var adj := {}
	for ek in toggle:
		if not adj.has(ek.x):
			adj[ek.x] = []
		if not adj.has(ek.y):
			adj[ek.y] = []
		adj[ek.x].append(ek.y)
		adj[ek.y].append(ek.x)
	var used := {}
	var loops: Array = []
	var keys := adj.keys()
	keys.sort()
	for start in keys:
		while true:
			var nxt := -1
			for c in adj[start]:
				if not used.has(Vector2i(mini(start, c), maxi(start, c))):
					nxt = c
					break
			if nxt < 0:
				break
			used[Vector2i(mini(start, nxt), maxi(start, nxt))] = true
			var loop := PackedVector3Array()
			loop.append(positions[start])
			var cur := nxt
			var closed := false
			var guard := 0
			while guard < 1000000:
				guard += 1
				if cur == start:
					closed = true
					break
				loop.append(positions[cur])
				var step := -1
				for c in adj[cur]:
					if not used.has(Vector2i(mini(cur, c), maxi(cur, c))):
						step = c
						break
				if step < 0:
					break
				used[Vector2i(mini(cur, step), maxi(cur, step))] = true
				cur = step
			if closed and loop.size() >= 3:
				loops.append(loop)
			else:
				out_info["open"] = true
	return loops


## Solid cross-section polygons of one closed component, from its loops.
## Coordinates are in the plane basis (u, v) multiplied by `scale`.
## Returns Array of [outer (CCW), holes (Array of CW polygons)].
static func section_polygons(loops3d: Array, u: Vector3, v: Vector3, scale: float) -> Array:
	var l2: Array = []
	for lp in loops3d:
		var pts := PackedVector2Array()
		for p in lp:
			pts.append(Vector2(u.dot(p), v.dot(p)) * scale)
		pts = clean_polygon(pts)
		if pts.size() >= 3 and absf(signed_area(pts)) > 1e-10:
			l2.append(pts)
	var depth: Array = []
	for a in l2.size():
		var dep := 0
		var probe := _interior_probe(l2[a])
		for b in l2.size():
			if a != b and Geometry2D.is_point_in_polygon(probe, l2[b]):
				dep += 1
		depth.append(dep)
	var out: Array = []
	for a in l2.size():
		if depth[a] % 2 != 0:
			continue
		var outer: PackedVector2Array = l2[a]
		if signed_area(outer) < 0.0:
			outer = outer.duplicate()
			outer.reverse()
		var holes: Array = []
		for b in l2.size():
			if depth[b] == depth[a] + 1 and Geometry2D.is_point_in_polygon(_interior_probe(l2[b]), outer):
				var h: PackedVector2Array = l2[b]
				if signed_area(h) > 0.0:
					h = h.duplicate()
					h.reverse()
				holes.append(h)
		out.append([outer, holes])
	return out


## Intersects section polygons (with holes) with a convex face polygon.
## Returns Array of [outer, holes] ready for triangulate_with_holes.
static func cap_polygons(section: Array, face: PackedVector2Array) -> Array:
	var result: Array = []
	for sp in section:
		var outer: PackedVector2Array = sp[0]
		var holes: Array = sp[1]
		var parts: Array = []
		for r in Geometry2D.intersect_polygons(outer, face):
			if signed_area(r) > 0.0:
				parts.append([r, []])
		for h in holes:
			var next_parts: Array = []
			for part in parts:
				var po: PackedVector2Array = part[0]
				var ph: Array = part[1]
				var res := Geometry2D.clip_polygons(po, h)
				var outs: Array = []
				var new_holes: Array = []
				for r in res:
					if signed_area(r) > 0.0:
						outs.append([r, []])
					else:
						new_holes.append(r)
				for o in outs:
					for hh in ph + new_holes:
						if Geometry2D.is_point_in_polygon(_interior_probe(hh), o[0]):
							o[1].append(hh)
					next_parts.append(o)
			parts = next_parts
		result.append_array(parts)
	return result


## Triangulates cap polygons and appends them to ts as interior faces facing +n.
## Returns false when a polygon could not be triangulated.
static func emit_caps(ts: TriSet, polys: Array, n: Vector3, d: float, u: Vector3, v: Vector3, scale: float, tag: int, uv_scale: float) -> bool:
	var ok := true
	var origin := n * d
	var inv := 1.0 / scale
	var white := Color.WHITE
	for pp in polys:
		var res := triangulate_with_holes(pp[0], pp[1])
		var pts2: PackedVector2Array = res[0]
		var tri: PackedInt32Array = res[1]
		if tri.is_empty():
			ok = false
			continue
		var j := 0
		while j + 2 < tri.size():
			var p0 := pts2[tri[j]] * inv
			var p1 := pts2[tri[j + 1]] * inv
			var p2 := pts2[tri[j + 2]] * inv
			j += 3
			var w0 := origin + u * p0.x + v * p0.y
			var w1 := origin + u * p1.x + v * p1.y
			var w2 := origin + u * p2.x + v * p2.y
			# CCW in (u, v) seen from +n -> emit clockwise for Godot front faces.
			ts.add_tri([w0, w2, w1], [n, n, n], [p0 * uv_scale, p2 * uv_scale, p1 * uv_scale], [white, white, white], INTERIOR, tag)
	return ok


static func drop_degenerate(ts: TriSet) -> TriSet:
	var out := TriSet.new()
	for t in ts.tri_count():
		var a := ts.pos[t * 3]
		var b := ts.pos[t * 3 + 1]
		var c := ts.pos[t * 3 + 2]
		if (b - a).cross(c - a).length_squared() > 1e-16:
			out.append_from(ts, t)
	return out


static func _interior_probe(poly: PackedVector2Array) -> Vector2:
	# A point just inside the polygon, next to its first edge.
	var a := poly[0]
	var b := poly[1]
	var mid := (a + b) * 0.5
	var e := (b - a)
	var nrm := Vector2(-e.y, e.x).normalized() * 1e-4
	if signed_area(poly) < 0.0:
		nrm = -nrm
	return mid + nrm


static func signed_area(p: PackedVector2Array) -> float:
	var s := 0.0
	var n := p.size()
	for i in n:
		var a := p[i]
		var b := p[(i + 1) % n]
		s += a.x * b.y - b.x * a.y
	return s * 0.5


## Removes duplicate and collinear points.
static func clean_polygon(p: PackedVector2Array) -> PackedVector2Array:
	var changed := true
	var r := p.duplicate()
	var guard := 0
	while changed and r.size() >= 3 and guard < 8:
		guard += 1
		changed = false
		var out := PackedVector2Array()
		var n := r.size()
		for i in n:
			var a := r[(i + n - 1) % n]
			var b := r[i]
			var c := r[(i + 1) % n]
			if b.distance_squared_to(a) < 1e-14:
				changed = true
				continue
			var cr := (b - a).cross(c - b)
			var scale := (b - a).length() * (c - b).length()
			if absf(cr) <= 1e-7 * scale and (b - a).dot(c - b) > 0.0:
				changed = true
				continue
			out.append(b)
		r = out
	return r


# ---------------------------------------------------------------------------
# Triangulation (ear clipping with hole bridging)
# ---------------------------------------------------------------------------

## outer: CCW polygon. holes: CW polygons inside it.
## Returns [points: PackedVector2Array, indices: PackedInt32Array].
static func triangulate_with_holes(outer: PackedVector2Array, holes: Array) -> Array:
	var pts := outer.duplicate()
	var ring: Array = []
	for i in outer.size():
		ring.append(i)
	var hole_rings: Array = []
	for h in holes:
		var base := pts.size()
		var hr: Array = []
		for i in h.size():
			pts.append(h[i])
			hr.append(base + i)
		hole_rings.append(hr)
	# Bridge holes, rightmost first.
	hole_rings.sort_custom(func(a: Array, b: Array) -> bool:
		return _max_x(pts, a) > _max_x(pts, b))
	for hr in hole_rings:
		var bridged := _bridge_hole(pts, ring, hr)
		if not bridged.is_empty():
			ring = bridged
	var idx := PackedInt32Array()
	if not _earclip(pts, ring, idx):
		# Fallback: Godot's triangulator on the outer ring only.
		idx = PackedInt32Array()
		var simple := Geometry2D.triangulate_polygon(outer)
		for k in simple:
			idx.append(k)
		# simple indices refer to outer, which is the start of pts: fine.
		if idx.is_empty():
			return [pts, PackedInt32Array()]
	return [pts, idx]


static func _max_x(pts: PackedVector2Array, r: Array) -> float:
	var m := -INF
	for i in r:
		m = maxf(m, pts[i].x)
	return m


static func _bridge_hole(pts: PackedVector2Array, ring: Array, hole: Array) -> Array:
	# M: hole vertex with max x.
	var mi := 0
	for k in hole.size():
		var p := pts[hole[k]]
		var q := pts[hole[mi]]
		if p.x > q.x or (p.x == q.x and p.y < q.y):
			mi = k
	var m := pts[hole[mi]]
	# Ray to +x: nearest intersecting ring edge.
	var best_x := INF
	var best_edge := -1
	var n := ring.size()
	for k in n:
		var a := pts[ring[k]]
		var b := pts[ring[(k + 1) % n]]
		if (a.y <= m.y and b.y >= m.y) or (b.y <= m.y and a.y >= m.y):
			if a.y == b.y:
				continue
			var x := a.x + (m.y - a.y) * (b.x - a.x) / (b.y - a.y)
			if x >= m.x - 1e-12 and x < best_x:
				best_x = x
				best_edge = k
	if best_edge < 0:
		return []
	var ea: int = ring[best_edge]
	var eb: int = ring[(best_edge + 1) % n]
	var cand_pos := best_edge if pts[ea].x >= pts[eb].x else (best_edge + 1) % n
	var ip := Vector2(best_x, m.y)
	var cand := pts[ring[cand_pos]]
	# Reflex ring vertices inside triangle (m, ip, cand) block visibility.
	var best_angle := INF
	var best_d := INF
	var chosen := cand_pos
	for k in n:
		if k == cand_pos:
			continue
		var p := pts[ring[k]]
		if p.x < m.x:
			continue
		var prev := pts[ring[(k + n - 1) % n]]
		var nxt := pts[ring[(k + 1) % n]]
		var reflex := (p - prev).cross(nxt - p) <= 0.0
		if not reflex:
			continue
		if _point_in_tri_inclusive(p, m, ip, cand):
			var dir := p - m
			var ang := absf(atan2(dir.y, dir.x))
			var dd := dir.length_squared()
			if ang < best_angle - 1e-12 or (absf(ang - best_angle) <= 1e-12 and dd < best_d):
				best_angle = ang
				best_d = dd
				chosen = k
	var out: Array = []
	for k in chosen + 1:
		out.append(ring[k])
	for k in hole.size() + 1:
		out.append(hole[(mi + k) % hole.size()])
	out.append(ring[chosen])
	for k in range(chosen + 1, n):
		out.append(ring[k])
	return out


static func _point_in_tri_inclusive(p: Vector2, a: Vector2, b: Vector2, c: Vector2) -> bool:
	var d1 := (b - a).cross(p - a)
	var d2 := (c - b).cross(p - b)
	var d3 := (a - c).cross(p - c)
	var has_neg := d1 < -1e-12 or d2 < -1e-12 or d3 < -1e-12
	var has_pos := d1 > 1e-12 or d2 > 1e-12 or d3 > 1e-12
	return not (has_neg and has_pos)


static func _earclip(pts: PackedVector2Array, ring_in: Array, out: PackedInt32Array) -> bool:
	var ring := ring_in.duplicate()
	var guard := 0
	while ring.size() > 3 and guard < 100000:
		guard += 1
		var m := ring.size()
		var found := false
		for k in m:
			var ia: int = ring[(k + m - 1) % m]
			var ib: int = ring[k]
			var ic: int = ring[(k + 1) % m]
			var a := pts[ia]
			var b := pts[ib]
			var c := pts[ic]
			if (b - a).cross(c - b) <= 1e-14:
				continue
			var blocked := false
			for q in m:
				var iq: int = ring[q]
				if iq == ia or iq == ib or iq == ic:
					continue
				var p := pts[iq]
				if p == a or p == b or p == c:
					continue
				if _point_in_tri_inclusive(p, a, b, c):
					blocked = true
					break
			if not blocked:
				out.append(ia)
				out.append(ib)
				out.append(ic)
				ring.remove_at(k)
				found = true
				break
		if not found:
			# Drop a degenerate (collinear or duplicate) vertex and retry.
			var dropped := false
			for k in m:
				var a2 := pts[ring[(k + m - 1) % m]]
				var b2 := pts[ring[k]]
				var c2 := pts[ring[(k + 1) % m]]
				if absf((b2 - a2).cross(c2 - b2)) <= 1e-12 or b2 == a2 or b2 == c2:
					ring.remove_at(k)
					dropped = true
					break
			if not dropped:
				return false
	if ring.size() == 3:
		var a3 := pts[ring[0]]
		var b3 := pts[ring[1]]
		var c3 := pts[ring[2]]
		if (b3 - a3).cross(c3 - b3) > 0.0:
			out.append(ring[0])
			out.append(ring[1])
			out.append(ring[2])
	return true


# ---------------------------------------------------------------------------
# Topology
# ---------------------------------------------------------------------------

## Splits a TriSet into connected components (by welded vertex positions).
## Returns Array of PackedInt32Array (triangle indices per component).
static func components(ts: TriSet) -> Array:
	var tc := ts.tri_count()
	var parent := PackedInt32Array()
	parent.resize(tc)
	for i in tc:
		parent[i] = i
	var owner := {}
	for t in tc:
		for k in 3:
			var key := _qkey(ts.pos[t * 3 + k])
			if owner.has(key):
				_union(parent, owner[key], t)
			else:
				owner[key] = t
	var groups := {}
	var order: Array = []
	for t in tc:
		var r := _find(parent, t)
		if not groups.has(r):
			groups[r] = PackedInt32Array()
			order.append(r)
		var g: PackedInt32Array = groups[r]
		g.append(t)
		groups[r] = g
	var out: Array = []
	for r in order:
		out.append(groups[r])
	return out


static func _find(parent: PackedInt32Array, i: int) -> int:
	while parent[i] != i:
		parent[i] = parent[parent[i]]
		i = parent[i]
	return i


static func _union(parent: PackedInt32Array, a: int, b: int) -> void:
	var ra := _find(parent, a)
	var rb := _find(parent, b)
	if ra != rb:
		if ra < rb:
			parent[rb] = ra
		else:
			parent[ra] = rb


static func subset(ts: TriSet, tris: PackedInt32Array) -> TriSet:
	var r := TriSet.new()
	for t in tris:
		r.append_from(ts, t)
	return r


## Edges used by exactly one triangle (welded). Returns count of boundary edges and
## non-manifold edges as [boundary, nonmanifold].
static func edge_report(ts: TriSet) -> Array:
	var counts := {}
	for t in ts.tri_count():
		for k in 3:
			var a := _qkey(ts.pos[t * 3 + k])
			var b := _qkey(ts.pos[t * 3 + (k + 1) % 3])
			if a == b:
				continue
			var ek: Array = [a, b] if _vi_less(a, b) else [b, a]
			counts[ek] = counts.get(ek, 0) + 1
	var boundary := 0
	var nonman := 0
	for ek in counts:
		var c: int = counts[ek]
		if c == 1:
			boundary += 1
		elif c > 2:
			nonman += 1
	return [boundary, nonman]


## Fills the small holes of open parts (a head open at the neck, a bottle without a base) so they
## break as solids with inside faces instead of hollow shells. A hole is filled when its fan is
## smaller than max_frac of its part's surface, so flat sheets, cards and leaves are left open.
## The fill faces are tagged -2: hidden while intact, drawn with the inside material once broken.
static func close_small_holes(ts: TriSet, uv_scale: float, max_frac := 0.25) -> int:
	var filled := 0
	var comps := components(ts)
	for c in comps:
		if c.size() < 4:
			continue
		var sub := subset(ts, c)
		var area := 0.0
		for t in sub.tri_count():
			area += (sub.pos[t * 3 + 1] - sub.pos[t * 3]).cross(sub.pos[t * 3 + 2] - sub.pos[t * 3]).length() * 0.5
		if area <= 0.0:
			continue
		var before := sub.tri_count()
		var n := close_boundaries(sub, uv_scale, area * max_frac)
		if n == 0:
			continue
		filled += n
		for t in range(before, sub.tri_count()):
			ts.append_from(sub, t)
	return filled


## Closes open boundaries of a triangle set with fan caps (used for character parts).
## With max_area >= 0, only holes whose fan area is at most max_area are closed.
static func close_boundaries(ts: TriSet, uv_scale: float, max_area := -1.0) -> int:
	var counts := {}
	var directed := {}
	var key_pos := {}
	for t in ts.tri_count():
		for k in 3:
			var pa := ts.pos[t * 3 + k]
			var pb := ts.pos[t * 3 + (k + 1) % 3]
			var a := _qkey(pa)
			var b := _qkey(pb)
			if a == b:
				continue
			key_pos[a] = pa
			key_pos[b] = pb
			var ek: Array = [a, b] if _vi_less(a, b) else [b, a]
			counts[ek] = counts.get(ek, 0) + 1
			directed[ek] = [a, b]
	# Boundary edges, kept in the direction their triangle walks them.
	var nxt := {}
	for ek in counts:
		if counts[ek] == 1:
			var de: Array = directed[ek]
			nxt[de[1]] = de[0] # cap walks the edge reversed
	var closed := 0
	var visited := {}
	var starts := nxt.keys()
	starts.sort_custom(_vi_less)
	var white := Color.WHITE
	for s in starts:
		if visited.has(s):
			continue
		var loop: Array = []
		var cur = s
		var guard := 0
		while cur != null and not visited.has(cur) and guard < 100000:
			guard += 1
			visited[cur] = true
			loop.append(key_pos[cur])
			cur = nxt.get(cur, null)
		if cur != s or loop.size() < 3:
			continue
		var c := Vector3.ZERO
		for p in loop:
			c += p
		c /= loop.size()
		var avg_n := Vector3.ZERO
		var fan_area := 0.0
		for i in loop.size():
			var cr: Vector3 = (loop[i] - c).cross(loop[(i + 1) % loop.size()] - c)
			avg_n += cr
			fan_area += cr.length() * 0.5
		if max_area >= 0.0 and fan_area > max_area:
			continue
		# Godot front faces are clockwise: face normal = (c-a)x(b-a).
		var nrm := -avg_n.normalized() if avg_n.length() > 1e-12 else Vector3.UP
		var bas := plane_basis(nrm)
		for i in loop.size():
			var a: Vector3 = loop[i]
			var b: Vector3 = loop[(i + 1) % loop.size()]
			var ua := Vector2(bas[0].dot(a), bas[1].dot(a)) * uv_scale
			var ub := Vector2(bas[0].dot(b), bas[1].dot(b)) * uv_scale
			var uc := Vector2(bas[0].dot(c), bas[1].dot(c)) * uv_scale
			ts.add_tri([a, b, c], [nrm, nrm, nrm], [ua, ub, uc], [white, white, white], INTERIOR, -2)
		closed += 1
	return closed


# ---------------------------------------------------------------------------
# Inside test (ray parity along +X, per component, with a (y, z) grid)
# ---------------------------------------------------------------------------

class InsideTester:
	extends RefCounted
	var comps: Array = [] # each: {aabb, tris(PackedVector3Array), grid(Dictionary), gmin, gstep, closed}
	var any_closed := false
	const GRID := 16

	func build(ts: TriSet) -> void:
		for comp in DMGeometry.components(ts):
			var sub := DMGeometry.subset(ts, comp)
			var rep := DMGeometry.edge_report(sub)
			var closed: bool = rep[0] == 0
			var aabb := sub.get_aabb()
			var gmin := Vector2(aabb.position.y, aabb.position.z)
			var gsize := Vector2(maxf(aabb.size.y, 1e-6), maxf(aabb.size.z, 1e-6))
			var gstep := gsize / GRID
			var grid := {}
			for t in sub.tri_count():
				var a := sub.pos[t * 3]
				var b := sub.pos[t * 3 + 1]
				var c := sub.pos[t * 3 + 2]
				var y0 := minf(a.y, minf(b.y, c.y))
				var y1 := maxf(a.y, maxf(b.y, c.y))
				var z0 := minf(a.z, minf(b.z, c.z))
				var z1 := maxf(a.z, maxf(b.z, c.z))
				var gy0 := clampi(int((y0 - gmin.x) / gstep.x), 0, GRID - 1)
				var gy1 := clampi(int((y1 - gmin.x) / gstep.x), 0, GRID - 1)
				var gz0 := clampi(int((z0 - gmin.y) / gstep.y), 0, GRID - 1)
				var gz1 := clampi(int((z1 - gmin.y) / gstep.y), 0, GRID - 1)
				for gy in range(gy0, gy1 + 1):
					for gz in range(gz0, gz1 + 1):
						var key := gy * GRID + gz
						if not grid.has(key):
							grid[key] = PackedInt32Array()
						var arr: PackedInt32Array = grid[key]
						arr.append(t)
						grid[key] = arr
			comps.append({"aabb": aabb, "pos": sub.pos, "grid": grid, "gmin": gmin, "gstep": gstep, "closed": closed})
			if closed:
				any_closed = true

	## True when p is inside any closed component. Open components count as "inside" their AABB.
	func is_inside(p: Vector3) -> bool:
		var q := p + Vector3(0.0, 1.37e-5, 2.71e-5)
		for c in comps:
			var aabb: AABB = c.aabb
			if not aabb.has_point(q):
				continue
			if not c.closed:
				return true
			var gmin: Vector2 = c.gmin
			var gstep: Vector2 = c.gstep
			var gy := clampi(int((q.y - gmin.x) / gstep.x), 0, GRID - 1)
			var gz := clampi(int((q.z - gmin.y) / gstep.y), 0, GRID - 1)
			var cell = c.grid.get(gy * GRID + gz, null)
			if cell == null:
				continue
			var pos: PackedVector3Array = c.pos
			var hits := 0
			for t in cell:
				var r = Geometry3D.ray_intersects_triangle(q, Vector3.RIGHT, pos[t * 3], pos[t * 3 + 1], pos[t * 3 + 2])
				if r != null:
					hits += 1
			if hits % 2 == 1:
				return true
		return false
