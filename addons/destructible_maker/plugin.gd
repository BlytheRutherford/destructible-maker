@tool
extends EditorPlugin
## Destructible Maker editor plugin.

const Ops := preload("res://addons/destructible_maker/editor/dm_scene_ops.gd")
const PanelScript := preload("res://addons/destructible_maker/editor/maker_panel.gd")
const MenuScript := preload("res://addons/destructible_maker/editor/dm_context_menu.gd")
const UpdaterScript := preload("res://addons/destructible_maker/editor/dm_updater.gd")
const AUTOLOAD := "DestructionServer"
const AUTOLOAD_PATH := "res://addons/destructible_maker/runtime/destruction_server.gd"

var panel: Control
var _dock: ScrollContainer
var _menus: Array = []
var updater: Node
# Right-click on an object in the 3D view (a quick click; holding and dragging still moves the camera).
var _rmb_vp := -1
var _rmb_pos := Vector2.ZERO
var _rmb_moved := 0.0
var _rmb_time := 0
var _vp_menu: PopupMenu
var _vp_target: Node
var _vp_icon: Texture2D
var _vp_part_icon: Texture2D
var vp_menu_opens := 0  # how many times the 3D-view menu was shown (tests)


func _enable_plugin() -> void:
	if not ProjectSettings.has_setting("autoload/" + AUTOLOAD):
		add_autoload_singleton(AUTOLOAD, AUTOLOAD_PATH)


func _disable_plugin() -> void:
	if ProjectSettings.has_setting("autoload/" + AUTOLOAD):
		remove_autoload_singleton(AUTOLOAD)


func _enter_tree() -> void:
	var icon: Texture2D = load("res://addons/destructible_maker/icons/maker.svg")
	var part_icon: Texture2D = load("res://addons/destructible_maker/icons/destructible_part_3d.svg")
	panel = PanelScript.new()
	panel.plugin = self
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	# The panel sits in a ScrollContainer so its word-wrapped labels are measured
	# at the real dock width. Without this, the labels report thousands of pixels
	# of minimum height and push other docks off screen (seen on Godot 4.8).
	_dock = ScrollContainer.new()
	_dock.name = "Destructible"
	_dock.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_dock.add_child(panel)
	add_control_to_dock(DOCK_SLOT_RIGHT_UL, _dock)
	for slot in [EditorContextMenuPlugin.CONTEXT_SLOT_SCENE_TREE, EditorContextMenuPlugin.CONTEXT_SLOT_FILESYSTEM]:
		var m := MenuScript.new()
		m.plugin = self
		m.slot = slot
		m.icon = icon
		m.part_icon = part_icon
		add_context_menu_plugin(slot, m)
		_menus.append(m)
	EditorInterface.get_selection().selection_changed.connect(_on_selection_changed)
	_vp_icon = icon
	_vp_part_icon = part_icon
	_vp_menu = PopupMenu.new()
	_vp_menu.name = "DMViewportMenu"
	_vp_menu.id_pressed.connect(_on_vp_menu)
	EditorInterface.get_base_control().add_child(_vp_menu)
	# Update check: once a day, a few seconds after the editor opens (never in exported games).
	updater = UpdaterScript.new()
	updater.name = "DMUpdater"
	add_child(updater)
	panel.set_updater(updater)
	if OS.get_environment("DM_SELFTEST") == "":
		get_tree().create_timer(8.0).timeout.connect(func() -> void:
			if is_instance_valid(updater):
				updater.check())
	if OS.get_environment("DM_SELFTEST") != "":
		var t: Node = load("res://tests/editor_selftest.gd").new()
		t.plugin = self
		add_child(t)


func _exit_tree() -> void:
	if EditorInterface.get_selection().selection_changed.is_connected(_on_selection_changed):
		EditorInterface.get_selection().selection_changed.disconnect(_on_selection_changed)
	if is_instance_valid(_vp_menu):
		_vp_menu.queue_free()
	for m in _menus:
		remove_context_menu_plugin(m)
	_menus.clear()
	if panel:
		panel.free_preview()
		remove_control_from_docks(_dock)
		_dock.queue_free()
		_dock = null
		panel = null


func _get_plugin_name() -> String:
	return "Destructible Maker"


func _get_plugin_icon() -> Texture2D:
	return load("res://addons/destructible_maker/icons/maker.svg")


