@tool
class_name DMBaker
extends RefCounted
## Fractures a mesh into Voronoi pieces and builds a DestructibleData.
## Usage: var b := DMBaker.new(); b.setup_from_mesh(mesh, settings); b.run()
## run() is safe to call from WorkerThreadPool; read progress / stage while it runs.

const MAX_PIECES := 4096
const HIGH_POLY := 60000

const WARN_OPEN := "Mesh isn't closed – broken insides may look hollow."
const WARN_HIGH_POLY := "Very high-poly – baking may take a while."
const ERR_TOO_MANY := "Piece count over 4096 – lower the piece size."
const WARN_NONMANIFOLD := "Mesh has odd edges (non-manifold) – some cut faces may be missing."
const WARN_CAPS := "Some cut faces couldn't be closed – a few insides may look hollow."
const WARN_MATERIALS := "Over 250 different materials – the extra ones share the last material."
const WARN_SIMPLIFIED := "Very detailed model: simplified from %d to %d triangles for breaking (Max triangles)."
## Material slots (a mesh holds at most 256 surfaces; one is kept for the inside faces).
const MAX_MATERIALS := 250

enum FoundationSide { NONE, BOTTOM, TOP, LEFT, RIGHT, BACK, FRONT }

## Settings with their defaults. Pass a Dictionary with any of these keys.
const DEFAULTS := {
	"name": "Destructible",
	"piece_count": 32,
	"seed": 1,
	"pattern": 0,
	"impact_point": null,
	"interior_material": null,
	## Colour of the broken insides when no inside material is set. Alpha 0 = match the outside.
	"interior_color": Color(0, 0, 0, 0),
	"interior_uv_scale": 0.5,
	"preset": 0,
	"foundation_side": FoundationSide.BOTTOM,
	"foundation_fraction": 0.05,
	"section_size": 12,
	"use_name_prefix": true,
	"bone_name": "",
	"source_mesh_path": "",
	## Models above this many triangles are simplified before breaking (0 = never).
	"max_triangles": 60000,
	## Collision of standing (static) pieces: 0 = Exact (each piece's own triangles: no invisible walls in
	## doorways, corners or hollow parts), 1 = Convex hulls (cheapest, but fills dents and openings).
	## Falling debris always uses convex hulls.
	"collision": 0,
}

var settings := {}
var source: DMGeometry.TriSet
var materials: Array = []

var progress := 0.0
var stage := ""
var cancelled := false
var error := ""
var warnings := PackedStringArray()
var result: DestructibleData
var stats := {}
## Triangle count before simplifying (0 = not simplified).
var simplified_from := 0
## Warnings found while reading the source (kept by run()).
var warnings_setup := PackedStringArray()

var _mutex := Mutex.new()


func _init(p_settings := {}) -> void:
	settings = DEFAULTS.duplicate()
	for k in p_settings:
		settings[k] = p_settings[k]


func setup_from_mesh(mesh: Mesh, p_settings := {}, xf := Transform3D.IDENTITY) -> void:
	setup_from_meshes([[mesh, xf, []]], p_settings)
	if settings.source_mesh_path == "" and mesh.resource_path != "":
		settings.source_mesh_path = mesh.resource_path


## Sets the source from a list of [Mesh, Transform3D, [surface override materials]] (e.g. a whole glTF scene).
func setup_from_meshes(entries: Array, p_settings := {}) -> void:
	for k in p_settings:
		settings[k] = p_settings[k]
	source = DMGeometry.TriSet.new()
	materials.clear()
	warnings_setup.clear()
	simplified_from = 0
	# Very dense models (scans, AI-generated, sculpts) are simplified first: cutting 300k triangles in
	# GDScript takes minutes, and pieces that small never show the difference.
	var total := 0
	for e in entries:
		total += DMGeometry.mesh_tri_count(e[0])
	var cap: int = int(settings.max_triangles)
	var ratio := 1.0
	if cap > 0 and total > cap:
		ratio = float(cap) / total
		simplified_from = total
	# One material slot per distinct material: a model made of hundreds of parts usually shares a few
	# materials, and a mesh can hold at most 256 surfaces.
	var slot_of := {}
	for e in entries:
		var mesh: Mesh = e[0]
		var xf: Transform3D = e[1]
		var overrides: Array = e[2] if e.size() > 2 else []
		var used := DMGeometry.simplified_mesh(mesh, ratio) if ratio < 1.0 else mesh
		var part := DMGeometry.triset_from_mesh(used, xf)
		var remap := PackedInt32Array()
		for s in used.get_surface_count():
			var m: Material = overrides[s] if s < overrides.size() and overrides[s] != null else used.surface_get_material(s)
			var key: Variant = m if m != null else "null"
			if not slot_of.has(key):
				if materials.size() >= MAX_MATERIALS:
					key = materials[MAX_MATERIALS - 1] if materials[MAX_MATERIALS - 1] != null else "null"
				else:
					slot_of[key] = materials.size()
					materials.append(m)
			remap.append(slot_of[key])
		for t in part.tri_count():
			part.mat[t] = remap[part.mat[t]]
			source.append_from(part, t)
	if materials.size() >= MAX_MATERIALS:
		warnings_setup.append(WARN_MATERIALS)
	prepare_colours()


func cancel() -> void:
	cancelled = true


var _stage_t0 := 0
var _stage_name := ""
## Milliseconds spent in each bake stage (for tuning; also in stats.stage_ms).
var stage_ms := {}


func _set_progress(p: float, s := "") -> void:
	if s != "":
		var now := Time.get_ticks_msec()
		if _stage_name != "":
			stage_ms[_stage_name] = now - _stage_t0
		_stage_name = s
		_stage_t0 = now
	_mutex.lock()
	progress = clampf(p, 0.0, 1.0)
	if s != "":
		stage = s
	_mutex.unlock()


func get_progress() -> Array:
	_mutex.lock()
	var r := [progress, stage]
	_mutex.unlock()
	return r


## Quick checks for the panel (no fracturing).
static func analyze(ts: DMGeometry.TriSet, piece_count: int) -> Dictionary:
	var w := PackedStringArray()
	var rep := DMGeometry.edge_report(ts)
	var closed: bool = rep[0] == 0
	if not closed:
		w.append(WARN_OPEN)
	if rep[1] > 0:
		w.append(WARN_NONMANIFOLD)
	if ts.tri_count() > HIGH_POLY:
		w.append(WARN_HIGH_POLY)
	if piece_count > MAX_PIECES:
		w.append(ERR_TOO_MANY)
	return {"triangles": ts.tri_count(), "closed": closed, "warnings": w}


