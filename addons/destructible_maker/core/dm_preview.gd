@tool
class_name DMPreview
extends RefCounted
## Crack lines for the live preview (computed on a worker thread).
## Small meshes: the real cracks on the surface. Big ones: the cell outlines.

const SURFACE_BUDGET := 1500000

var lines := PackedVector3Array()
var colors := PackedColorArray()
var seed_count := 0
var surface_mode := false
var cancelled := false


func compute(source: DMGeometry.TriSet, settings: Dictionary) -> void:
	lines.clear()
	colors.clear()
	if source == null or source.tri_count() == 0:
		return
	var bounds := source.get_aabb()
	var inside := DMGeometry.InsideTester.new()
	inside.build(source)
	var impact = settings.get("impact_point", null)
	if impact == null:
		impact = bounds.get_center()
	var seeds := DMVoronoi.make_seeds(bounds, int(settings.get("piece_count", 32)), int(settings.get("seed", 1)), int(settings.get("pattern", 0)), impact, inside)
	seed_count = seeds.size()
	var box := bounds.grow(maxf(bounds.get_longest_axis_size() * 0.01, 0.001))
	var cells := DMVoronoi.build_cells(seeds, box, Callable(), func() -> bool: return cancelled)
	if cancelled:
		return
	surface_mode = source.tri_count() * cells.size() * 7 <= SURFACE_BUDGET
	var comps: Array = []
	if surface_mode:
		for c in DMGeometry.components(source):
			comps.append([c, DMGeometry.subset(source, c).get_aabb()])
	for ci in cells.size():
		if cancelled:
			return
		var cell: DMVoronoi.Cell = cells[ci]
		for f in cell.faces:
			var j: int = f.tag
			if j < 0 or j < cell.seed_index:
				continue
			var col := _pair_color(cell.seed_index, j)
			var poly: PackedVector3Array = f.poly
			if not surface_mode:
				for k in poly.size():
					lines.append(poly[k])
					lines.append(poly[(k + 1) % poly.size()])
					colors.append(col)
					colors.append(col)
				continue
			var n := (poly[1] - poly[0]).cross(poly[2] - poly[0]).normalized()
			var d := n.dot(poly[0])
			var bas := DMGeometry.plane_basis(n)
			var u: Vector3 = bas[0]
			var v: Vector3 = bas[1]
			var face2 := PackedVector2Array()
			var fab := AABB(poly[0], Vector3.ZERO)
			for p in poly:
				face2.append(Vector2(u.dot(p), v.dot(p)))
				fab = fab.expand(p)
			for c in comps:
				if not (c[1] as AABB).grow(1e-4).intersects(fab.grow(1e-4)):
					continue
				var segs := DMGeometry.slice_segments(source, c[0], n, d)
				var k2 := 0
				while k2 + 1 < segs.size():
					var a := segs[k2]
					var b := segs[k2 + 1]
					k2 += 2
					var pl := PackedVector2Array([Vector2(u.dot(a), v.dot(a)), Vector2(u.dot(b), v.dot(b))])
					for piece in Geometry2D.intersect_polyline_with_polygon(pl, face2):
						for q in range(piece.size() - 1):
							var p0: Vector2 = piece[q]
							var p1: Vector2 = piece[q + 1]
							lines.append(n * d + u * p0.x + v * p0.y)
							lines.append(n * d + u * p1.x + v * p1.y)
							colors.append(col)
							colors.append(col)


static func _pair_color(a: int, b: int) -> Color:
	var h := fmod((a * 0.61803398875 + b * 0.41421356) , 1.0)
	return Color.from_hsv(h, 0.75, 1.0, 0.9)


## Builds a lines mesh for the viewport.
func build_mesh() -> ArrayMesh:
	var am := ArrayMesh.new()
	if lines.is_empty():
		return am
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = lines
	arr[Mesh.ARRAY_COLOR] = colors
	am.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arr)
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.vertex_color_use_as_albedo = true
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.no_depth_test = true
	m.render_priority = 10
	am.surface_set_material(0, m)
	return am