## Opens the panel on a node and, with "Bake automatically" on, bakes it right away.
## part = "Make Destructible Part" (always waits for Bake, so the bone can be checked first).
func open_for_node(n: Node, part: bool) -> void:
	panel.set_source(Ops.source_from_node(n, part))
	_focus_panel()
	var kind: int = panel.src.get("kind", Ops.Kind.NONE)
	# Already destructible: Make Destructible bakes it again with the dock's settings.
	if not part and (kind == Ops.Kind.MESH or kind == Ops.Kind.REBAKE):
		panel.auto_bake()


func open_for_file(path: String) -> void:
	panel.set_source(Ops.source_from_file(path))
	_focus_panel()
	if panel.src.get("kind", Ops.Kind.NONE) == Ops.Kind.FILE:
		panel.auto_bake()


# ---------------------------------------------------------------------------
# Right-click menu in the 3D view
# ---------------------------------------------------------------------------

func _input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index != MOUSE_BUTTON_RIGHT:
			return
		if mb.pressed:
			_rmb_vp = -1
			if mb.alt_pressed or mb.shift_pressed or mb.ctrl_pressed or mb.meta_pressed:
				return
			_rmb_vp = _viewport_at(mb.position)
			_rmb_pos = mb.position
			_rmb_moved = 0.0
			_rmb_time = Time.get_ticks_msec()
		elif _rmb_vp >= 0:
			var vp := _rmb_vp
			_rmb_vp = -1
			# A drag or a long hold is camera look-around, not a click.
			if _rmb_moved > 6.0 or Time.get_ticks_msec() - _rmb_time > 450:
				return
			_viewport_click.call_deferred(vp, _rmb_pos)
	elif event is InputEventMouseMotion and _rmb_vp >= 0:
		_rmb_moved += (event as InputEventMouseMotion).relative.length()


## Which 3D view (0-3) is under `pos` (root window coordinates), or -1.
func _viewport_at(pos: Vector2) -> int:
	for i in 4:
		var sv := EditorInterface.get_editor_viewport_3d(i)
		if sv == null:
			continue
		var c := sv.get_parent() as Control
		if c and c.is_visible_in_tree() and c.get_global_rect().has_point(pos):
			var hov := c.get_viewport().gui_get_hovered_control()
			if hov is BaseButton or hov is LineEdit or hov is Range:
				return -1  # a button or field drawn over the 3D view
			return i
	return -1


func _viewport_click(vp: int, pos: Vector2) -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null or panel == null:
		return
	var sv := EditorInterface.get_editor_viewport_3d(vp)
	var c := sv.get_parent() as Control
	var local: Vector2 = c.get_global_transform().affine_inverse() * pos
	local *= Vector2(sv.size) / c.size
	var cam := sv.get_camera_3d()
	if cam == null:
		return
	var hit := pick_node(root, cam.project_ray_origin(local), cam.project_ray_normal(local))
	if hit == null:
		return
	var target := pick_target(root, hit)
	if target == null:
		return
	_vp_target = target
	var sel := EditorInterface.get_selection()
	sel.clear()
	sel.add_node(target)
	_vp_menu.clear()
	var again := target is Destructible3D or Ops.find_destructible(target) != null
	_vp_menu.add_icon_item(_vp_icon, ("Re-bake: %s" if again else "Make Destructible: %s") % target.name, 0)
	var skinned := hit is MeshInstance3D and Ops.is_skinned(hit)
	if skinned or target is Skeleton3D or Ops.find_destructible_part(target) != null:
		_vp_menu.add_icon_item(_vp_part_icon, "Make Destructible Part", 1)
	_vp_menu.reset_size()
	_vp_menu.popup_on_parent(Rect2i(Vector2i(pos), Vector2i.ZERO))
	vp_menu_opens += 1


func _on_vp_menu(id: int) -> void:
	if not is_instance_valid(_vp_target):
		return
	if id == 1:
		var sk: Node = _vp_target
		for n in _vp_target.find_children("*", "Skeleton3D", true, false):
			sk = n
			break
		open_for_node(sk, true)
	else:
		open_for_node(_vp_target, false)


## The visible mesh in the edited scene that the ray hits first (exact triangles, not boxes).
static func pick_node(root: Node, from: Vector3, dir: Vector3) -> GeometryInstance3D:
	var ids := RenderingServer.instances_cull_ray(from, from + dir * 100000.0, root.get_viewport().find_world_3d().scenario)
	var best: GeometryInstance3D = null
	var best_d := INF
	for id in ids:
		var o := instance_from_id(id)
		if not (o is GeometryInstance3D):
			continue
		var g := o as GeometryInstance3D
		if not (g == root or root.is_ancestor_of(g)) or not g.is_visible_in_tree():
			continue
		var d := _ray_distance(g, from, dir)
		if d >= 0.0 and d < best_d:
			best_d = d
			best = g
	return best