func run() -> bool:
	var t0 := Time.get_ticks_msec()
	result = null
	error = ""
	warnings = PackedStringArray()
	if source == null or source.tri_count() == 0:
		error = "This mesh has no triangles to break."
		return false
	var count: int = int(settings.piece_count)
	if count > MAX_PIECES:
		error = ERR_TOO_MANY
		return false
	count = maxi(count, 1)
	_set_progress(0.0, "Checking the mesh")
	source = DMGeometry.drop_degenerate(source)
	if source.tri_count() == 0:
		error = "This mesh has no triangles to break."
		return false
	# Open models (a head open at the neck, a mug without a base) would break as hollow shells.
	var holes_filled := DMGeometry.close_small_holes(source, settings.interior_uv_scale)
	var info := analyze(source, count)
	warnings.append_array(warnings_setup)
	if simplified_from > 0:
		warnings.append(WARN_SIMPLIFIED % [simplified_from, source.tri_count()])
	warnings.append_array(info.warnings)

	var bounds := source.get_aabb()
	var grow := maxf(bounds.get_longest_axis_size() * 0.01, 0.001)
	var box := bounds.grow(grow)
	var inside := DMGeometry.InsideTester.new()
	inside.build(source)
	_prepare_components(bounds)
	_build_tri_grid(box)
	if cancelled:
		return false

	_set_progress(0.02, "Placing cracks")
	var impact = settings.impact_point
	if impact == null:
		impact = bounds.get_center()
	var seeds := DMVoronoi.make_seeds(bounds, count, int(settings.seed), int(settings.pattern), impact, inside)
	if cancelled:
		return false

	_set_progress(0.05, "Building cells")
	var cells := DMVoronoi.build_cells(seeds, box,
		func(f: float) -> void: _set_progress(0.05 + 0.15 * f),
		func() -> bool: return cancelled)
	if cancelled or cells.is_empty():
		return false

	_set_progress(0.2, "Cutting pieces")
	var uv_scale: float = settings.interior_uv_scale
	var pieces: Array = [] # each: {ts, cell}
	var cap_failed := false
	var diag := bounds.size.length()
	var merge_eps := diag * 0.002 + 1e-4
	for ci in cells.size():
		if cancelled:
			return false
		var cell: DMVoronoi.Cell = cells[ci]
		var cut := _cut_cell(cell, uv_scale)
		if cut[1]:
			cap_failed = true
		var pts: DMGeometry.TriSet = cut[0]
		if pts.tri_count() > 0:
			for comp in _split_and_merge(pts, merge_eps):
				pieces.append({"ts": comp, "cell": ci})
		if ci % 2 == 0:
			_set_progress(0.2 + 0.6 * float(ci + 1) / cells.size())
	if cap_failed and info.closed:
		warnings.append(WARN_CAPS)
	if pieces.is_empty():
		error = "No pieces were made. Is the mesh flat or empty?"
		return false
	if pieces.size() > MAX_PIECES:
		error = ERR_TOO_MANY
		return false

	_set_progress(0.8, "Building the piece graph")
	var data := DestructibleData.new()
	_fill_graph(data, pieces, cells, bounds, merge_eps)
	if cancelled:
		return false
	if _inside_mode() == 0:
		_set_progress(0.84, "Colouring the insides")
		_colour_interiors(pieces)
	_set_progress(0.85, "Building meshes")
	_build_meshes(data, pieces)
	if cancelled:
		return false
	data.bounds = bounds
	data.source_name = settings.name
	data.source_mesh_path = settings.source_mesh_path
	data.preset = int(settings.preset)
	data.bone_name = settings.bone_name
	var bs := {}
	for k in settings:
		var v = settings[k]
		if v is Resource:
			bs[k] = (v as Resource).resource_path
		elif v is Vector3:
			bs[k] = [v.x, v.y, v.z]
		else:
			bs[k] = v
	data.bake_settings = bs
	data.warnings = warnings
	result = data
	stats = {
		"pieces": data.piece_count(),
		"seeds": seeds.size(),
		"sections": data.section_count,
		"triangles_in": source.tri_count(),
		"ms": Time.get_ticks_msec() - t0,
		"stage_ms": stage_ms,
		"components": _comps.size(),
		"holes_filled": holes_filled,
	}
	_set_progress(1.0, "Done")
	return true


# ---------------------------------------------------------------------------

var _comps: Array = [] # {tris: PackedInt32Array, aabb: AABB, closed: bool}
var _section_cache := {}
var _scale := 1.0
var _weld_tol := 1e-6
# Uniform grid of triangle indices, so each Voronoi cell clips only the triangles near it instead of
# the whole model (bakes of 50k+ triangle models went from minutes to seconds).
var _grid_lo := Vector3.ZERO
var _grid_cell := Vector3.ONE
var _grid_res := Vector3i.ONE
var _grid: Array = []
var _tri_lo := PackedVector3Array()
var _tri_hi := PackedVector3Array()
var _stamp := PackedInt32Array()
var _stamp_id := 0
var _comp_of := PackedInt32Array()


## Triangles of component `ci` in the grid cells the plane passes through (a superset of those it cuts).
func _plane_candidates(ci: int, n: Vector3, d: float) -> PackedInt32Array:
	_stamp_id += 1
	var out := PackedInt32Array()
	var h := _grid_cell * 0.5
	var rad := absf(n.x) * h.x + absf(n.y) * h.y + absf(n.z) * h.z + _weld_tol * 10.0
	for z in _grid_res.z:
		for y in _grid_res.y:
			for x in _grid_res.x:
				var cc := _grid_lo + Vector3(x + 0.5, y + 0.5, z + 0.5) * _grid_cell
				if absf(n.dot(cc) - d) > rad:
					continue
				var cellv: PackedInt32Array = _grid[(z * _grid_res.y + y) * _grid_res.x + x]
				for t in cellv:
					if _stamp[t] == _stamp_id or _comp_of[t] != ci:
						continue
					_stamp[t] = _stamp_id
					out.append(t)
	out.sort()
	return out


func _build_tri_grid(box: AABB) -> void:
	var tc := source.tri_count()
	var r := clampi(int(pow(tc / 6.0, 1.0 / 3.0)), 1, 64)
	var longest := maxf(box.get_longest_axis_size(), 1e-6)
	_grid_res = Vector3i(
		clampi(int(round(r * box.size.x / longest)), 1, 64),
		clampi(int(round(r * box.size.y / longest)), 1, 64),
		clampi(int(round(r * box.size.z / longest)), 1, 64))
	_grid_lo = box.position
	_grid_cell = (box.size / Vector3(_grid_res)).max(Vector3.ONE * 1e-6)
	_grid = []
	_grid.resize(_grid_res.x * _grid_res.y * _grid_res.z)
	for i in _grid.size():
		_grid[i] = PackedInt32Array()
	_tri_lo.resize(tc)
	_tri_hi.resize(tc)
	_stamp.resize(tc)
	_stamp.fill(0)
	_stamp_id = 0
	for t in tc:
		var a := source.pos[t * 3]
		var b := source.pos[t * 3 + 1]
		var c := source.pos[t * 3 + 2]
		var lo := a.min(b).min(c)
		var hi := a.max(b).max(c)
		_tri_lo[t] = lo
		_tri_hi[t] = hi
		var c0 := _grid_coord(lo)
		var c1 := _grid_coord(hi)
		for z in range(c0.z, c1.z + 1):
			for y in range(c0.y, c1.y + 1):
				for x in range(c0.x, c1.x + 1):
					var k := (z * _grid_res.y + y) * _grid_res.x + x
					var cellv: PackedInt32Array = _grid[k]
					cellv.append(t)
					_grid[k] = cellv


