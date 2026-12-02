@tool
extends Node
## Update check for Destructible Maker (editor only, never in exported games).
##
## Once a day it asks GitHub for the latest release. When it is newer than this copy, the dock shows a
## banner: "Update now" downloads the release zip and replaces res://addons/destructible_maker/ (then asks
## you to restart the editor), "Release notes" opens the release page. The add-on is also on the Godot
## Asset Library, where the AssetLib tab offers the same update.
## Turn it off in Editor Settings > Destructible Maker > Check For Updates.

signal update_available(version: String, notes_url: String)
signal update_finished(ok: bool, message: String)

const REPO := "BlytheRutherford/destructible-maker"
const API_LATEST := "https://api.github.com/repos/%s/releases/latest" % REPO
const ADDON_DIR := "res://addons/destructible_maker/"
const SETTING_ENABLED := "destructible_maker/check_for_updates"
const SETTING_LAST := "destructible_maker/last_update_check"
const DAY := 86400

var current_version := ""
var latest_version := ""
var notes_url := ""
var zip_url := ""
var _http: HTTPRequest


func _ready() -> void:
	current_version = _read_version()
	var es := EditorInterface.get_editor_settings()
	if not es.has_setting(SETTING_ENABLED):
		es.set_setting(SETTING_ENABLED, true)
	es.set_initial_value(SETTING_ENABLED, true, false)
	es.add_property_info({"name": SETTING_ENABLED, "type": TYPE_BOOL})


## Checks now if it's on and the last check was over a day ago (or `force`).
func check(force := false) -> void:
	var es := EditorInterface.get_editor_settings()
	if not force and not bool(es.get_setting(SETTING_ENABLED)):
		return
	var now := int(Time.get_unix_time_from_system())
	var last := int(es.get_setting(SETTING_LAST)) if es.has_setting(SETTING_LAST) else 0
	if not force and now - last < DAY:
		# Still show a known newer version found earlier today.
		var known := String(es.get_setting("destructible_maker/latest_known")) if es.has_setting("destructible_maker/latest_known") else ""
		if known != "" and is_newer(known, current_version):
			latest_version = known
			notes_url = "https://github.com/%s/releases/latest" % REPO
			update_available.emit(latest_version, notes_url)
		return
	es.set_setting(SETTING_LAST, now)
	_request(API_LATEST, _on_latest)


func _request(url: String, cb: Callable) -> void:
	if _http and is_instance_valid(_http):
		_http.queue_free()
	_http = HTTPRequest.new()
	_http.timeout = 15.0
	add_child(_http)
	_http.request_completed.connect(cb, CONNECT_ONE_SHOT)
	var err := _http.request(url, PackedStringArray(["User-Agent: DestructibleMaker-Godot", "Accept: application/vnd.github+json"]))
	if err != OK:
		push_warning("Destructible Maker: update check failed to start (%d)." % err)


func _on_latest(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS or code != 200:
		return # offline or rate-limited: try again tomorrow
	var j: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not (j is Dictionary):
		return
	var tag := String((j as Dictionary).get("tag_name", "")).trim_prefix("v")
	notes_url = String((j as Dictionary).get("html_url", "https://github.com/%s/releases" % REPO))
	zip_url = ""
	for a in (j as Dictionary).get("assets", []):
		var nm := String((a as Dictionary).get("name", ""))
		if nm.ends_with(".zip"):
			zip_url = String((a as Dictionary).get("browser_download_url", ""))
			break
	if zip_url == "":
		zip_url = String((j as Dictionary).get("zipball_url", ""))
	EditorInterface.get_editor_settings().set_setting("destructible_maker/latest_known", tag)
	if is_newer(tag, current_version):
		latest_version = tag
		update_available.emit(tag, notes_url)
		var toaster: Variant = EditorInterface.call("get_editor_toaster") if EditorInterface.has_method("get_editor_toaster") else null
		if toaster != null:
			toaster.call("push_toast", "Destructible Maker %s is available (you have %s). See the Destructible dock to update." % [tag, current_version])
		else:
			print_rich("[color=orange]Destructible Maker %s is available (you have %s). Update from the Destructible dock.[/color]" % [tag, current_version])


## Downloads the latest release and replaces the add-on's files. Restart the editor afterwards.
func install_update() -> void:
	if zip_url == "":
		_request(API_LATEST, func(r: int, c: int, h: PackedStringArray, b: PackedByteArray) -> void:
			_on_latest(r, c, h, b)
			if zip_url != "":
				install_update()
			else:
				update_finished.emit(false, "Couldn't find the update download. Get it from %s" % notes_url))
		return
	_http_download(zip_url)


func _http_download(url: String) -> void:
	var path := OS.get_cache_dir().path_join("destructible_maker_update.zip")
	if _http and is_instance_valid(_http):
		_http.queue_free()
	_http = HTTPRequest.new()
	_http.timeout = 120.0
	_http.download_file = path
	add_child(_http)
	_http.request_completed.connect(func(result: int, code: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
		if result != HTTPRequest.RESULT_SUCCESS or code != 200:
			update_finished.emit(false, "The download failed (%d / HTTP %d). Get it from %s" % [result, code, notes_url])
			return
		var msg := _unpack(path)
		update_finished.emit(msg == "", msg if msg != "" else "Updated to %s. Restart the editor to use it (Project > Reload Current Project)." % latest_version), CONNECT_ONE_SHOT)
	_http.request(url, PackedStringArray(["User-Agent: DestructibleMaker-Godot"]))


## Writes every file under ".../addons/destructible_maker/" in the zip over this add-on. Returns "" when fine.
func _unpack(zip_path: String) -> String:
	var z := ZIPReader.new()
	if z.open(zip_path) != OK:
		return "The download isn't a valid zip."
	var marker := "addons/destructible_maker/"
	var files := z.get_files()
	var wrote := 0
	var has_cfg := false
	for f in files:
		var i := f.find(marker)
		if i < 0 or f.ends_with("/"):
			continue
		if f.substr(i + marker.length()) == "plugin.cfg":
			has_cfg = true
	if not has_cfg:
		z.close()
		return "The download doesn't contain the add-on."
	for f in files:
		var i := f.find(marker)
		if i < 0 or f.ends_with("/"):
			continue
		var rel := f.substr(i + marker.length())
		if rel.contains(".."):
			continue
		var dst := ADDON_DIR + rel
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dst.get_base_dir()))
		var fa := FileAccess.open(dst, FileAccess.WRITE)
		if fa == null:
			z.close()
			return "Couldn't write %s. Is the folder read-only?" % dst
		fa.store_buffer(z.read_file(f))
		fa.close()
		wrote += 1
	z.close()
	EditorInterface.get_resource_filesystem().scan()
	return "" if wrote > 0 else "Nothing was updated."


static func _read_version() -> String:
	var cf := ConfigFile.new()
	if cf.load(ADDON_DIR + "plugin.cfg") == OK:
		return String(cf.get_value("plugin", "version", "0"))
	return "0"


## "1.10.0" > "1.9.2". Extra text after a dash ("1.1.0-beta") counts as older than the plain number.
static func is_newer(a: String, b: String) -> bool:
	var pa := a.trim_prefix("v").get_slice("-", 0).split(".")
	var pb := b.trim_prefix("v").get_slice("-", 0).split(".")
	for k in maxi(pa.size(), pb.size()):
		var x := int(pa[k]) if k < pa.size() else 0
		var y := int(pb[k]) if k < pb.size() else 0
		if x != y:
			return x > y
	return a.contains("-") == false and b.contains("-")
