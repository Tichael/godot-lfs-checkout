@tool
extends Node

## Handles saving files that aren't checked out.
##
## A save can't wait for an answer, so the file is hijacked and saved first (see
## save_hook.gd). Then a dialog offers to check it out, and to pick its changelist.
## Files saved together are asked about together.

const LFSManager = preload("../core/lfs_manager.gd")
const SaveHook = preload("../core/save_hook.gd")

## Editor setting: ask after saving a file that isn't checked out, or just hijack it
const SETTING_ASK := "lfs_checkout/general/ask_to_check_out_on_save"
## Long enough for "save all" to finish, with its progress dialog closed
const SETTLE_TIME := 0.3
const NEW_CHANGELIST := 10000
const MAX_LISTED := 10

var lfs_manager: LFSManager

var _hook: SaveHook
var _timer: Timer
var _hijacked := {}  # res path -> true, saved but not asked about yet
var _dialog: ConfirmationDialog

func setup(manager: LFSManager) -> void:
	lfs_manager = manager

	var settings := EditorInterface.get_editor_settings()
	if not settings.has_setting(SETTING_ASK):
		settings.set_setting(SETTING_ASK, true)
	settings.set_initial_value(SETTING_ASK, true, false)
	settings.add_property_info({"name": SETTING_ASK, "type": TYPE_BOOL})

	_timer = Timer.new()
	_timer.one_shot = true
	_timer.wait_time = SETTLE_TIME
	_timer.timeout.connect(_on_settled)
	add_child(_timer)

	_hook = SaveHook.new()
	_hook.cli = lfs_manager.cli
	_hook.on_hijacked = _on_hijacked
	ensure_hooked()
	EditorInterface.get_resource_filesystem().filesystem_changed.connect(ensure_hooked)

## Godot sometimes drops the hook (see save_hook.gd). Called when the project files
## change, and again right before a scene is saved.
func ensure_hooked() -> void:
	if _hook != null:
		_hook.register()

func cleanup() -> void:
	if _hook != null:
		EditorInterface.get_resource_filesystem().filesystem_changed.disconnect(ensure_hooked)
		_hook.unregister()
		_hook.on_hijacked = Callable()
		_hook = null
	if is_instance_valid(_dialog):
		_dialog.queue_free()

## Connected to scene_saved and resource_saved, to show the new status right away
func on_saved(_what: Variant) -> void:
	_timer.start()

func _on_hijacked(path: String) -> void:
	_hijacked[path] = true
	_timer.start()

func _on_settled() -> void:
	lfs_manager.refresh_local()
	_ask()

func _ask() -> void:
	if _hijacked.is_empty() or is_instance_valid(_dialog):
		return  # An open dialog asks about the rest when it closes
	var paths := PackedStringArray()
	var available := PackedStringArray()  # those that can be checked out
	var lines := PackedStringArray()
	for path: String in _hijacked:
		var lock := lfs_manager.get_lock(path)
		if lock != null and lock.is_mine:
			continue  # Checked out already; it was only missing its write permission
		paths.append(path)
		if lock == null:
			available.append(path)
			lines.append("• " + path.trim_prefix("res://"))
		else:
			lines.append("• %s (locked by %s)" % [path.trim_prefix("res://"), lock.owner])
	_hijacked.clear()
	if paths.is_empty():
		return
	if not EditorInterface.get_editor_settings().get_setting(SETTING_ASK):
		print("LFS Checkout: saved without checking out (hijacked): ", ", ".join(paths))
		return
	if not lfs_manager.current_snapshot.can_lock_data():
		available.clear()
	_show_dialog(paths, available, lines)