func _grid_coord(p: Vector3) -> Vector3i:
	var q := (p - _grid_lo) / _grid_cell
	return Vector3i(clampi(int(q.x), 0, _grid_res.x - 1), clampi(int(q.y), 0, _grid_res.y - 1), clampi(int(q.z), 0, _grid_res.z - 1))


## The source triangles whose bounds touch `ab`.
func _source_near(ab: AABB) -> DMGeometry.TriSet:
	_stamp_id += 1
	var lo := ab.position
	var hi := ab.end
	var c0 := _grid_coord(lo)
	var c1 := _grid_coord(hi)
	var out := DMGeometry.TriSet.new()
	for z in range(c0.z, c1.z + 1):
		for y in range(c0.y, c1.y + 1):
			for x in range(c0.x, c1.x + 1):
				var cellv: PackedInt32Array = _grid[(z * _grid_res.y + y) * _grid_res.x + x]
				for t in cellv:
					if _stamp[t] == _stamp_id:
						continue
					_stamp[t] = _stamp_id
					var tl := _tri_lo[t]
					var th := _tri_hi[t]
					if th.x < lo.x or th.y < lo.y or th.z < lo.z or tl.x > hi.x or tl.y > hi.y or tl.z > hi.z:
						continue
					out.append_from(source, t)
	return out



# ---------------------------------------------------------------------------
# Inside colour: with no inside material set, each cut face takes the colour of the outside
# surface next to it, so a red mug breaks red inside and a textured helmet keeps its colours.
# ---------------------------------------------------------------------------

## Per material slot: {albedo: Color (linear), img: Image or null, scale, offset, vcol, vcol_srgb}.
var _colour_src: Array = []
const COLOUR_TEX_SIZE := 16   # textures are shrunk first: the average colour of an area, not a pixel


## The inside version of an outside colour (both linear): a little darker and less saturated, so the
## cracks still read without looking like a different material.
static func inside_tint(c: Color) -> Color:
	var s := c.linear_to_srgb()
	var t := Color.from_hsv(s.h, s.s * 0.9, clampf(s.v * 0.85, 0.08, 0.92))
	return t.srgb_to_linear()


## 0 = insides match the outside, 1 = one chosen colour, 2 = the user's inside material.
func _inside_mode() -> int:
	if settings.get("interior_material") != null:
		return 2
	var c = settings.get("interior_color")
	return 1 if c is Color and (c as Color).a > 0.0 else 0


## Reads the colours of the source materials. Call on the main thread (it reads textures).
func prepare_colours() -> void:
	_colour_src.clear()
	for m in materials:
		_colour_src.append(_colour_source(m))


static func _colour_source(m: Material) -> Dictionary:
	var d := {"albedo": Color.WHITE, "img": null, "scale": Vector2.ONE, "offset": Vector2.ZERO, "vcol": false, "vcol_srgb": false}
	var tex: Texture2D = null
	if m is BaseMaterial3D:
		var b := m as BaseMaterial3D
		d.albedo = b.albedo_color.srgb_to_linear()
		tex = b.albedo_texture
		d.scale = Vector2(b.uv1_scale.x, b.uv1_scale.y)
		d.offset = Vector2(b.uv1_offset.x, b.uv1_offset.y)
		d.vcol = b.vertex_color_use_as_albedo
		d.vcol_srgb = b.vertex_color_is_srgb
	elif m is ShaderMaterial:
		var sm := m as ShaderMaterial
		for nm in ["albedo", "albedo_color", "base_color", "color"]:
			var v = sm.get_shader_parameter(nm)
			if v is Color:
				d.albedo = (v as Color).srgb_to_linear()
				break
		for nm in ["texture_albedo", "albedo_texture", "base_texture", "texture_base_color", "main_texture"]:
			var v = sm.get_shader_parameter(nm)
			if v is Texture2D:
				tex = v
				break
	elif m == null:
		d.albedo = Color(0.8, 0.8, 0.8)
	if tex != null:
		var img := tex.get_image()
		if img != null and not img.is_empty():
			img = img.duplicate()
			if img.is_compressed():
				img.decompress()
			if not img.is_compressed():
				img.convert(Image.FORMAT_RGBA8)
				img.resize(mini(COLOUR_TEX_SIZE, img.get_width()), mini(COLOUR_TEX_SIZE, img.get_height()), Image.INTERPOLATE_BILINEAR)
				d.img = img
	return d


func _colour_interiors(pieces: Array) -> void:
	if _colour_src.size() != materials.size():
		prepare_colours()
	var cache := {}
	var q := maxf(_grid_cell.length() * 1e-4, 1e-6)
	_build_colour_grid()
	# A corner this close to a triangle is on it (within a few % of a typical triangle): stop looking.
	var on_eps2 := maxf(q, _cg_h * 0.05) ** 2
	_vol = PackedColorArray()
	for p in pieces:
		var ts: DMGeometry.TriSet = p.ts
		for t in ts.tri_count():
			if ts.mat[t] >= 0:
				continue
			for k in 3:
				var vi := t * 3 + k
				var pt := ts.pos[vi]
				var key := Vector3i(roundi(pt.x / q), roundi(pt.y / q), roundi(pt.z / q))
				var c: Color
				if cache.has(key):
					c = cache[key]
				else:
					c = _surface_colour_fine(pt, on_eps2)
					cache[key] = c
				ts.col[vi] = c


# A finer, sparse grid of the outside triangles (about two per cell) for the colour lookups.
var _cg := {}
var _cg_h := 1.0
var _cg_big := PackedInt32Array()
var _cg_bigmask := PackedByteArray()


