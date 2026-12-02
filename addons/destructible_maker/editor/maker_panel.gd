@tool
extends VBoxContainer
## The Destructible Maker dock: settings, live crack preview, Bake with
## progress and Cancel, piece count and plain-word warnings.

const Ops := preload("res://addons/destructible_maker/editor/dm_scene_ops.gd")

signal bake_finished(ok: bool, info: Dictionary)

var plugin: EditorPlugin

# Source ---------------------------------------------------------------
var src := {}
var _source_ts: DMGeometry.TriSet
var _source_xf := Transform3D.IDENTITY
var _has_xf := false
var _impact_point = null

# Background work -----------------------------------------------------
var _preview_task := -1
var _preview_job: DMPreview
var _preview_dirty := false
var _preview_timer := 0.0
var _preview_node: MeshInstance3D
var _analysis := {}

var _bake_task := -1
var _baker: DMBaker
var _bake_src := {}
var _bake_dir := ""
var _bake_started := 0

# UI -------------------------------------------------------------------
var _source_label: Label
var _bone_row: HBoxContainer
var _bone_pick: OptionButton
var _size_slider: HSlider
var _size_spin: SpinBox
var _seed_spin: SpinBox
var _pattern: OptionButton
var _impact_row: HBoxContainer
var _pick_btn: Button
var _impact_label: Label
var _foundation: OptionButton
var _interior: EditorResourcePicker
var _in_match: CheckBox
var _in_color: ColorPickerButton
var _preset: OptionButton
var _support: CheckBox
var _explosions: CheckBox
var _hits: CheckBox
var _hp_spin: SpinBox
var _mp: CheckBox
var _debris: HSlider
var _debris_label: Label
var _broken: OptionButton
var _preview_check: CheckBox
var _collision: OptionButton
var _max_tris: SpinBox
var _simplified_from := 0
var _info: Label
var _warn: Label
var _bake_btn: Button
var _cancel_btn: Button
var _progress: ProgressBar
var _status: Label
var _building_ui := false
var _auto_check: CheckBox
var _quiet := 0              # > 0 while settings change from code (no auto re-bake)
var _rebake_timer := -1.0     # counts down to an automatic re-bake after a setting changes
const SETTING_AUTO := "destructible_maker/bake_automatically"
var _update_box: VBoxContainer
var _update_label: Label
var _update_btn: Button
var _updater: Node


func _init() -> void:
	name = "Destructible"
	custom_minimum_size = Vector2(240, 0)
	add_theme_constant_override("separation", 6)
	_build_ui()


