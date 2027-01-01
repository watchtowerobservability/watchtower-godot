@tool
extends EditorPlugin
## Registers the autoload for exported players and runs a second instance inside the editor.
## The editor counts as a debug build: it sends nothing unless `watchtower/send_in_debug` is on.

const DEFAULTS := {
	"key": "", "endpoint": "", "service": "", "environment": "", "release": "",
	"send_in_debug": false, "consent": true, "anonymous": false, "perf": false,
}
var _editor_wt: Node


func _enter_tree() -> void:
	add_autoload_singleton("Watchtower", "res://addons/watchtower/watchtower.gd")
	for s in DEFAULTS:
		if not ProjectSettings.has_setting("watchtower/" + s):
			ProjectSettings.set_setting("watchtower/" + s, DEFAULTS[s])
	_editor_wt = load("res://addons/watchtower/watchtower.gd").new()
	_editor_wt.name = "WatchtowerEditor"
	add_child(_editor_wt)
	scene_changed.connect(_on_scene_changed)


func _on_scene_changed(root: Node) -> void:
	if root != null:
		_editor_wt.add_breadcrumb("scene", "editor: " + root.scene_file_path)


func _exit_tree() -> void:
	remove_autoload_singleton("Watchtower")
	if _editor_wt != null:
		_editor_wt.queue_free()