func _build_colour_grid() -> void:
	_cg.clear()
	_cg_big = PackedInt32Array()
	_cg_bigmask = PackedByteArray()
	_cg_bigmask.resize(source.tri_count())
	# Cell size from the median triangle (a few huge triangles must not make the cells huge).
	var sizes := PackedFloat32Array()
	for t in source.tri_count():
		if source.mat[t] < 0:
			continue
		sizes.append((source.pos[t * 3 + 1] - source.pos[t * 3]).cross(source.pos[t * 3 + 2] - source.pos[t * 3]).length() * 0.5)
	if sizes.is_empty():
		return
	sizes.sort()
	_cg_h = maxf(sqrt(sizes[sizes.size() / 2]) * 2.0, 1e-5)
	for t in source.tri_count():
		if source.mat[t] < 0:
			continue
		var c0 := Vector3i((_tri_lo[t] / _cg_h).floor())
		var c1 := Vector3i((_tri_hi[t] / _cg_h).floor())
		var sz := c1 - c0 + Vector3i.ONE
		if sz.x * sz.y * sz.z > 256:
			_cg_big.append(t)
			_cg_bigmask[t] = 1
			continue
		for z in range(c0.z, c1.z + 1):
			for y in range(c0.y, c1.y + 1):
				for x in range(c0.x, c1.x + 1):
					var k := Vector3i(x, y, z)
					if _cg.has(k):
						var arr: PackedInt32Array = _cg[k]
						arr.append(t)
						_cg[k] = arr
					else:
						_cg[k] = PackedInt32Array([t])


func _surface_colour_fine(p: Vector3, on_eps2: float) -> Color:
	var best := -1
	var best_d := INF
	var best_bc := Vector3.ZERO
	# Big triangles (spanning many fine cells) are looked up in the coarse grid cell instead.
	var gc := _grid_coord(p)
	var coarse: PackedInt32Array = _grid[(gc.z * _grid_res.y + gc.y) * _grid_res.x + gc.x]
	if coarse.is_empty():
		return _volume_colour(p)   # no surface anywhere near: deep inside
	for t in coarse:
		if _cg_bigmask[t] == 0:
			continue
		var bc := _closest_bary(p, source.pos[t * 3], source.pos[t * 3 + 1], source.pos[t * 3 + 2])
		var dd := p.distance_squared_to(source.pos[t * 3] * bc.x + source.pos[t * 3 + 1] * bc.y + source.pos[t * 3 + 2] * bc.z)
		if dd < best_d:
			best_d = dd
			best = t
			best_bc = bc
	var f := p / _cg_h
	var c0 := Vector3i(f.floor())
	var fr := f - f.floor()
	var wall := minf(minf(minf(fr.x, fr.y), fr.z), minf(minf(1.0 - fr.x, 1.0 - fr.y), 1.0 - fr.z)) * _cg_h
	_stamp_id += 1
	for ring in 2:
		if best_d <= on_eps2:
			break
		for z in range(c0.z - ring, c0.z + ring + 1):
			for y in range(c0.y - ring, c0.y + ring + 1):
				for x in range(c0.x - ring, c0.x + ring + 1):
					if maxi(absi(x - c0.x), maxi(absi(y - c0.y), absi(z - c0.z))) != ring:
						continue
					var cell = _cg.get(Vector3i(x, y, z))
					if cell == null:
						continue
					for t in cell:
						if _stamp[t] == _stamp_id:
							continue
						_stamp[t] = _stamp_id
						var bc := _closest_bary(p, source.pos[t * 3], source.pos[t * 3 + 1], source.pos[t * 3 + 2])
						var dd := p.distance_squared_to(source.pos[t * 3] * bc.x + source.pos[t * 3 + 1] * bc.y + source.pos[t * 3 + 2] * bc.z)
						if dd < best_d:
							best_d = dd
							best = t
							best_bc = bc
		if best >= 0:
			var reach := float(ring) * _cg_h + wall
			if best_d <= reach * reach:
				return _colour_at(best, best_bc)
	if best >= 0 and best_d <= on_eps2:
		return _colour_at(best, best_bc)
	# Deep inside (a corner where cut faces meet): the colour of the nearest outside, from a coarse volume.
	return _volume_colour(p)


# Coarse colour volume on the triangle grid: cells the surface passes through hold its mean colour,
# every other cell takes the colour of the nearest such cell (breadth-first fill).
var _vol := PackedColorArray()


func _volume_colour(p: Vector3) -> Color:
	if _vol.is_empty():
		_build_colour_volume()
	var c := _grid_coord(p)
	return _vol[(c.z * _grid_res.y + c.y) * _grid_res.x + c.x]


func _build_colour_volume() -> void:
	var n := _grid_res.x * _grid_res.y * _grid_res.z
	_vol.resize(n)
	var sum: Array[Vector4] = []
	sum.resize(n)
	sum.fill(Vector4.ZERO)
	var third := Vector3.ONE / 3.0
	for t in source.tri_count():
		if source.mat[t] < 0:
			continue
		var a := source.pos[t * 3]
		var b := source.pos[t * 3 + 1]
		var cc := source.pos[t * 3 + 2]
		var w := (b - a).cross(cc - a).length() + 1e-12
		var col := _colour_at(t, third)
		var g := _grid_coord((a + b + cc) / 3.0)
		var i := (g.z * _grid_res.y + g.y) * _grid_res.x + g.x
		sum[i] += Vector4(col.r * w, col.g * w, col.b * w, w)
	var done := PackedByteArray()
	done.resize(n)
	var queue := PackedInt32Array()
	for i in n:
		if sum[i].w > 0.0:
			var s4: Vector4 = sum[i] / sum[i].w
			_vol[i] = Color(s4.x, s4.y, s4.z, 1.0)
			done[i] = 1
			queue.append(i)
	if queue.is_empty():
		_vol.fill(Color(0.42, 0.38, 0.34).srgb_to_linear())
		return
	var sx := _grid_res.x
	var sxy := _grid_res.x * _grid_res.y
	var head := 0
	while head < queue.size():
		var i := queue[head]
		head += 1
		var x := i % sx
		var y := (i / sx) % _grid_res.y
		var z := i / sxy
		for nb in [[x > 0, i - 1], [x < sx - 1, i + 1], [y > 0, i - sx], [y < _grid_res.y - 1, i + sx], [z > 0, i - sxy], [z < _grid_res.z - 1, i + sxy]]:
			if nb[0] and done[nb[1]] == 0:
				done[nb[1]] = 1
				_vol[nb[1]] = _vol[i]
				queue.append(nb[1])


## Colour (linear, shaded) of source triangle `best` at barycentric `best_bc`.
func _colour_at(best: int, best_bc: Vector3) -> Color:
	var slot := source.mat[best]
	var d: Dictionary = _colour_src[slot] if slot < _colour_src.size() else {"albedo": Color.WHITE, "img": null, "vcol": false}
	var col: Color = d.albedo
	var img: Image = d.img
	if img != null:
		var uv: Vector2 = source.uv[best * 3] * best_bc.x + source.uv[best * 3 + 1] * best_bc.y + source.uv[best * 3 + 2] * best_bc.z
		uv = uv * d.scale + d.offset
		var w := img.get_width()
		var h := img.get_height()
		var px := clampi(int(fposmod(uv.x, 1.0) * w), 0, w - 1)
		var py := clampi(int(fposmod(uv.y, 1.0) * h), 0, h - 1)
		col *= img.get_pixel(px, py).srgb_to_linear()
	if d.vcol:
		var vc: Color = source.col[best * 3] * best_bc.x + source.col[best * 3 + 1] * best_bc.y + source.col[best * 3 + 2] * best_bc.z
		col *= vc.srgb_to_linear() if d.vcol_srgb else vc
	return inside_tint(Color(col.r, col.g, col.b, 1.0))