func _build_ui() -> void:
	_building_ui = true
	var title := Label.new()
	title.text = "Destructible Maker"
	title.add_theme_font_size_override("font_size", 16)
	add_child(title)
	# Update banner (hidden until a newer version is found).
	_update_box = VBoxContainer.new()
	_update_box.visible = false
	_update_label = Label.new()
	_update_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_update_label.add_theme_color_override("font_color", Color(0.55, 0.85, 1.0))
	_update_box.add_child(_update_label)
	var ub := HBoxContainer.new()
	_update_btn = Button.new()
	_update_btn.text = "Update now"
	_update_btn.size_flags_horizontal = SIZE_EXPAND_FILL
	_update_btn.pressed.connect(func() -> void:
		if _updater:
			_update_btn.disabled = true
			_update_label.text = "Downloading the update…"
			_updater.install_update())
	ub.add_child(_update_btn)
	var notes := Button.new()
	notes.text = "Release notes"
	notes.pressed.connect(func() -> void:
		if _updater:
			OS.shell_open(_updater.notes_url))
	ub.add_child(notes)
	_update_box.add_child(ub)
	add_child(_update_box)
	var ver := Label.new()
	ver.text = "v" + _plugin_version() + "  •  free, by Blythe Rutherford"
	ver.add_theme_color_override("font_color", Color(1, 1, 1, 0.45))
	ver.add_theme_font_size_override("font_size", 11)
	add_child(ver)
	_source_label = Label.new()
	_source_label.text = "Right-click any model (in the 3D view, the Scene dock or the FileSystem) and choose Make Destructible."
	_source_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_source_label)

	_bone_row = _row("Bone")
	_bone_pick = OptionButton.new()
	_bone_pick.size_flags_horizontal = SIZE_EXPAND_FILL
	_bone_pick.item_selected.connect(func(_i: int) -> void: _reload_part_source())
	_bone_row.add_child(_bone_pick)
	_bone_row.visible = false

	add_child(HSeparator.new())
	# Piece size: Chunky ... Fine, with the number shown.
	var size_head := HBoxContainer.new()
	var l1 := Label.new()
	l1.text = "Piece size"
	l1.size_flags_horizontal = SIZE_EXPAND_FILL
	size_head.add_child(l1)
	_size_spin = SpinBox.new()
	_size_spin.min_value = 1
	_size_spin.max_value = 10000
	_size_spin.value = 32
	_size_spin.suffix = "pieces"
	_size_spin.custom_minimum_size = Vector2(170, 0)
	_size_spin.tooltip_text = "How many pieces to aim for."
	_size_spin.value_changed.connect(_on_size_spin)
	size_head.add_child(_size_spin)
	add_child(size_head)
	var srow := HBoxContainer.new()
	var lc := Label.new()
	lc.text = "Chunky"
	srow.add_child(lc)
	_size_slider = HSlider.new()
	_size_slider.min_value = 4
	_size_slider.max_value = 256
	_size_slider.exp_edit = true
	_size_slider.step = 1
	_size_slider.value = 32
	_size_slider.size_flags_horizontal = SIZE_EXPAND_FILL
	_size_slider.value_changed.connect(_on_size_slider)
	srow.add_child(_size_slider)
	var lf := Label.new()
	lf.text = "Fine"
	srow.add_child(lf)
	add_child(srow)

	var seed_row := _row("Seed")
	_seed_spin = SpinBox.new()
	_seed_spin.min_value = 0
	_seed_spin.max_value = 999999
	_seed_spin.value = 1
	_seed_spin.size_flags_horizontal = SIZE_EXPAND_FILL
	_seed_spin.value_changed.connect(func(_v: float) -> void: _settings_changed())
	seed_row.add_child(_seed_spin)
	var shuffle := Button.new()
	shuffle.text = "Shuffle cracks"
	shuffle.pressed.connect(func() -> void: _seed_spin.value = randi() % 999999)
	seed_row.add_child(shuffle)

	var pat_row := _row("Pattern")
	_pattern = OptionButton.new()
	_pattern.add_item("Uniform", DMVoronoi.Pattern.UNIFORM)
	_pattern.add_item("Impact-focused", DMVoronoi.Pattern.IMPACT)
	_pattern.add_item("Layered (bricks)", DMVoronoi.Pattern.LAYERED)
	_pattern.size_flags_horizontal = SIZE_EXPAND_FILL
	_pattern.item_selected.connect(func(_i: int) -> void:
		_impact_row.visible = _pattern.get_selected_id() == DMVoronoi.Pattern.IMPACT
		_settings_changed())
	pat_row.add_child(_pattern)
	_impact_row = HBoxContainer.new()
	_pick_btn = Button.new()
	_pick_btn.text = "Pick impact point"
	_pick_btn.toggle_mode = true
	_pick_btn.tooltip_text = "Then click on the mesh in the 3D view."
	_impact_row.add_child(_pick_btn)
	_impact_label = Label.new()
	_impact_label.text = "centre"
	_impact_label.size_flags_horizontal = SIZE_EXPAND_FILL
	_impact_row.add_child(_impact_label)
	var center := Button.new()
	center.text = "Centre"
	center.pressed.connect(func() -> void:
		_impact_point = null
		_impact_label.text = "centre"
		_settings_changed())
	_impact_row.add_child(center)
	_impact_row.visible = false
	add_child(_impact_row)

	var found_row := _row("Foundation")
	_foundation = OptionButton.new()
	for item in [["None (free-standing)", DMBaker.FoundationSide.NONE], ["Bottom", DMBaker.FoundationSide.BOTTOM], ["Top", DMBaker.FoundationSide.TOP], ["Left (-X)", DMBaker.FoundationSide.LEFT], ["Right (+X)", DMBaker.FoundationSide.RIGHT], ["Back (-Z)", DMBaker.FoundationSide.BACK], ["Front (+Z)", DMBaker.FoundationSide.FRONT]]:
		_foundation.add_item(item[0], item[1])
	_foundation.select(1)
	_foundation.tooltip_text = "Pieces touching this side hold everything up."
	_foundation.size_flags_horizontal = SIZE_EXPAND_FILL
	found_row.add_child(_foundation)

	var inside_row := _row("Inside colour")
	_in_match = CheckBox.new()
	_in_match.text = "Match outside"
	_in_match.button_pressed = true
	_in_match.tooltip_text = "On: the broken insides take the colour of the outside next to them.\nOff: they use the colour on the right."
	inside_row.add_child(_in_match)
	_in_color = ColorPickerButton.new()
	_in_color.color = Color(0.45, 0.4, 0.35)
	_in_color.edit_alpha = false
	_in_color.disabled = true
	_in_color.custom_minimum_size = Vector2(40, 0)
	_in_color.size_flags_horizontal = SIZE_EXPAND_FILL
	_in_color.tooltip_text = "Colour of the broken insides (when Match outside is off)."
	inside_row.add_child(_in_color)
	_in_match.toggled.connect(func(on: bool) -> void:
		_in_color.disabled = on
		_settings_changed())
	_in_color.color_changed.connect(func(_c: Color) -> void: _settings_changed())

	var int_row := _row("Inside material")
	_interior = EditorResourcePicker.new()
	_interior.base_type = "Material"
	_interior.size_flags_horizontal = SIZE_EXPAND_FILL
	_interior.tooltip_text = "Your own material for the broken insides (stone, wood, metal, anything).\nOverrides Inside colour. Empty: use Inside colour."
	_interior.resource_changed.connect(func(_r: Resource) -> void: _settings_changed())
	int_row.add_child(_interior)

	var pre_row := _row("Physics")
	_preset = OptionButton.new()
	_preset.add_item("Static (walls, houses)", DestructibleData.Preset.STATIC)
	_preset.add_item("Rigid (crates, props)", DestructibleData.Preset.RIGID)
	_preset.add_item("Character part", DestructibleData.Preset.CHARACTER_PART)
	_preset.size_flags_horizontal = SIZE_EXPAND_FILL
	_preset.item_selected.connect(func(_i: int) -> void: _on_preset_changed())
	pre_row.add_child(_preset)

	add_child(HSeparator.new())
	_support = _check("Support collapse", true, "Pieces that lose their link to the foundation fall too.")
	_explosions = _check("Break on explosions", true, "DestructionServer.explode() breaks it.")
	var hit_row := HBoxContainer.new()
	_hits = CheckBox.new()
	_hits.text = "Break on hits, HP"
	_hits.button_pressed = true
	_hits.tooltip_text = "damage_at() takes HP off nearby pieces."
	hit_row.add_child(_hits)
	_hp_spin = SpinBox.new()
	_hp_spin.min_value = 0
	_hp_spin.max_value = 10000
	_hp_spin.value = 30
	_hp_spin.size_flags_horizontal = SIZE_EXPAND_FILL
	hit_row.add_child(_hp_spin)
	add_child(hit_row)
	_mp = _check("Multiplayer-safe IDs (host decides)", false, "Piece ids are \"<node name>/<index>\" and stay the same for the same seed and size. Sets the node to Host mode.")
	var deb_row := _row("Debris")
	_debris = HSlider.new()
	_debris.min_value = 0
	_debris.max_value = 24
	_debris.step = 1
	_debris.value = 6
	_debris.size_flags_horizontal = SIZE_EXPAND_FILL
	deb_row.add_child(_debris)
	_debris_label = Label.new()
	_debris_label.text = "6 per blast"
	_debris.value_changed.connect(func(v: float) -> void:
		_debris_label.text = "%d per blast" % int(v)
		_set_on_node("debris_max", int(v)))
	deb_row.add_child(_debris_label)
	var br_row := _row("Broken pieces")
	_broken = OptionButton.new()
	_broken.add_item("Fall, then vanish", Destructible3D.BrokenPieces.FALL_THEN_VANISH)
	_broken.add_item("Fall and stay (solid rubble)", Destructible3D.BrokenPieces.FALL_AND_STAY)
	_broken.add_item("Vanish at once", Destructible3D.BrokenPieces.VANISH)
	_broken.size_flags_horizontal = SIZE_EXPAND_FILL
	_broken.tooltip_text = "Fall, then vanish: pieces tumble and disappear after a few seconds.
