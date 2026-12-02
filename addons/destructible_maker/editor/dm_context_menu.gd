@tool
extends EditorContextMenuPlugin
## Right-click menu entries: "Make Destructible" / "Make Destructible Part"
## in the Scene tree, and "Make Destructible" on model files in the FileSystem. With "Bake automatically"
## on (the default) it bakes right away; the dock then shows the settings to fine-tune.

const Ops := preload("res://addons/destructible_maker/editor/dm_scene_ops.gd")

var plugin: EditorPlugin
var slot := 0
var icon: Texture2D
var part_icon: Texture2D


func _popup_menu(paths: PackedStringArray) -> void:
	if slot == EditorContextMenuPlugin.CONTEXT_SLOT_FILESYSTEM:
		for p in paths:
			if Ops.is_source_file(p):
				add_context_menu_item("Make Destructible", _on_file, icon)
				return
		return
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	if nodes.size() != 1:
		return
	var n: Node = nodes[0]
	if n is Destructible3D or Ops.find_destructible(n) != null or Ops.has_meshes(n):
		add_context_menu_item("Make Destructible", _on_node, icon)
	var skinned := n is MeshInstance3D and Ops.is_skinned(n)
	if n is Skeleton3D or n is BoneAttachment3D or skinned or n is DestructiblePart3D:
		add_context_menu_item("Make Destructible Part", _on_part, part_icon)


func _on_file(paths) -> void:
	for p in paths:
		if Ops.is_source_file(p):
			plugin.open_for_file(p)
			return


func _on_node(_paths) -> void:
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	if nodes.size() == 1:
		plugin.open_for_node(nodes[0], false)


func _on_part(_paths) -> void:
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	if nodes.size() == 1:
		plugin.open_for_node(nodes[0], true)