## Barycentric coordinates of the point of triangle abc closest to p (Ericson, Real-Time Collision Detection).
static func _closest_bary(p: Vector3, a: Vector3, b: Vector3, c: Vector3) -> Vector3:
	var ab := b - a
	var ac := c - a
	var ap := p - a
	var d1 := ab.dot(ap)
	var d2 := ac.dot(ap)
	if d1 <= 0.0 and d2 <= 0.0:
		return Vector3(1, 0, 0)
	var bp := p - b
	var d3 := ab.dot(bp)
	var d4 := ac.dot(bp)
	if d3 >= 0.0 and d4 <= d3:
		return Vector3(0, 1, 0)
	var vc := d1 * d4 - d3 * d2
	if vc <= 0.0 and d1 >= 0.0 and d3 <= 0.0:
		var v := d1 / (d1 - d3)
		return Vector3(1.0 - v, v, 0)
	var cp := p - c
	var d5 := ab.dot(cp)
	var d6 := ac.dot(cp)
	if d6 >= 0.0 and d5 <= d6:
		return Vector3(0, 0, 1)
	var vb := d5 * d2 - d1 * d6
	if vb <= 0.0 and d2 >= 0.0 and d6 <= 0.0:
		var w := d2 / (d2 - d6)
		return Vector3(1.0 - w, 0, w)
	var va := d3 * d6 - d5 * d4
	if va <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0:
		var w2 := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return Vector3(0, 1.0 - w2, w2)
	var den := va + vb + vc
	if absf(den) < 1e-20:
		return Vector3(1, 0, 0)
	var vv := vb / den
	var ww := vc / den
	return Vector3(1.0 - vv - ww, vv, ww)


func _prepare_components(bounds: AABB) -> void:
	_comps.clear()
	_section_cache.clear()
	var diag := maxf(bounds.size.length(), 1e-4)
	_scale = 100.0 / diag
	_weld_tol = maxf(diag * 1e-7, 1e-9)
	_comp_of.resize(source.tri_count())
	for c in DMGeometry.components(source):
		for t in c:
			_comp_of[t] = _comps.size()
		var sub := DMGeometry.subset(source, c)
		var rep := DMGeometry.edge_report(sub)
		_comps.append({"tris": c, "aabb": sub.get_aabb(), "closed": rep[0] == 0})


## Cross-section loops of every closed component on a plane, cached per seed pair.
func _section_loops(key: Vector2i, n: Vector3, d: float) -> Array:
	if _section_cache.has(key):
		return _section_cache[key]
	var per_comp: Array = []
	var open := false
	for ci in _comps.size():
		var c: Dictionary = _comps[ci]
		if not c.closed:
			continue
		var ab: AABB = c.aabb
		var lo := INF
		var hi := -INF
		for k in 8:
			var dv := n.dot(ab.get_endpoint(k)) - d
			lo = minf(lo, dv)
			hi = maxf(hi, dv)
		if lo > 0.0 or hi < 0.0:
			continue
		var segs := DMGeometry.slice_segments(source, _plane_candidates(ci, n, d), n, d)
		if segs.is_empty():
			continue
		var info := {}
		var loops := DMGeometry.chain_loops(segs, info, _weld_tol)
		if info.has("open"):
			open = true
		if not loops.is_empty():
			per_comp.append([ci, loops])
	var r := [per_comp, open]
	_section_cache[key] = r
	return r


func _cut_cell(cell: DMVoronoi.Cell, uv_scale: float) -> Array:
	var plane_of := {}
	for p in cell.planes:
		plane_of[p[2]] = p
	var used: Array = []
	var seen := {}
	for f in cell.faces:
		if not seen.has(f.tag) and plane_of.has(f.tag):
			seen[f.tag] = true
			used.append(plane_of[f.tag])
	# Clip the outer surface. The cell's bounding box goes first: cheap and it
	# drops most triangles early.
	var ab := cell.get_aabb()
	var pre: Array = [
		[Vector3.LEFT, -ab.position.x, -50], [Vector3.RIGHT, ab.end.x, -51],
		[Vector3.DOWN, -ab.position.y, -52], [Vector3.UP, ab.end.y, -53],
		[Vector3.FORWARD, -ab.position.z, -54], [Vector3.BACK, ab.end.z, -55]]
	var near := _source_near(ab.grow(_weld_tol * 10.0))
	# Sort triangles in one pass: wholly inside the cell (kept as they are), wholly outside one plane
	# (dropped), or crossing a plane. Only the crossing ones go through the clipping chain, which copies.
	var planes: Array = pre + used
	var inside := DMGeometry.TriSet.new()
	var work := DMGeometry.TriSet.new()
	var eps := DMGeometry.EPS
	for t in near.tri_count():
		var a := near.pos[t * 3]
		var b := near.pos[t * 3 + 1]
		var c := near.pos[t * 3 + 2]
		var crosses := false
		var out := false
		for pl in planes:
			var n: Vector3 = pl[0]
			var d: float = pl[1]
			var da := n.dot(a) - d
			var db := n.dot(b) - d
			var dc := n.dot(c) - d
			if da > eps and db > eps and dc > eps:
				out = true
				break
			if da > -eps or db > -eps or dc > -eps:
				crosses = true
		if out:
			continue
		if crosses:
			work.append_from(near, t)
		else:
			inside.append_from(near, t)
	var dummy := PackedVector3Array()
	for pl in planes:
		if work.tri_count() == 0:
			break
		work = DMGeometry.clip_by_plane(work, pl[0], pl[1], dummy)
	var ts := inside
	for t in work.tri_count():
		ts.append_from(work, t)
	var failed := false
	# Interior faces: the source's cross-section on each cell face, cut to the face.
	var si: int = cell.seed_index
	for f in cell.faces:
		var tag: int = f.tag
		if tag < 0 or not plane_of.has(tag):
			continue
		var pl: Array = plane_of[tag]
		var n: Vector3 = pl[0]
		var d: float = pl[1]
		var key := Vector2i(mini(si, tag), maxi(si, tag))
		var sec: Array = _section_loops(key, n, d)
		if sec[1]:
			failed = true
		if sec[0].is_empty():
			continue
		var fab := AABB(f.poly[0], Vector3.ZERO)
		for p in f.poly:
			fab = fab.expand(p)
		var basis := DMGeometry.plane_basis(n)
		var u: Vector3 = basis[0]
		var v: Vector3 = basis[1]
		var face2 := PackedVector2Array()
		for p in f.poly:
			face2.append(Vector2(u.dot(p), v.dot(p)) * _scale)
		if DMGeometry.signed_area(face2) < 0.0:
			face2.reverse()
		for entry in sec[0]:
			var c: Dictionary = _comps[entry[0]]
			if not (c.aabb as AABB).grow(1e-4).intersects(fab.grow(1e-4)):
				continue
			var polys := DMGeometry.section_polygons(entry[1], u, v, _scale)
			var caps := DMGeometry.cap_polygons(polys, face2)
			if caps.is_empty():
				continue
			if not DMGeometry.emit_caps(ts, caps, n, d, u, v, _scale, tag, uv_scale):
				failed = true
	return [_drop_degenerate(ts), failed]