static func _ray_distance(g: GeometryInstance3D, from: Vector3, dir: Vector3) -> float:
	var mesh: Mesh = null
	var xf := g.global_transform
	if g is MeshInstance3D:
		mesh = (g as MeshInstance3D).mesh
	elif g is CSGShape3D and (g as CSGShape3D).is_root_shape():
		var m: Array = (g as CSGShape3D).get_meshes()
		if m.size() >= 2:
			mesh = m[1]
			xf = xf * (m[0] as Transform3D)
	if mesh == null:
		return -1.0
	var inv := xf.affine_inverse()
	var lf := inv * from
	var ld := (inv.basis * dir).normalized()
	if not mesh.get_aabb().grow(0.01).intersects_ray(lf, ld):
		return -1.0
	var faces := mesh.get_faces()
	var best := INF
	for i in range(0, faces.size() - 2, 3):
		var h: Variant = Geometry3D.ray_intersects_triangle(lf, ld, faces[i], faces[i + 1], faces[i + 2])
		if h == null:
			h = Geometry3D.ray_intersects_triangle(lf, ld, faces[i], faces[i + 2], faces[i + 1])
		if h != null:
			best = minf(best, (xf * (h as Vector3) - from).length())
	return best if best < INF else -1.0


## What a click on `hit` should break: the destructible it belongs to, else the model it came
## from (the nearest instanced scene, e.g. a dropped-in .glb or .fbx), else the mesh itself.
static func pick_target(root: Node, hit: Node) -> Node:
	var p := hit
	while p and p != root:
		if p is Destructible3D or Ops.find_destructible(p) != null:
			return p
		p = p.get_parent()
	if hit is CSGShape3D:
		var top := hit
		while top.get_parent() is CSGShape3D and top.get_parent() != root:
			top = top.get_parent()
		return top
	p = hit
	while p and p != root:
		if p.scene_file_path != "":
			return p
		p = p.get_parent()
	# Not part of an instanced model: the node the user made (skip internal helper nodes).
	p = hit
	while p and p != root and p.owner != root and p.owner != null:
		p = p.get_parent()
	return p if p != root else hit


func _focus_panel() -> void:
	# Godot 4.6+ wraps plugin docks in an EditorDock; older versions use a TabContainer.
	var p := _dock.get_parent()
	if p and p.has_method("make_visible"):
		p.call("make_visible")
		return
	var tabs := p as TabContainer
	if tabs:
		var i := tabs.get_tab_idx_from_control(_dock)
		if i >= 0:
			tabs.current_tab = i


## Follow the selection while the panel isn't busy.
func _on_selection_changed() -> void:
	if panel == null or panel.is_baking():
		return
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	if nodes.is_empty():
		panel.hide_preview()
		return
	if nodes.size() != 1:
		return
	var n: Node = nodes[0]
	var part := Ops.find_destructible_part(n) != null or n is Skeleton3D or n is BoneAttachment3D
	if part or n is Destructible3D or Ops.find_destructible(n) != null or Ops.has_meshes(n):
		if panel.src.get("node") == n:
			panel.show_preview()
			return
		panel.set_source(Ops.source_from_node(n, part))
	else:
		# Something that can't break (a light, a camera): the cracks of the last model would only confuse.
		panel.hide_preview()


# Impact-point picking: click on the mesh in the 3D view.
func _handles(object: Object) -> bool:
	return object is Node3D and (object is Destructible3D or object is Skeleton3D or Ops.has_meshes(object))


func _forward_3d_gui_input(cam: Camera3D, event: InputEvent) -> int:
	if panel and panel.is_picking() and event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT and mb.pressed:
			panel.pick_from_camera(cam, mb.position)
			return EditorPlugin.AFTER_GUI_INPUT_STOP
	return EditorPlugin.AFTER_GUI_INPUT_PASS


# Called through undo/redo.
func _dm_set_owner(n: Node, owner_node: Node) -> void:
	n.owner = owner_node


func _dm_restore_owners(base: Node, owners: Array) -> void:
	for e in owners:
		var n := base.get_node_or_null(e[0])
		if n and is_instance_valid(e[1]):
			n.owner = e[1]