Fall and stay: pieces land and stay as solid rubble you can walk on.
Vanish at once: no falling pieces."
	_broken.item_selected.connect(func(_i: int) -> void: _set_on_node("broken_pieces", _broken.get_selected_id()))
	br_row.add_child(_broken)
	_preview_check = _check("Live crack preview", true, "Shows where the cracks will be in the 3D view.")
	_preview_check.toggled.connect(func(_on: bool) -> void:
		_preview_dirty = true
		_preview_timer = 0.05)
	var col_row := _row("Collision")
	_collision = OptionButton.new()
	_collision.add_item("Exact (no invisible walls)", 0)
	_collision.add_item("Convex hulls (cheapest)", 1)
	_collision.size_flags_horizontal = SIZE_EXPAND_FILL
	_collision.tooltip_text = "Exact: standing pieces collide with their own shape, so doorways, corners and hollow parts stay open.\nConvex hulls: one simple shape per piece; it fills dents and openings."
	col_row.add_child(_collision)
	var tri_row := _row("Max triangles")
	_max_tris = SpinBox.new()
	_max_tris.min_value = 0
	_max_tris.max_value = 2000000
	_max_tris.step = 1000
	_max_tris.value = 60000
	_max_tris.size_flags_horizontal = SIZE_EXPAND_FILL
	_max_tris.tooltip_text = "Very detailed models (scans, AI models, sculpts) are simplified to about this many triangles before breaking, so the bake takes seconds, not minutes. 0 = never simplify."
	_max_tris.value_changed.connect(func(_v: float) -> void:
		if _building_ui:
			return
		var k: int = src.get("kind", Ops.Kind.NONE)
		if k == Ops.Kind.MESH or k == Ops.Kind.FILE or k == Ops.Kind.REBAKE:
			_reload_source()
		_settings_changed())
	tri_row.add_child(_max_tris)

	add_child(HSeparator.new())
	_info = Label.new()
	_info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_info)
	_warn = Label.new()
	_warn.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_warn.add_theme_color_override("font_color", Color(1.0, 0.72, 0.3))
	add_child(_warn)
	var es := EditorInterface.get_editor_settings()
	_auto_check = _check("Bake automatically", true if not es.has_setting(SETTING_AUTO) else bool(es.get_setting(SETTING_AUTO)),
		"Make Destructible bakes right away, and changing a setting here re-bakes it a moment later.
Turn off to bake only when you click Bake (handy for very big models).")
	_auto_check.toggled.connect(func(on: bool) -> void:
		EditorInterface.get_editor_settings().set_setting(SETTING_AUTO, on)
		if not on:
			_rebake_timer = -1.0)
	var bake_row := HBoxContainer.new()
	_bake_btn = Button.new()
	_bake_btn.text = "Bake"
	_bake_btn.size_flags_horizontal = SIZE_EXPAND_FILL
	_bake_btn.pressed.connect(start_bake)
	bake_row.add_child(_bake_btn)
	_cancel_btn = Button.new()
	_cancel_btn.text = "Cancel"
	_cancel_btn.disabled = true
	_cancel_btn.pressed.connect(cancel_bake)
	bake_row.add_child(_cancel_btn)
	add_child(bake_row)
	_progress = ProgressBar.new()
	_progress.min_value = 0
	_progress.max_value = 100
	_progress.custom_minimum_size = Vector2(0, 18)
	add_child(_progress)
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	add_child(_status)
	# Progress and result sit right under the model's name: a bake starts by itself on Make Destructible,
	# and at the bottom of a long dock it would run out of sight.
	move_child(_progress, _bone_row.get_index() + 1)
	move_child(_status, _progress.get_index() + 1)
	_building_ui = false
	_refresh_enabled()


func set_updater(u: Node) -> void:
	_updater = u
	u.update_available.connect(func(v: String, _url: String) -> void:
		_update_label.text = "Destructible Maker %s is out (you have %s). Fixes and new features: update to keep everything working." % [v, _plugin_version()]
		_update_btn.disabled = false
		_update_box.visible = true)
	u.update_finished.connect(func(ok: bool, msg: String) -> void:
		_update_label.text = msg
		_update_btn.disabled = ok
		_update_box.visible = true
		if ok:
			var dlg := ConfirmationDialog.new()
			dlg.title = "Destructible Maker updated"
			dlg.dialog_text = msg + "\n\nRestart the editor now?"
			dlg.ok_button_text = "Restart"
			dlg.confirmed.connect(func() -> void: EditorInterface.restart_editor(true))
			EditorInterface.popup_dialog_centered(dlg))


static func _plugin_version() -> String:
	var cf := ConfigFile.new()
	if cf.load("res://addons/destructible_maker/plugin.cfg") == OK:
		return String(cf.get_value("plugin", "version", "?"))
	return "?"


func _row(label: String) -> HBoxContainer:
	var r := HBoxContainer.new()
	var l := Label.new()
	l.text = label
	l.custom_minimum_size = Vector2(90, 0)
	r.add_child(l)
	add_child(r)
	return r


func _check(text: String, on: bool, tip: String) -> CheckBox:
	var c := CheckBox.new()
	c.text = text
	c.button_pressed = on
	c.tooltip_text = tip
	add_child(c)
	return c


func _on_size_slider(v: float) -> void:
	if _building_ui:
		return
	_building_ui = true
	_size_spin.value = v
	_building_ui = false
	_settings_changed()


func _on_size_spin(v: float) -> void:
	if _building_ui:
		return
	_building_ui = true
	_size_slider.set_value_no_signal(clampf(v, 4, 256))
	_building_ui = false
	_settings_changed()


func _on_preset_changed() -> void:
	var part := _preset.get_selected_id() == DestructibleData.Preset.CHARACTER_PART
	if part and src.get("kind", Ops.Kind.NONE) != Ops.Kind.PART:
		_status.text = "Character part needs a Skeleton3D or skinned mesh. Use \"Make Destructible Part\" on it."
	_settings_changed()


# ---------------------------------------------------------------------------
# Source
# ---------------------------------------------------------------------------

func set_source(p_src: Dictionary) -> void:
	if is_baking():
		return
	_quiet += 1
	_set_source(p_src)
	_quiet -= 1
	_rebake_timer = -1.0


func _set_source(p_src: Dictionary) -> void:
	# Hide the old object's crack lines at once; the new ones appear when they're ready.
	_clear_preview()
	if _preview_task >= 0 and _preview_job:
		_preview_job.cancelled = true
	src = p_src
	_impact_point = null
	_impact_label.text = "centre"
	_source_ts = null
	_has_xf = false
	_status.text = ""
	_bone_row.visible = false
	var kind: int = src.get("kind", Ops.Kind.NONE)
	if kind == Ops.Kind.NONE:
		_source_label.text = src.get("error", "Select a mesh.")
		_clear_preview()
		_info.text = ""
		_warn.text = ""
		_refresh_enabled()
		return
	match kind:
		Ops.Kind.MESH:
			_source_label.text = "Source: %s (%s)" % [src.name, _describe_entries(src.entries)]
		Ops.Kind.FILE:
			_source_label.text = "Source file: %s\n%s, %s. The bake is saved next to it as a .tscn." % [String(src.path).get_file(), _format_name(String(src.path)), _describe_entries(src.entries)]
		Ops.Kind.REBAKE:
			_source_label.text = "Re-bake: %s\nOverwrites the old pieces." % src.name
			_load_settings(src.settings)
			var dn: Destructible3D = src.destructible
			if is_instance_valid(dn):
				_broken.select(_broken.get_item_index(dn.broken_pieces))
				_debris.value = dn.debris_max
		Ops.Kind.PART:
			_source_label.text = "Character part on %s" % (src.skeleton as Skeleton3D).name
			_bone_pick.clear()
			var sel := 0
			for i in src.bones.size():
				_bone_pick.add_item(src.bones[i])
				if src.bones[i] == src.bone:
					sel = i
			_bone_pick.select(sel)
			_bone_row.visible = true
			_preset.select(_preset.get_item_index(DestructibleData.Preset.CHARACTER_PART))
			_foundation.select(_foundation.get_item_index(DMBaker.FoundationSide.NONE))
			if _size_spin.value > 32:
				_size_spin.value = 12
	if kind == Ops.Kind.MESH or kind == Ops.Kind.FILE:
		if _preset.get_selected_id() == DestructibleData.Preset.CHARACTER_PART:
			_preset.select(0)
	if kind == Ops.Kind.PART:
		_reload_part_source()
		return
	_reload_source()
	if kind == Ops.Kind.MESH or kind == Ops.Kind.FILE:
		_auto_defaults()
	_update_xf()
	_settings_changed()


func _reload_source() -> void:
	var b := DMBaker.new()
	b.setup_from_meshes(src.entries, {"max_triangles": int(_max_tris.value)})
	_source_ts = b.source
	_simplified_from = b.simplified_from


## Picks settings that suit the object, so most things need only the Bake button: small things become
## props that fall and tumble, big ones standing structures held up from the bottom.
func _auto_defaults() -> void:
	if _source_ts == null or _source_ts.tri_count() == 0:
		return
	var ab := _source_ts.get_aabb()
	var longest := ab.get_longest_axis_size()
	var prop := longest < 2.5
	_building_ui = true
	if prop:
		_preset.select(_preset.get_item_index(DestructibleData.Preset.RIGID))
		_foundation.select(_foundation.get_item_index(DMBaker.FoundationSide.NONE))
		_size_spin.value = 16 if longest < 1.0 else 24
	else:
		_preset.select(_preset.get_item_index(DestructibleData.Preset.STATIC))
		_foundation.select(_foundation.get_item_index(DMBaker.FoundationSide.BOTTOM))
		_size_spin.value = clampi(int(longest * 6.0), 32, 256)
	_size_slider.set_value_no_signal(clampf(_size_spin.value, 4, 256))
	_building_ui = false
	_status.text = "Set up as %s (%.1f m across). Change anything below, then click Bake." % ["a prop that tumbles (Rigid)" if prop else "a standing structure (Static)", longest]


static func _describe_entries(entries: Array) -> String:
	var tris := 0
	for e in entries:
		tris += DMGeometry.mesh_tri_count(e[0])
	return "%d mesh%s, %s triangles" % [entries.size(), "" if entries.size() == 1 else "es", _thousands(tris)]


static func _thousands(n: int) -> String:
	if n >= 1000000:
		return "%.1fM" % (n / 1000000.0)
	if n >= 10000:
		return "%dk" % (n / 1000)
	return str(n)


static func _format_name(path: String) -> String:
	match path.get_extension().to_lower():
		"glb", "gltf":
			return "glTF model"
		"fbx":
			return "FBX model"
		"obj":
			return "OBJ model"
		"blend":
			return "Blender file"
		"dae":
			return "Collada model"
		"tscn", "scn":
			return "Scene"
		"tres", "res", "mesh":
			return "Mesh"
	return "%s file" % path.get_extension().to_upper()


func _reload_part_source() -> void:
	if src.get("kind", -1) != Ops.Kind.PART:
		return
	var sk: Skeleton3D = src.skeleton
	var bone := sk.find_bone(_bone_pick.get_item_text(_bone_pick.selected))
	src.bone = _bone_pick.get_item_text(_bone_pick.selected)
	var b := DMBaker.new()
	var err := b.setup_from_skinned(src.meshes[0], sk, bone)
	if err != "":
		_source_ts = null
		_warn.text = err
		_refresh_enabled()
		_clear_preview()
		return
	_source_ts = b.source
	_update_xf()
	_settings_changed()


func _update_xf() -> void:
	_has_xf = false
	var kind: int = src.get("kind", Ops.Kind.NONE)
	if kind == Ops.Kind.MESH and is_instance_valid(src.node) and (src.node as Node3D).is_inside_tree():
		_source_xf = (src.node as Node3D).global_transform
		_has_xf = true
	elif kind == Ops.Kind.REBAKE and is_instance_valid(src.destructible) and src.destructible.is_inside_tree():
		_source_xf = (src.destructible as Node3D).global_transform
		_has_xf = true
	elif kind == Ops.Kind.PART and is_instance_valid(src.skeleton) and src.skeleton.is_inside_tree():
		var sk: Skeleton3D = src.skeleton
		var bi := sk.find_bone(src.bone)
		if bi >= 0:
			_source_xf = sk.global_transform * sk.get_bone_global_rest(bi)
			_has_xf = true


func _load_settings(s: Dictionary) -> void:
	_building_ui = true
	if s.has("piece_count"):
		_size_spin.value = s.piece_count
		_size_slider.set_value_no_signal(clampf(s.piece_count, 4, 256))
	if s.has("seed"):
		_seed_spin.set_value_no_signal(s.seed)
	if s.has("pattern"):
		_pattern.select(_pattern.get_item_index(int(s.pattern)))
		_impact_row.visible = int(s.pattern) == DMVoronoi.Pattern.IMPACT
	if s.get("impact_point") is Vector3:
		_impact_point = s.impact_point
		_impact_label.text = _fmt(_impact_point)
	if s.has("foundation_side"):
		_foundation.select(_foundation.get_item_index(int(s.foundation_side)))
	if s.has("preset"):
		_preset.select(_preset.get_item_index(int(s.preset)))
	_interior.edited_resource = s.get("interior_material")
	var ic = s.get("interior_color")
	var custom: bool = ic is Color and (ic as Color).a > 0.0
	_in_match.button_pressed = not custom
	_in_color.disabled = not custom
	if custom:
		_in_color.color = Color(ic.r, ic.g, ic.b, 1.0)
	for k in [["support_collapse", _support], ["break_on_explosions", _explosions], ["break_on_hits", _hits]]:
		if s.has(k[0]):
			(k[1] as CheckBox).button_pressed = s[k[0]]
	if s.has("hp_per_piece"):
		_hp_spin.value = s.hp_per_piece
	if s.has("debris_max"):
		_debris.value = s.debris_max
	if s.has("broken_pieces"):
		_broken.select(_broken.get_item_index(int(s.broken_pieces)))
	if s.has("network_mode"):
		_mp.button_pressed = int(s.network_mode) == Destructible3D.NetworkMode.HOST
	if s.has("collision"):
		_collision.select(_collision.get_item_index(int(s.collision)))
	if s.has("max_triangles"):
		_max_tris.set_value_no_signal(int(s.max_triangles))
	_building_ui = false


static func _fmt(v: Vector3) -> String:
	return "(%.2f, %.2f, %.2f)" % [v.x, v.y, v.z]


## Current settings for the baker and the scene node.
func get_settings() -> Dictionary:
	var s := {
		"name": src.get("name", "Destructible"),
		"piece_count": int(_size_spin.value),
		"seed": int(_seed_spin.value),
		"pattern": _pattern.get_selected_id(),
		"impact_point": _impact_point if _pattern.get_selected_id() == DMVoronoi.Pattern.IMPACT else null,
		"interior_material": _interior.edited_resource,
		"interior_color": Color(0, 0, 0, 0) if _in_match.button_pressed else Color(_in_color.color, 1.0),
		"preset": _preset.get_selected_id(),
		"foundation_side": _foundation.get_selected_id(),
		"use_name_prefix": true,
		"support_collapse": _support.button_pressed,
		"break_on_explosions": _explosions.button_pressed,
		"break_on_hits": _hits.button_pressed,
		"hp_per_piece": _hp_spin.value,
		"debris_max": int(_debris.value),
		"broken_pieces": _broken.get_selected_id(),
		"network_mode": Destructible3D.NetworkMode.HOST if _mp.button_pressed else Destructible3D.NetworkMode.OFF,
		"collision": _collision.get_selected_id(),
		"max_triangles": int(_max_tris.value),
	}
	if src.get("kind", -1) == Ops.Kind.PART:
		s.preset = DestructibleData.Preset.CHARACTER_PART
		s.foundation_side = DMBaker.FoundationSide.NONE
	return s


## Lets tests set any panel value by settings key.
func apply_settings(s: Dictionary) -> void:
	_quiet += 1
	_load_settings(s)
	if s.has("piece_count"):
		_size_spin.value = s.piece_count
	_settings_changed()
	_quiet -= 1


func _settings_changed() -> void:
	if _building_ui:
		return
	_preview_dirty = true
	_preview_timer = 0.25
	_refresh_enabled()
	# Something already baked and the user changed a setting: re-bake once they stop changing things.
	if _quiet == 0 and _auto_check and _auto_check.button_pressed and src.get("kind", -1) == Ops.Kind.REBAKE:
		_rebake_timer = 0.9
		_status.text = "Re-baking with the new settings…"


## Settings that only change how the object behaves go straight onto the baked node (undoable), with no re-bake.
func _set_on_node(prop: String, value: Variant) -> void:
	if _quiet > 0 or _building_ui or src.get("kind", -1) != Ops.Kind.REBAKE:
		return
	var d: Destructible3D = src.get("destructible")
	if not is_instance_valid(d) or d.get(prop) == value:
		return
	var ur := plugin.get_undo_redo()
	ur.create_action("Destructible: %s" % prop.capitalize())
	ur.add_do_property(d, prop, value)
	ur.add_undo_property(d, prop, d.get(prop))
	ur.commit_action()


## Bakes now when "Bake automatically" is on (used by Make Destructible).
func auto_bake() -> void:
	if _auto_check.button_pressed and not _bake_btn.disabled:
		start_bake()


func _refresh_enabled() -> void:
	var ok := _source_ts != null and not is_baking() and int(_size_spin.value) <= DMBaker.MAX_PIECES
	if _preset != null and _preset.get_selected_id() == DestructibleData.Preset.CHARACTER_PART and src.get("kind", -1) != Ops.Kind.PART:
		ok = false
	_bake_btn.disabled = not ok
	_cancel_btn.disabled = not is_baking()
	_pick_btn.disabled = not _has_xf


# ---------------------------------------------------------------------------
# Preview + analysis (worker thread)
# ---------------------------------------------------------------------------

func _process(delta: float) -> void:
	if not is_inside_tree():
		return
	_poll_bake()
	if _rebake_timer >= 0.0:
		_rebake_timer -= delta
		if _rebake_timer < 0.0:
			if is_baking():
				_rebake_timer = 0.3  # wait for the bake that's running
			elif not _bake_btn.disabled:
				start_bake()
	if _preview_task >= 0 and WorkerThreadPool.is_task_completed(_preview_task):
		WorkerThreadPool.wait_for_task_completion(_preview_task)
		_preview_task = -1
		_on_preview_done()
	if _preview_dirty:
		_preview_timer -= delta
		if _preview_timer <= 0.0:
			if _preview_task >= 0:
				_preview_job.cancelled = true
			else:
				_preview_dirty = false
				_start_preview()
	if _preview_node and is_instance_valid(_preview_node) and _preview_node.visible:
		_update_xf()
		if _has_xf:
			_preview_node.global_transform = _source_xf
		else:
			# The model was deleted, or its scene closed or switched away: don't leave its cracks behind.
			_clear_preview()


## Hides the crack lines while nothing is selected; show_preview() brings them back.
func hide_preview() -> void:
	_clear_preview()


func show_preview() -> void:
	_preview_dirty = true
	_preview_timer = 0.0


func _start_preview() -> void:
	if _source_ts == null:
		return
	var job := DMPreview.new()
	_preview_job = job
	var ts := _source_ts
	var s := get_settings()
	var want_lines := _preview_check.button_pressed and _has_xf
	var work := func() -> void:
		job.set_meta("analysis", DMBaker.analyze(DMGeometry.drop_degenerate(ts), int(s.piece_count)))
		if want_lines:
			job.compute(ts, s)
	_preview_task = WorkerThreadPool.add_task(work, true, "Destructible preview")


func _on_preview_done() -> void:
	var job := _preview_job
	if job == null or job.cancelled:
		return
	_analysis = job.get_meta("analysis", {})
	var n := int(_size_spin.value)
	var tri: int = _analysis.get("triangles", 0)
	var est := job.seed_count if job.seed_count > 0 else n
	var simp := (" (simplified from %s)" % _thousands(_simplified_from)) if _simplified_from > 0 else ""
	_info.text = "Triangles: %d%s\nPieces: about %d (exact count after baking)" % [tri, simp, est]
	_show_warnings(_analysis.get("warnings", PackedStringArray()))
	if _preview_check.button_pressed and _has_xf and not job.lines.is_empty():
		_ensure_preview_node()
		_preview_node.mesh = job.build_mesh()
		_preview_node.global_transform = _source_xf
		_preview_node.visible = true
	else:
		_clear_preview()


func _show_warnings(w: PackedStringArray) -> void:
	var lines := PackedStringArray()
	for x in w:
		lines.append("⚠ " + x)
	var kind: int = src.get("kind", Ops.Kind.NONE)
	if kind == Ops.Kind.MESH and is_instance_valid(src.node):
		var p: Node = src.node.get_parent()
		if p is CollisionObject3D:
			lines.append("⚠ The parent %s has its own collision. Remove it, or it will still block after breaking." % p.name)
	_warn.text = "\n".join(lines)


func _ensure_preview_node() -> void:
	if _preview_node and is_instance_valid(_preview_node):
		return
	var vp := EditorInterface.get_editor_viewport_3d(0)
	if vp == null:
		return
	_preview_node = MeshInstance3D.new()
	_preview_node.name = "DMCrackPreview"
	_preview_node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	vp.add_child(_preview_node)


func _clear_preview() -> void:
	if _preview_node and is_instance_valid(_preview_node):
		_preview_node.visible = false


func free_preview() -> void:
	if _preview_job:
		_preview_job.cancelled = true
	if _preview_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_preview_task)
		_preview_task = -1
	if _preview_node and is_instance_valid(_preview_node):
		_preview_node.queue_free()
	_preview_node = null