static func _drop_degenerate(ts: DMGeometry.TriSet) -> DMGeometry.TriSet:
	var out := DMGeometry.TriSet.new()
	for t in ts.tri_count():
		var a := ts.pos[t * 3]
		var b := ts.pos[t * 3 + 1]
		var c := ts.pos[t * 3 + 2]
		if (b - a).cross(c - a).length_squared() > 1e-14:
			out.append_from(ts, t)
	return out


static func _split_and_merge(ts: DMGeometry.TriSet, eps: float) -> Array:
	var comps := DMGeometry.components(ts)
	if comps.size() == 1:
		return [ts]
	var subs: Array = []
	var boxes: Array = []
	for c in comps:
		var s := DMGeometry.subset(ts, c)
		subs.append(s)
		boxes.append(s.get_aabb().grow(eps))
	var parent := PackedInt32Array()
	parent.resize(subs.size())
	for i in subs.size():
		parent[i] = i
	for i in subs.size():
		for j in range(i + 1, subs.size()):
			if boxes[i].intersects(boxes[j]):
				DMGeometry._union(parent, i, j)
	var groups := {}
	var order: Array = []
	for i in subs.size():
		var r := DMGeometry._find(parent, i)
		if not groups.has(r):
			groups[r] = DMGeometry.TriSet.new()
			order.append(r)
		var g: DMGeometry.TriSet = groups[r]
		var s: DMGeometry.TriSet = subs[i]
		for t in s.tri_count():
			g.append_from(s, t)
	var out: Array = []
	for r in order:
		out.append(groups[r])
	return out


static func _volume_centroid(ts: DMGeometry.TriSet) -> Array:
	var vol := 0.0
	var acc := Vector3.ZERO
	for t in ts.tri_count():
		var a := ts.pos[t * 3]
		var b := ts.pos[t * 3 + 1]
		var c := ts.pos[t * 3 + 2]
		# Godot front faces are clockwise, so swap b and c for the usual formula.
		var v := a.dot(c.cross(b)) / 6.0
		vol += v
		acc += (a + b + c) * (v / 4.0)
	if absf(vol) < 1e-9:
		return [ts.get_aabb().get_center(), 0.0]
	return [acc / vol, absf(vol)]


func _fill_graph(data: DestructibleData, pieces: Array, cells: Array, bounds: AABB, eps: float) -> void:
	var n := pieces.size()
	var name_prefix: String = settings.name
	var ids := PackedStringArray()
	var centers := PackedVector3Array()
	var apos := PackedVector3Array()
	var asize := PackedVector3Array()
	var vols := PackedFloat32Array()
	var kinds := PackedStringArray()
	var boxes: Array = []
	for i in n:
		var ts: DMGeometry.TriSet = pieces[i].ts
		var ab := ts.get_aabb()
		var vc := _volume_centroid(ts)
		var c: Vector3 = vc[0]
		if not ab.grow(eps).has_point(c):
			c = ab.get_center()
		centers.append(c)
		apos.append(ab.position)
		asize.append(ab.size)
		vols.append(maxf(vc[1], ab.size.x * ab.size.y * ab.size.z * 0.1))
		kinds.append("solid")
		boxes.append(ab.grow(eps))
		if settings.use_name_prefix:
			ids.append("%s/%d" % [name_prefix, i])
		else:
			ids.append(str(i))
	# Neighbours: same or adjacent cells, touching boxes.
	var by_cell := {}
	for i in n:
		var ci: int = pieces[i].cell
		if not by_cell.has(ci):
			by_cell[ci] = []
		by_cell[ci].append(i)
	var nb_sets: Array = []
	for i in n:
		nb_sets.append({})
	var seed_to_cell := {}
	for ci in cells.size():
		seed_to_cell[cells[ci].seed_index] = ci
	for ci in by_cell:
		var cell: DMVoronoi.Cell = cells[ci]
		var cand_cells: Array = [ci]
		for s in cell.neighbors:
			if seed_to_cell.has(s):
				cand_cells.append(seed_to_cell[s])
		for i in by_cell[ci]:
			for cj in cand_cells:
				if not by_cell.has(cj):
					continue
				for j in by_cell[cj]:
					if j == i:
						continue
					if boxes[i].intersects(boxes[j]):
						nb_sets[i][j] = true
						nb_sets[j][i] = true
	var offs := PackedInt32Array()
	var lst := PackedInt32Array()
	offs.append(0)
	for i in n:
		var ks: Array = nb_sets[i].keys()
		ks.sort()
		for k in ks:
			lst.append(k)
		offs.append(lst.size())
	# Foundation.
	var side: int = int(settings.foundation_side)
	var frac: float = settings.foundation_fraction
	var found := PackedByteArray()
	var struct := PackedByteArray()
	found.resize(n)
	struct.resize(n)
	for i in n:
		struct[i] = 1
		var ab := AABB(apos[i], asize[i])
		var f := false
		match side:
			FoundationSide.BOTTOM:
				f = ab.position.y <= bounds.position.y + bounds.size.y * frac + 1e-4
			FoundationSide.TOP:
				f = ab.end.y >= bounds.end.y - bounds.size.y * frac - 1e-4
			FoundationSide.LEFT:
				f = ab.position.x <= bounds.position.x + bounds.size.x * frac + 1e-4
			FoundationSide.RIGHT:
				f = ab.end.x >= bounds.end.x - bounds.size.x * frac - 1e-4
			FoundationSide.BACK:
				f = ab.position.z <= bounds.position.z + bounds.size.z * frac + 1e-4
			FoundationSide.FRONT:
				f = ab.end.z >= bounds.end.z - bounds.size.z * frac - 1e-4
		found[i] = 1 if f else 0
	# Sections: Morton order of centres, chunks of section_size.
	var ssize := clampi(int(settings.section_size), 4, 64)
	var order: Array = []
	for i in n:
		var rel := (centers[i] - bounds.position) / bounds.size.max(Vector3.ONE * 1e-6)
		order.append([_morton(rel), i])
	order.sort_custom(func(a, b): return a[0] < b[0] or (a[0] == b[0] and a[1] < b[1]))
	var sec_of := PackedInt32Array()
	sec_of.resize(n)
	var sec_count := maxi(1, int(round(float(n) / ssize)))
	for k in order.size():
		sec_of[order[k][1]] = mini(k * sec_count / n, sec_count - 1)
	var s_off := PackedInt32Array()
	var s_lst := PackedInt32Array()
	var s_pos := PackedVector3Array()
	var s_size := PackedVector3Array()
	s_off.append(0)
	for s in sec_count:
		var sb := AABB()
		var first := true
		for i in n:
			if sec_of[i] == s:
				s_lst.append(i)
				var pb := AABB(apos[i], asize[i])
				sb = pb if first else sb.merge(pb)
				first = false
		s_off.append(s_lst.size())
		s_pos.append(sb.position)
		s_size.append(sb.size)
	data.piece_ids = ids
	data.piece_centers = centers
	data.piece_aabb_pos = apos
	data.piece_aabb_size = asize
	data.piece_volumes = vols
	data.piece_kinds = kinds
	data.piece_foundation = found
	data.piece_structural = struct
	data.neighbor_offsets = offs
	data.neighbor_list = lst
	data.piece_sections = sec_of
	data.section_count = sec_count
	data.section_offsets = s_off
	data.section_list = s_lst
	data.section_aabb_pos = s_pos
	data.section_aabb_size = s_size
	if n <= 64:
		data.mask_width = n
		data.mask_height = 1
	else:
		data.mask_width = 64
		data.mask_height = int(ceil(n / 64.0))