func _show_dialog(paths: PackedStringArray, available: PackedStringArray, lines: PackedStringArray) -> void:
	var can_check_out := not available.is_empty()
	_dialog = ConfirmationDialog.new()
	_dialog.title = "Saved Without Checking Out"
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 8)
	_dialog.add_child(box)

	var one := paths.size() == 1
	var text := "This file was saved, but it isn't checked out:" if one else "These files were saved, but they aren't checked out:"
	if lines.size() > MAX_LISTED:
		var more := lines.size() - MAX_LISTED
		lines = lines.slice(0, MAX_LISTED)
		lines.append("...and %d more" % more)
	text += "\n\n" + "\n".join(lines) + "\n\n"
	if can_check_out:
		text += "Check out to take the lock, or keep hijacked to only try the change locally. Hijacked files can't be submitted."
		if available.size() < paths.size():
			text += " Files locked by someone else stay hijacked."
	elif not lfs_manager.current_snapshot.can_lock_data():
		text += "Data can't be checked out on this branch, so the change stays local (hijacked)."
	else:
		text += "Someone else has the lock, so the change stays local (hijacked)."
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.custom_minimum_size = Vector2(460, 0)
	box.add_child(label)

	# Changelist
	var row := HBoxContainer.new()
	box.add_child(row)
	var row_label := Label.new()
	row_label.text = "Changelist:"
	row.add_child(row_label)
	var picker := OptionButton.new()
	picker.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(picker)
	var ids: Array[String] = []
	for cl in lfs_manager.changelists.get_all():
		if not cl.is_shelved():
			picker.add_item(cl.name, ids.size())
			ids.append(cl.id)
	picker.add_item("New Changelist...", NEW_CHANGELIST)
	# A file that's already in a changelist stays there by default
	picker.select(maxi(0, ids.find(lfs_manager.changelists.changelist_id_of(lfs_manager.cli.to_repo_path(paths[0])))))
	var name_edit := LineEdit.new()
	name_edit.placeholder_text = "Changelist name"
	name_edit.visible = picker.get_selected_id() == NEW_CHANGELIST
	box.add_child(name_edit)
	_dialog.register_text_enter(name_edit)

	var dont_ask := CheckBox.new()
	dont_ask.text = "Don't ask again, just hijack"
	dont_ask.tooltip_text = "You can change this in Editor Settings > Lfs Checkout"
	box.add_child(dont_ask)

	_dialog.ok_button_text = "Check Out" if can_check_out else "OK"
	_dialog.cancel_button_text = "Keep Hijacked"
	_dialog.get_cancel_button().visible = can_check_out

	# A new changelist needs a name
	var validate := func():
		var missing: bool = picker.get_selected_id() == NEW_CHANGELIST and name_edit.text.strip_edges().is_empty()
		_dialog.get_ok_button().disabled = missing
		_dialog.get_cancel_button().disabled = missing
	picker.item_selected.connect(func(_index):
		name_edit.visible = picker.get_selected_id() == NEW_CHANGELIST
		if name_edit.visible:
			name_edit.grab_focus()
		validate.call()
	)
	name_edit.text_changed.connect(func(_text): validate.call())
	validate.call()

	var finish := func(check_out: bool):
		if dont_ask.button_pressed:
			EditorInterface.get_editor_settings().set_setting(SETTING_ASK, false)
		var target := ""
		if picker.get_selected_id() != NEW_CHANGELIST:
			target = ids[picker.get_selected_id()]
		elif not name_edit.text.strip_edges().is_empty():
			target = lfs_manager.create_changelist(name_edit.text.strip_edges())
		# Every file goes in the changelist, including those that stay hijacked
		if not target.is_empty():
			lfs_manager.move_to_changelist(paths, target)
		if check_out:
			lfs_manager.checkout_files(available, _on_checked_out, target)
	_dialog.confirmed.connect(func(): finish.call(can_check_out))
	_dialog.canceled.connect(func(): finish.call(false))
	_dialog.visibility_changed.connect(_on_dialog_visibility_changed)
	EditorInterface.get_base_control().add_child(_dialog)
	_dialog.popup_centered()

func _on_dialog_visibility_changed() -> void:
	if not is_instance_valid(_dialog) or _dialog.visible:
		return
	_dialog.queue_free()
	_dialog = null
	_ask.call_deferred()

func _on_checked_out(ok: bool, message: String) -> void:
	if ok:
		return
	var dialog := AcceptDialog.new()
	dialog.title = "Check Out Failed"
	dialog.dialog_text = "Your changes are saved, but some files are still hijacked:\n\n" + message
	dialog.visibility_changed.connect(func():
		if not dialog.visible:
			dialog.queue_free()
	)
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()