# ---------------------------------------------------------------------------
# Impact point picking (from the 3D view)
# ---------------------------------------------------------------------------

func is_picking() -> bool:
	return _pick_btn.button_pressed and _has_xf and _source_ts != null


func pick_from_camera(cam: Camera3D, mouse: Vector2) -> bool:
	var from := cam.project_ray_origin(mouse)
	var dir := cam.project_ray_normal(mouse)
	var inv := _source_xf.affine_inverse()
	var lf := inv * from
	var ld := (inv.basis * dir).normalized()
	var best := INF
	var hit = null
	var p := _source_ts.pos
	for t in _source_ts.tri_count():
		var r = Geometry3D.ray_intersects_triangle(lf, ld, p[t * 3], p[t * 3 + 1], p[t * 3 + 2])
		if r != null:
			var dd := lf.distance_squared_to(r)
			if dd < best:
				best = dd
				hit = r
	if hit == null:
		return false
	_impact_point = hit
	_impact_label.text = _fmt(hit)
	_pick_btn.button_pressed = false
	_settings_changed()
	return true


# ---------------------------------------------------------------------------
# Bake
# ---------------------------------------------------------------------------

func is_baking() -> bool:
	return _bake_task >= 0


func start_bake() -> void:
	if is_baking() or _source_ts == null:
		return
	var s := get_settings()
	if int(s.piece_count) > DMBaker.MAX_PIECES:
		_status.text = DMBaker.ERR_TOO_MANY
		return
	_bake_src = src.duplicate()
	_bake_dir = Ops.output_dir(src)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(_bake_dir))
	var b := DMBaker.new()
	if src.kind == Ops.Kind.PART:
		var sk: Skeleton3D = src.skeleton
		var err := b.setup_from_skinned(src.meshes[0], sk, sk.find_bone(src.bone), s)
		if err != "":
			_status.text = err
			return
		s.source_mesh_path = String(src.meshes[0].mesh.resource_path)
	else:
		s.source_mesh_path = Ops.ensure_source_mesh(src, _bake_dir)
		b.setup_from_meshes(src.entries, s)
	_baker = b
	_bake_started = Time.get_ticks_msec()
	_status.text = "Baking…"
	_progress.value = 0
	_bake_task = WorkerThreadPool.add_task(b.run, true, "Destructible bake")
	_refresh_enabled()