static func _morton(rel: Vector3) -> int:
	var x := clampi(int(rel.x * 1023.0), 0, 1023)
	var y := clampi(int(rel.y * 1023.0), 0, 1023)
	var z := clampi(int(rel.z * 1023.0), 0, 1023)
	return (_spread(y) << 2) | (_spread(x) << 1) | _spread(z)


static func _spread(v: int) -> int:
	var r := 0
	for b in 10:
		if v & (1 << b):
			r |= 1 << (b * 3)
	return r


func _build_meshes(data: DestructibleData, pieces: Array) -> void:
	var n := pieces.size()
	var slot_count := materials.size() + 1
	var interior_slot := materials.size()
	var interior: Material = settings.interior_material
	var blended := _inside_mode() == 0
	if blended:
		interior = DMMaterials.blended_interior()
	elif interior == null:
		interior = DMMaterials.coloured_interior(settings.interior_color)
	var plain_mats: Array = materials.duplicate()
	plain_mats.append(interior)
	var has_color := blended
	if not has_color:
		for c in source.col:
			if c != Color.WHITE:
				has_color = true
				break
	var shader_cache := {}
	var mask_mats: Array = []
	for m in plain_mats:
		mask_mats.append(DMMaterials.make_mask_material(m, shader_cache))
	# Pieces mesh (one surface per material slot).
	var pieces_mesh := ArrayMesh.new()
	pieces_mesh.resource_name = "%s_pieces" % settings.name
	for slot in slot_count:
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		var any := false
		for i in n:
			var ts: DMGeometry.TriSet = pieces[i].ts
			var uv2 := Vector2(i, data.piece_sections[i])
			for t in ts.tri_count():
				var ms := ts.mat[t]
				if (ms if ms >= 0 else interior_slot) != slot:
					continue
				any = true
				for k in 3:
					var vi := t * 3 + k
					st.set_normal(ts.nrm[vi])
					st.set_uv(ts.uv[vi])
					st.set_uv2(uv2)
					if has_color:
						st.set_color(ts.col[vi])
					st.add_vertex(ts.pos[vi])
		if not any:
			continue
		st.index()
		st.generate_tangents()
		st.commit(pieces_mesh)
		pieces_mesh.surface_set_material(pieces_mesh.get_surface_count() - 1, mask_mats[slot])
	data.pieces_mesh = pieces_mesh
	if cancelled:
		return
	# Debris mesh and convex shape per piece.
	var pm: Array[Mesh] = []
	var surf: Array = []   # per piece: [[material slot, mesh arrays], ...] (for merging rubble in game)
	var shapes: Array[Shape3D] = []
	var static_shapes: Array[Shape3D] = []
	var exact := int(settings.collision) == 0
	for i in n:
		var ts: DMGeometry.TriSet = pieces[i].ts
		var c := data.piece_centers[i]
		var mesh := ArrayMesh.new()
		var psurf: Array = []
		for slot in slot_count:
			var st := SurfaceTool.new()
			st.begin(Mesh.PRIMITIVE_TRIANGLES)
			var any := false
			for t in ts.tri_count():
				var ms := ts.mat[t]
				if (ms if ms >= 0 else interior_slot) != slot:
					continue
				any = true
				for k in 3:
					var vi := t * 3 + k
					st.set_normal(ts.nrm[vi])
					st.set_uv(ts.uv[vi])
					if has_color:
						st.set_color(ts.col[vi])
					st.add_vertex(ts.pos[vi] - c)
			if not any:
				continue
			st.index()
			st.generate_tangents()
			var arrs := st.commit_to_arrays()
			mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrs)
			mesh.surface_set_material(mesh.get_surface_count() - 1, plain_mats[slot])
			psurf.append([slot, arrs])
		pm.append(mesh)
		surf.append(psurf)
		var shape: Shape3D = _debris_hull(ts.pos, c)
		if shape == null or (shape is ConvexPolygonShape3D and (shape as ConvexPolygonShape3D).points.size() < 4):
			var bx := BoxShape3D.new()
			bx.size = data.piece_aabb_size[i].max(Vector3.ONE * 0.01)
			shape = bx
		shapes.append(shape)
		if exact:
			# A convex hull covers the gaps of an L-shaped corner piece, a doorway or a hollow part:
			# that is where players hit invisible walls. Standing pieces never move, so they can use
			# their own triangles (centred like the hull).
			var faces := PackedVector3Array()
			faces.resize(ts.pos.size())
			for k in ts.pos.size():
				faces[k] = ts.pos[k] - c
			var cps := ConcavePolygonShape3D.new()
			cps.backface_collision = true
			cps.set_faces(faces)
			static_shapes.append(cps)
		if i % 8 == 0:
			_set_progress(0.85 + 0.1 * float(i + 1) / n)
		if cancelled:
			return
	data.piece_meshes = pm
	data.piece_surfaces = surf
	data.piece_materials.assign(plain_mats)
	data.piece_shapes = shapes
	data.piece_static_shapes = static_shapes
	# Intact surface per section (outer faces only, original materials).
	var intact := DestructibleIntactSet.new()
	var im: Array[Mesh] = []
	for s in data.section_count:
		var mesh := ArrayMesh.new()
		for slot in materials.size():
			var st := SurfaceTool.new()
			st.begin(Mesh.PRIMITIVE_TRIANGLES)
			var any := false
			for k2 in range(data.section_offsets[s], data.section_offsets[s + 1]):
				var i := data.section_list[k2]
				var ts: DMGeometry.TriSet = pieces[i].ts
				for t in ts.tri_count():
					if ts.tag[t] != -1 or ts.mat[t] != slot:
						continue
					any = true
					for k in 3:
						var vi := t * 3 + k
						st.set_normal(ts.nrm[vi])
						st.set_uv(ts.uv[vi])
						if has_color:
							st.set_color(ts.col[vi])
						st.add_vertex(ts.pos[vi])
			if not any:
				continue
			st.index()
			st.generate_tangents()
			st.commit(mesh)
			mesh.surface_set_material(mesh.get_surface_count() - 1, materials[slot])
		im.append(mesh)
	intact.meshes = im
	data.intact = intact
	# Whole-object hull (rigid preset).
	var all := PackedVector3Array()
	for i in n:
		var ts: DMGeometry.TriSet = pieces[i].ts
		all.append_array(ts.pos)
	var hull_mesh := ArrayMesh.new()
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = all
	hull_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_POINTS, arr)
	data.hull_shape = hull_mesh.create_convex_shape(true, false)


