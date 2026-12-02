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


## Opens the panel on a node. part = "Make Destructible Part".
func open_for_node(n: Node, part: bool) -> void:
	panel.set_source(Ops.source_from_node(n, part))
	_focus_panel()


func open_for_file(path: String) -> void:
	panel.set_source(Ops.source_from_file(path))
	_focus_panel()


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
	if nodes.size() != 1:
		return
	var n: Node = nodes[0]
	var part := Ops.find_destructible_part(n) != null or n is Skeleton3D or n is BoneAttachment3D
	if part or n is Destructible3D or Ops.find_destructible(n) != null or Ops.has_meshes(n):
		if panel.src.get("node") == n:
			return
		panel.set_source(Ops.source_from_node(n, part))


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