## After a re-bake of a rigid prop: its per-piece shapes follow the new pieces.
func _refresh_piece_shapes(body: RigidBody3D, data: DestructibleData) -> void:
	var owner_node := body.owner if body.owner else body
	for c in body.get_children():
		if c is CollisionShape3D and (String(c.name).begins_with("Piece") or c.name == &"Hull"):
			body.remove_child(c)
			c.queue_free()
	for i in data.piece_count():
		var cs := CollisionShape3D.new()
		cs.name = "Piece%d" % i
		cs.shape = data.piece_shapes[i]
		cs.position = data.piece_centers[i]
		body.add_child(cs)
		cs.owner = owner_node


func cancel_bake() -> void:
	if _baker:
		_baker.cancel()
		_status.text = "Cancelling…"


func _poll_bake() -> void:
	if _bake_task < 0:
		return
	var pr := _baker.get_progress()
	_progress.value = pr[0] * 100.0
	if pr[1] != "":
		_status.text = "%s…" % pr[1]
	if not WorkerThreadPool.is_task_completed(_bake_task):
		return
	WorkerThreadPool.wait_for_task_completion(_bake_task)
	_bake_task = -1
	var b := _baker
	_baker = null
	_refresh_enabled()
	if b.cancelled:
		_status.text = "Cancelled. Nothing was changed."
		_progress.value = 0
		bake_finished.emit(false, {"error": "cancelled"})
		return
	if b.result == null:
		_status.text = b.error if b.error != "" else "The bake failed."
		bake_finished.emit(false, {"error": _status.text})
		return
	_finish_bake(b)