## Debris collision: the piece's outermost point in each of 42 directions (a convex hull of at most 42
## points). A full hull of a big piece can have hundreds of points, and building it the first time the
## chunk flies made the first blast stutter.
static var _hull_dirs := PackedVector3Array()


static func _debris_hull(pts: PackedVector3Array, center: Vector3) -> Shape3D:
	if _hull_dirs.is_empty():
		var t := (1.0 + sqrt(5.0)) / 2.0
		var base := [Vector3(-1, t, 0), Vector3(1, t, 0), Vector3(-1, -t, 0), Vector3(1, -t, 0),
			Vector3(0, -1, t), Vector3(0, 1, t), Vector3(0, -1, -t), Vector3(0, 1, -t),
			Vector3(t, 0, -1), Vector3(t, 0, 1), Vector3(-t, 0, -1), Vector3(-t, 0, 1)]
		var dirs := PackedVector3Array()
		for v in base:
			dirs.append((v as Vector3).normalized())
		# Edge midpoints of the icosahedron: 30 more directions.
		for i in base.size():
			for j in range(i + 1, base.size()):
				if (base[i] as Vector3).distance_to(base[j]) < 2.1:
					dirs.append(((base[i] as Vector3) + (base[j] as Vector3)).normalized())
		_hull_dirs = dirs
	if pts.size() < 4:
		return null
	var best := {}
	for dv in _hull_dirs:
		var bi := 0
		var bd := -INF
		for i in pts.size():
			var dd := dv.dot(pts[i])
			if dd > bd:
				bd = dd
				bi = i
		best[bi] = true
	var hull := PackedVector3Array()
	for i in best:
		hull.append(pts[i] - center)
	if hull.size() < 4:
		return null
	var sh := ConvexPolygonShape3D.new()
	sh.points = hull
	return sh


# ---------------------------------------------------------------------------
# Character parts
# ---------------------------------------------------------------------------

## Builds the source for a character part: triangles weighted mostly to `bone`
## (and its children) in the bind pose, closed into a solid, in bone-local space.
## Returns an error string ("" when fine).
func setup_from_skinned(mi: MeshInstance3D, skeleton: Skeleton3D, bone: int, p_settings := {}) -> String:
	for k in p_settings:
		settings[k] = p_settings[k]
	var mesh := mi.mesh
	if mesh == null:
		return "This mesh node has no mesh."
	var bone_set := {}
	_collect_bones(skeleton, bone, bone_set)
	var skin := mi.skin
	# Map bind index -> skeleton bone.
	var bind_to_bone := {}
	var bone_bind := -1
	if skin != null:
		for b in skin.get_bind_count():
			var bb := skin.get_bind_bone(b)
			if bb < 0:
				bb = skeleton.find_bone(skin.get_bind_name(b))
			bind_to_bone[b] = bb
			if bb == bone:
				bone_bind = b
	# Mesh space -> bone local space.
	var to_bone: Transform3D
	if skin != null and bone_bind >= 0:
		to_bone = skin.get_bind_pose(bone_bind)
	else:
		var mesh_to_skel := skeleton.global_transform.affine_inverse() * mi.global_transform if mi.is_inside_tree() and skeleton.is_inside_tree() else Transform3D.IDENTITY
		to_bone = skeleton.get_bone_global_rest(bone).affine_inverse() * mesh_to_skel
	source = DMGeometry.TriSet.new()
	materials.clear()
	for s in mesh.get_surface_count():
		materials.append(mi.get_surface_override_material(s) if mi.get_surface_override_material(s) else mesh.surface_get_material(s))
		var arr := mesh.surface_get_arrays(s)
		var bones = arr[Mesh.ARRAY_BONES]
		var weights = arr[Mesh.ARRAY_WEIGHTS]
		if bones == null or weights == null:
			continue
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var influences := 8 if (mesh.surface_get_format(s) & Mesh.ARRAY_FLAG_USE_8_BONE_WEIGHTS) else 4
		var vw := PackedFloat32Array()
		vw.resize(verts.size())
		for v in verts.size():
			var w := 0.0
			for k in influences:
				var bi: int = bones[v * influences + k]
				var bb: int = bind_to_bone.get(bi, bi) if skin != null else bi
				if bone_set.has(bb):
					w += weights[v * influences + k]
			vw[v] = w
		var ts := DMGeometry.triset_from_mesh(_single_surface(mesh, s))
		var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX] if arr[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
		var tcount := ts.tri_count()
		for t in tcount:
			var w3 := 0.0
			for k in 3:
				var vi: int = idx[t * 3 + k] if not idx.is_empty() else t * 3 + k
				w3 += vw[vi]
			if w3 / 3.0 > 0.5:
				ts.mat[t] = s
				source.append_from(ts, t)
	if source.tri_count() == 0:
		return "No triangles are mostly weighted to this bone."
	source = source.transformed(to_bone)
	DMGeometry.close_boundaries(source, settings.interior_uv_scale)
	prepare_colours()
	settings.bone_name = skeleton.get_bone_name(bone)
	settings.preset = DestructibleData.Preset.CHARACTER_PART
	settings.foundation_side = FoundationSide.NONE
	return ""


static func _single_surface(mesh: Mesh, s: int) -> ArrayMesh:
	var am := ArrayMesh.new()
	var arr := mesh.surface_get_arrays(s)
	arr[Mesh.ARRAY_BONES] = null
	arr[Mesh.ARRAY_WEIGHTS] = null
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	return am


static func _collect_bones(sk: Skeleton3D, b: int, out: Dictionary) -> void:
	out[b] = true
	for c in sk.get_bone_children(b):
		_collect_bones(sk, c, out)
