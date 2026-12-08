@tool
extends ResourceFormatSaver

## Makes read-only lockable files writable just before Godot saves them.
##
## Godot can't save over a read-only file, but it reports success anyway: the scene
## looks saved while nothing was written. This is registered ahead of Godot's own
## savers, so it's asked about every save first. It never saves anything itself: it
## hijacks the file if needed, then declines, and Godot's saver does the rest.
##
## Godot also saves resources from other threads, so this only uses `cli`, which has
## no state to protect.

const GitCLI = preload("git_cli.gd")

var cli: GitCLI
## Called on the main thread with the res:// path of each file that was made writable
var on_hijacked: Callable

var _asked := false

## Register ahead of Godot's own savers, unless it's already done. Godot drops every
## saver written in a script whenever it updates its list of script classes (at startup,
## or when a class_name is added), so this has to be called again after that.
func register() -> void:
	if not is_registered():
		ResourceSaver.add_resource_format_saver(self, true)

func unregister() -> void:
	if is_registered():
		ResourceSaver.remove_resource_format_saver(self)

## Godot can't list its savers, but this asks every one of them for its extensions
func is_registered() -> bool:
	_asked = false
	ResourceSaver.get_recognized_extensions(Resource.new())
	return _asked

func _recognize(_resource: Resource) -> bool:
	return true

func _get_recognized_extensions(_resource: Resource) -> PackedStringArray:
	_asked = true
	return PackedStringArray()

func _recognize_path(_resource: Resource, path: String) -> bool:
	if cli != null and cli.is_repo():
		if path.begins_with("uid://"):
			var id := ResourceUID.text_to_id(path)
			path = ResourceUID.get_id_path(id) if ResourceUID.has_id(id) else ""
		# Almost every save stops at the first check, which doesn't run git
		if path.begins_with("res://") and cli.is_file_read_only(path) and cli.is_path_lockable(path):
			if cli.set_file_writable(path, true) and on_hijacked.is_valid():
				on_hijacked.call_deferred(path)
	return false