func _finish_bake(b: DMBaker) -> void:
	var s := get_settings()
	var data: DestructibleData = b.result
	var saved := Ops.save_outputs(data, _bake_src, _bake_dir, s)
	if not saved.ok:
		_status.text = saved.error
		bake_finished.emit(false, saved)
		return
	var kind: int = _bake_src.kind
	var node_out: Node = null
	match kind:
		Ops.Kind.MESH:
			if is_instance_valid(_bake_src.node) and (_bake_src.node as Node).is_inside_tree():
				node_out = Ops.replace_with_scene(_bake_src.node, saved.scene_path, plugin.get_undo_redo(), plugin)
		Ops.Kind.REBAKE:
			var d: Destructible3D = _bake_src.destructible
			if is_instance_valid(d):
				d.data = ResourceLoader.load(saved.data_path, "", ResourceLoader.CACHE_MODE_REPLACE)
				var body := d.get_parent() as RigidBody3D
				# A baked prop's scene file was just rewritten with the new shapes; only a body made by hand needs them here.
				if body and body.scene_file_path == "":
					_refresh_piece_shapes(body, d.data)
				node_out = d
		Ops.Kind.PART:
			node_out = Ops.add_part(_bake_src.skeleton, _bake_src.bone, saved.data_path, _bake_src.get("part_node"), plugin.get_undo_redo(), plugin, s)
		Ops.Kind.FILE:
			pass
	var fs := EditorInterface.get_resource_filesystem()
	if fs:
		fs.scan()
	var secs := (Time.get_ticks_msec() - _bake_started) / 1000.0
	# Follow the new node so a second Bake re-bakes it.
	if node_out and kind == Ops.Kind.MESH:
		set_source(Ops.source_from_node(node_out))
	_info.text = "Pieces: %d in %d sections\nTriangles: %d" % [data.piece_count(), data.section_count, b.stats.get("triangles_in", 0)]
	_show_warnings(b.warnings)
	var where: String = saved.scene_path if saved.scene_path != "" else saved.data_path
	_status.text = "Baked %d pieces in %.1f s. Saved to %s" % [data.piece_count(), secs, where.get_base_dir()]
	_progress.value = 100
	if kind == Ops.Kind.FILE and saved.scene_path != "":
		EditorInterface.select_file(saved.scene_path)
	bake_finished.emit(true, {"data_path": saved.data_path, "scene_path": saved.scene_path, "pieces": data.piece_count(), "node": node_out, "stats": b.stats})
