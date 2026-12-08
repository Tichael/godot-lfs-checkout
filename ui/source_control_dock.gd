@tool
extends VBoxContainer

## Source Control dock.
##
## Data files (lockable files and their .import files) are organized in
## changelists, which are checked out, shelved and submitted together.
## Code files keep the usual staged/unstaged flow and the commit box.
## Each has its own tab.

const GitTypes = preload("../core/git_types.gd")
const GitCLI = preload("../core/git_cli.gd")
const LFSManager = preload("../core/lfs_manager.gd")
const Changelists = preload("../core/changelists.gd")
const HijackWarningBanner = preload("components/hijack_warning_banner.gd")
const CommitBox = preload("components/commit_box.gd")

const COLOR_WARN := Color(1.0, 0.75, 0.2)
const COLOR_BAD := Color(1.0, 0.35, 0.35)
const COLOR_MUTED := Color(0.6, 0.6, 0.6)

var lfs_manager: LFSManager

# UI Elements
var branch_button: MenuButton
var _branch_actions: Array[Callable] = []  # indexed by branch menu item id
var refresh_btn: Button
var fetch_btn: Button
var pull_btn: Button
var push_btn: Button
var new_changelist_btn: Button

var progress_label: Label
var workflow_label: Label
var data_branch_label: Label
var hijack_banner: HijackWarningBanner
var commit_box: CommitBox
var tabs: TabContainer
var code_tree: Tree
var data_tree: Tree
var move_menu: PopupMenu
var context_menu: PopupMenu

const TAB_CODE := 0
const TAB_DATA := 1

var _move_paths := PackedStringArray()
var _context_actions: Array[Callable] = []  # indexed by context menu item id
var _collapsed := {}  # section key -> bool, kept while a section is away

const SECTION_KEY := "section_key"

# Tree button IDs
enum TreeBtnId {
	STAGE = 10,
	UNSTAGE = 11,
	DISCARD = 12,
	LOCK = 13,
	UNLOCK = 14,
	HIJACK = 15,
	MOVE = 16,
	STAGE_ALL = 20,
	UNSTAGE_ALL = 21,
	DISCARD_ALL = 22,
	UNSTAGE_DATA = 23,
	CL_SUBMIT = 30,
	CL_SHELVE = 31,
	CL_UNSHELVE = 32,
	CL_RENAME = 33,
	CL_DELETE = 34,
}

func _init():
	name = "Source Control"

func _ready():
	name = "Source Control"
	_build_ui()

func setup(manager: LFSManager) -> void:
	lfs_manager = manager
	if hijack_banner != null:
		hijack_banner.setup(lfs_manager)
	if commit_box != null:
		commit_box.setup(lfs_manager)

	if lfs_manager != null:
		lfs_manager.snapshot_updated.connect(_on_snapshot_updated)
		lfs_manager.operation_started.connect(_on_op_started)
		lfs_manager.operation_completed.connect(_on_op_completed)
		lfs_manager.progress_changed.connect(_on_progress_changed)

func _build_ui() -> void:
	add_theme_constant_override("separation", 6)

	# 1. Header toolbar
	var header = HBoxContainer.new()
	header.add_theme_constant_override("separation", 4)
	add_child(header)

	branch_button = MenuButton.new()
	branch_button.flat = true
	branch_button.alignment = HORIZONTAL_ALIGNMENT_LEFT
	branch_button.about_to_popup.connect(_build_branch_menu)
	branch_button.get_popup().id_pressed.connect(func(id: int): _branch_actions[id].call())
	branch_button.text = "🌿 main"
	branch_button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	branch_button.clip_text = true
	header.add_child(branch_button)

	refresh_btn = _header_button(header, "Reload", "Refresh status and locks")
	refresh_btn.pressed.connect(_on_refresh_pressed)
	fetch_btn = _header_button(header, "Search", "Fetch from remote")
	fetch_btn.pressed.connect(func(): lfs_manager.fetch())
	pull_btn = _header_button(header, "MoveDown", "Pull latest changes")
	pull_btn.pressed.connect(func(): lfs_manager.pull())
	push_btn = _header_button(header, "MoveUp", "Push commits")
	push_btn.pressed.connect(func(): lfs_manager.push())

	# What the running operation is doing. Keeps its space, so the lists don't jump.
	progress_label = Label.new()
	progress_label.clip_text = true
	progress_label.add_theme_color_override("font_color", COLOR_MUTED)
	add_child(progress_label)

	# 2. Warnings that concern the whole clone (bypass, hook, Git LFS)
	workflow_label = _notice_label(self)

	# 3. Hijack warning banner
	hijack_banner = HijackWarningBanner.new()
	add_child(hijack_banner)

	# 4. Code and data tabs
	tabs = TabContainer.new()
	# Same width whichever tab is shown
	tabs.use_hidden_tabs_for_min_size = true
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	add_child(tabs)

	# Code: staged and unstaged files, and the commit box
	var code_page := _tab_page("Code")
	code_tree = _file_tree(code_page)
	commit_box = CommitBox.new()
	code_page.add_child(commit_box)

	# Data: changelists and others' locks
	var data_page := _tab_page("Data")
	data_branch_label = _notice_label(data_page)
	data_branch_label.add_theme_color_override("font_color", COLOR_WARN)
	new_changelist_btn = Button.new()
	new_changelist_btn.text = "New Changelist"
	new_changelist_btn.icon = _get_icon("Add")
	new_changelist_btn.pressed.connect(func(): _prompt_name("New Changelist", "", func(n): lfs_manager.create_changelist(n)))
	data_page.add_child(new_changelist_btn)
	data_tree = _file_tree(data_page)

	move_menu = PopupMenu.new()
	move_menu.id_pressed.connect(_on_move_menu_id)
	add_child(move_menu)

	context_menu = PopupMenu.new()
	context_menu.id_pressed.connect(func(id: int): _context_actions[id].call())
	add_child(context_menu)

func _notice_label(parent: Control) -> Label:
	var label := Label.new()
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	label.visible = false
	parent.add_child(label)
	return label

func _tab_page(title: String) -> VBoxContainer:
	var page := VBoxContainer.new()
	page.name = title
	page.add_theme_constant_override("separation", 6)
	tabs.add_child(page)
	return page

func _file_tree(parent: Control) -> Tree:
	var tree := Tree.new()
	tree.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tree.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tree.hide_root = true
	tree.columns = 1
	tree.select_mode = Tree.SELECT_MULTI
	tree.button_clicked.connect(_on_tree_button_clicked)
	tree.item_activated.connect(_on_item_double_clicked.bind(tree))
	# Right-clicking a selected row keeps the whole selection
	tree.allow_rmb_select = true
	tree.item_mouse_selected.connect(_on_tree_mouse_selected.bind(tree))
	tree.gui_input.connect(_on_tree_gui_input.bind(tree))
	parent.add_child(tree)
	tree.create_item()
	return tree

func _header_button(parent: Control, icon_name: String, tooltip: String) -> Button:
	var btn := Button.new()
	btn.icon = _get_icon(icon_name)
	btn.tooltip_text = tooltip
	btn.flat = true
	parent.add_child(btn)
	return btn

func _on_refresh_pressed() -> void:
	if lfs_manager != null:
		lfs_manager.refresh_async()

func _on_progress_changed(text: String) -> void:
	progress_label.text = text + "..." if not text.is_empty() else ""
	progress_label.tooltip_text = text

func _on_op_started(_op_name: String) -> void:
	refresh_btn.disabled = true

func _on_op_completed(op_name: String, success: bool, msg: String) -> void:
	refresh_btn.disabled = false
	if success:
		if op_name in ["Submit", "Shelve", "Unshelve", "Lock File"]:
			print("LFS Checkout: ", msg)
		return
	push_warning("LFS Checkout: %s failed: %s" % [op_name, msg])
	# These can leave things to sort out by hand; say so in a dialog
	if op_name in ["Commit", "Submit", "Shelve", "Unshelve", "Switch Branch", "Create Branch"]:
		var dialog := AcceptDialog.new()
		dialog.title = op_name + " Failed"
		dialog.dialog_text = msg
		dialog.visibility_changed.connect(func():
			if not dialog.visible:
				dialog.queue_free()
		)
		add_child(dialog)
		dialog.popup_centered()

func _on_snapshot_updated(snapshot: GitTypes.RepoSnapshot) -> void:
	_update_branch_header(snapshot)
	_update_workflow_label(snapshot)
	_rebuild_trees(snapshot)

func _update_workflow_label(snapshot: GitTypes.RepoSnapshot) -> void:
	var lines := PackedStringArray()
	var color := COLOR_WARN
	data_branch_label.visible = snapshot.is_repo and not snapshot.can_commit_data()
	if not snapshot.is_repo:
		workflow_label.visible = false
		return
	if snapshot.bypass_enabled:
		lines.append("⚠ Data branch rules are bypassed in this clone. Turn this off in Project > Tools > Source Control when the emergency is over.")
		color = Color(1.0, 0.45, 0.45)
	elif not snapshot.on_data_branch:
		var target := snapshot.primary_data_branch if not snapshot.primary_data_branch.is_empty() else ", ".join(snapshot.data_branches)
		if snapshot.allow_lock_on_code_branches:
			data_branch_label.text = "Code branch: you can check out data here. Submitting a changelist commits it to %s." % target
		else:
			data_branch_label.text = "Code branch: data can't be checked out here (data branches: %s). Hijack files to try changes locally." % ", ".join(snapshot.data_branches)
	match snapshot.hook_state:
		"foreign":
			lines.append("⚠ Another pre-commit hook is installed, so commits made outside the editor aren't checked. See the Output panel to add the check to it.")
		"missing", "outdated":
			lines.append("⚠ The pre-commit hook isn't installed. Use Project > Tools > Source Control: Reinstall Pre-Commit Hook.")
	var lfs: Dictionary = snapshot.lfs_setup
	if not lfs.is_empty():
		if not lfs.lfs_found:
			lines.append("⚠ Git LFS isn't installed. Install it from https://git-lfs.com, then restart the editor.")
			color = COLOR_BAD
		elif not lfs.filter_ok or not lfs.missing_hooks.is_empty():
			lines.append("⚠ Git LFS isn't fully set up in this clone, so pushes may not upload LFS files. Use Project > Tools > Source Control: Set Up Git LFS in This Clone.")
			color = COLOR_BAD
		elif not lfs.foreign_hooks.is_empty():
			lines.append("⚠ Some git hooks don't run Git LFS (%s). See the Output panel." % ", ".join(lfs.foreign_hooks))
	workflow_label.text = "\n".join(lines)
	workflow_label.add_theme_color_override("font_color", color)
	workflow_label.visible = not lines.is_empty()

func _update_branch_header(snapshot: GitTypes.RepoSnapshot) -> void:
	if not snapshot.is_repo:
		branch_button.text = "Not a git repository"
		branch_button.tooltip_text = ""
		pull_btn.text = ""
		push_btn.text = ""
		return
	branch_button.tooltip_text = "Switch or create a branch"
	if not snapshot.lock_error.is_empty():
		branch_button.tooltip_text += "\n\nCouldn't read LFS locks:\n" + snapshot.lock_error
	var b_str = "🌿 %s" % (snapshot.branch_name if not snapshot.branch_name.is_empty() else "detached")
	if not snapshot.lock_error.is_empty():
		b_str += " ⚠"
	if snapshot.ahead_count > 0 or snapshot.behind_count > 0:
		b_str += " [↑%d ↓%d]" % [snapshot.ahead_count, snapshot.behind_count]
	b_str += " ▾"
	branch_button.text = b_str
	pull_btn.text = str(snapshot.behind_count) if snapshot.behind_count > 0 else ""
	push_btn.text = str(snapshot.ahead_count) if snapshot.ahead_count > 0 else ""

## key identifies the section across refreshes (its title has a count)
func _section(tree: Tree, key: String, text: String, color: Color = Color(0.85, 0.85, 0.85)) -> TreeItem:
	var section := tree.get_root().create_child()
	section.set_meta(SECTION_KEY, key)
	section.set_text(0, text)
	section.set_custom_color(0, color)
	section.set_selectable(0, false)
	return section

## Rebuild both trees, keeping what's selected and which sections are collapsed
func _rebuild_trees(snapshot: GitTypes.RepoSnapshot) -> void:
	var code_selection := _remember(code_tree)
	var data_selection := _remember(data_tree)
	code_tree.clear()
	code_tree.create_item()
	data_tree.clear()
	data_tree.create_item()
	if not snapshot.is_repo:
		tabs.set_tab_title(TAB_CODE, "Code")
		tabs.set_tab_title(TAB_DATA, "Data")
		return
	_rebuild_code_tree(snapshot)
	_rebuild_data_tree(snapshot)
	_restore(code_tree, code_selection)
	_restore(data_tree, data_selection)

## A file row is identified by its section and path
func _row_key(row: TreeItem) -> String:
	var item = row.get_metadata(0)
	if not item is GitTypes.FileStatusItem:
		return ""
	return "%s|%s" % [row.get_parent().get_meta(SECTION_KEY), item.path]

## Note which sections are collapsed, and return the keys of the selected rows
func _remember(tree: Tree) -> Dictionary:
	var selected := {}
	if tree.get_root() == null:
		return selected
	for section in tree.get_root().get_children():
		_collapsed[section.get_meta(SECTION_KEY)] = section.collapsed
		for row in section.get_children():
			if row.is_selected(0):
				selected[_row_key(row)] = true
	selected.erase("")
	return selected

func _restore(tree: Tree, selected: Dictionary) -> void:
	for section in tree.get_root().get_children():
		for row in section.get_children():
			if selected.has(_row_key(row)):
				row.select(0)
		section.collapsed = _collapsed.get(section.get_meta(SECTION_KEY), false)

func _rebuild_code_tree(snapshot: GitTypes.RepoSnapshot) -> void:
	var staged := snapshot.staged_files.filter(func(f): return not f.is_data)
	var working := snapshot.working_files.filter(func(f): return not f.is_data)

	# A file with both staged and unstaged changes counts once
	var paths := {}
	for item: GitTypes.FileStatusItem in staged + working:
		paths[item.path] = true
	tabs.set_tab_title(TAB_CODE, "Code (%d)" % paths.size())

	# Data that got staged (outside the addon, say) blocks Commit
	var staged_data := snapshot.staged_files.filter(func(f): return f.is_data)
	if not staged_data.is_empty() and not snapshot.merge_in_progress:
		var data_section := _section(code_tree, "data_staged", "⚠ DATA STAGED, BLOCKS COMMIT (%d)" % staged_data.size(), COLOR_WARN)
		data_section.add_button(0, _get_icon("Remove"), TreeBtnId.UNSTAGE_DATA, false, "Unstage all data (changes are kept)")
		for item: GitTypes.FileStatusItem in staged_data:
			_file_row(data_section, item)

	var staged_section := _section(code_tree, "staged", "STAGED (%d)" % staged.size())
	if not staged.is_empty():
		staged_section.add_button(0, _get_icon("Remove"), TreeBtnId.UNSTAGE_ALL, false, "Unstage all")
	for item: GitTypes.FileStatusItem in staged:
		var row := _file_row(staged_section, item)
		row.add_button(0, _get_icon("Remove"), TreeBtnId.UNSTAGE, false, "Unstage")

	var changes_section := _section(code_tree, "changes", "CHANGES (%d)" % working.size())
	if working.any(func(f): return not f.submodule_dirty_only):
		changes_section.add_button(0, _get_icon("Add"), TreeBtnId.STAGE_ALL, false, "Stage all")
		changes_section.add_button(0, _get_icon("Reload"), TreeBtnId.DISCARD_ALL, false, "Discard all")
	for item: GitTypes.FileStatusItem in working:
		var row := _file_row(changes_section, item)
		# Changes inside a submodule are committed there: nothing to stage or discard here
		if item.submodule_dirty_only:
			row.set_text(0, "%s [Changes inside submodule]" % item.path)
			row.set_custom_color(0, COLOR_MUTED)
			row.set_tooltip_text(0, "%s\nCommit these changes in the submodule's own repository.\nOnce its commit changes, you can stage it here." % item.path)
			continue
		row.add_button(0, _get_icon("Add"), TreeBtnId.STAGE, false, "Stage")
		row.add_button(0, _get_icon("Reload"), TreeBtnId.DISCARD, false, "Discard changes")

func _rebuild_data_tree(snapshot: GitTypes.RepoSnapshot) -> void:
	tabs.set_tab_title(TAB_DATA, "Data (%d)" % snapshot.data_files.size())

	# Changelists
	var groups := lfs_manager.get_changelist_files()
	for cl: Changelists.Changelist in lfs_manager.changelists.get_all():
		var files: Array = groups.get(cl.id, [])
		_add_changelist(cl, files, snapshot)

	# Locked by others
	if not snapshot.locked_by_other_files.is_empty():
		var locks_section := _section(data_tree, "locked", "🟡 LOCKED BY OTHERS (%d)" % snapshot.locked_by_other_files.size(), COLOR_WARN)
		for item in snapshot.locked_by_other_files:
			var row := locks_section.create_child()
			row.set_text(0, "🟡 %s (%s)" % [item.path, item.lock_owner])
			row.set_custom_color(0, COLOR_WARN)
			row.set_metadata(0, item)
			row.set_tooltip_text(0, "Locked by: %s\nLock ID: %s" % [item.lock_owner, item.lock_id])
			row.add_button(0, _get_icon("Edit"), TreeBtnId.HIJACK, false, "Hijack (make writable to try changes locally)")

	if data_tree.get_root().get_child_count() == 0:
		var empty := _section(data_tree, "empty", "No data changes", COLOR_MUTED)
		empty.set_tooltip_text(0, "Data files you check out or change appear here, in changelists.")

func _add_changelist(cl: Changelists.Changelist, files: Array, snapshot: GitTypes.RepoSnapshot) -> void:
	# Default is hidden while it's empty; named changelists always show
	if cl.is_default() and files.is_empty() and not cl.is_shelved() and not cl.pending_push:
		return
	var count := cl.shelved_files.size() if cl.is_shelved() else files.size()
	var title := "📦 %s (%d)" % [cl.name, count]
	var color := Color(0.85, 0.85, 0.85)
	var tip := "Changelist"
	if cl.is_shelved():
		title += "  [shelved]"
		color = COLOR_MUTED
		tip = "Shelved: the changes are stashed. Unshelve to bring them back."
	elif cl.pending_push:
		title += "  [push pending]"
		color = COLOR_WARN
		tip = "Committed to %s, but not pushed yet. Submit again to push and release the locks." % cl.pending_branch
	var section := _section(data_tree, "changelist:" + cl.id, title, color)
	section.set_metadata(0, {"changelist": cl.id})
	section.set_tooltip_text(0, tip)

	if cl.is_shelved():
		section.add_button(0, _get_icon("Load"), TreeBtnId.CL_UNSHELVE, false, "Unshelve")
	else:
		var can_submit := not files.is_empty() or cl.pending_push
		var submit_tip := "Submit: commit, push and release the locks"
		if not snapshot.can_commit_data() and not snapshot.primary_data_branch.is_empty():
			submit_tip += " (switches to %s and back)" % snapshot.primary_data_branch
		section.add_button(0, _get_icon("MoveUp"), TreeBtnId.CL_SUBMIT, not can_submit, submit_tip)
		section.add_button(0, _get_icon("Save"), TreeBtnId.CL_SHELVE, files.is_empty(), "Shelve (stash the changes, keep the locks)")
	if not cl.is_default():
		section.add_button(0, _get_icon("Rename"), TreeBtnId.CL_RENAME, false, "Rename")
		section.add_button(0, _get_icon("Remove"), TreeBtnId.CL_DELETE, cl.is_shelved(), "Delete (files go back to Default)")

	if cl.is_shelved():
		for p in cl.shelved_files:
			var row := section.create_child()
			row.set_text(0, "  " + p)
			row.set_custom_color(0, COLOR_MUTED)
			row.set_selectable(0, false)
		return

	for item: GitTypes.FileStatusItem in files:
		var row := _file_row(section, item)
		if item.lock_state == GitTypes.LockState.HIJACKED and snapshot.can_lock_data() and item.lock_owner.is_empty():
			row.add_button(0, _get_icon("Lock"), TreeBtnId.LOCK, false, "Check out (take the lock)")
		if item.lock_state == GitTypes.LockState.LOCKED_BY_ME and item.change_state == GitTypes.ChangeState.UNMODIFIED:
			row.add_button(0, _get_icon("Unlock"), TreeBtnId.UNLOCK, false, "Release the lock")
		row.add_button(0, _get_icon("ArrowRight"), TreeBtnId.MOVE, false, "Move to another changelist")
		if item.change_state != GitTypes.ChangeState.UNMODIFIED:
			row.add_button(0, _get_icon("Reload"), TreeBtnId.DISCARD, false, "Discard changes")

func _file_row(parent: TreeItem, item: GitTypes.FileStatusItem) -> TreeItem:
	var row := parent.create_child()
	var label := item.get_status_label()
	if item.change_state == GitTypes.ChangeState.UNMODIFIED and item.lock_state == GitTypes.LockState.LOCKED_BY_ME:
		label = "[Checked Out, unchanged]"
	row.set_text(0, "%s %s %s" % [item.get_status_emoji(), item.path, label])
	row.set_custom_color(0, item.get_status_color())
	row.set_metadata(0, item)
	var tip := item.path
	if item.lock_state == GitTypes.LockState.HIJACKED:
		tip += "\nChanged without holding the lock. Check it out before submitting."
		if not item.lock_owner.is_empty():
			tip += "\nCurrently locked by: %s" % item.lock_owner
	row.set_tooltip_text(0, tip)
	return row

func _on_tree_button_clicked(item: TreeItem, column: int, id: int, mouse_button_index: int) -> void:
	if mouse_button_index != MOUSE_BUTTON_LEFT:
		return
	var meta = item.get_metadata(column)
	var file_meta: GitTypes.FileStatusItem = meta if meta is GitTypes.FileStatusItem else null
	var cl_id: String = meta.get("changelist", "") if meta is Dictionary else ""

	match id:
		TreeBtnId.STAGE_ALL:
			lfs_manager.stage_all_valid_changes()
		TreeBtnId.UNSTAGE_ALL:
			lfs_manager.unstage_all()
		TreeBtnId.UNSTAGE_DATA:
			lfs_manager.unstage_data()
		TreeBtnId.DISCARD_ALL:
			_confirm_discard_all()
		TreeBtnId.STAGE:
			if file_meta != null:
				lfs_manager.stage_file(file_meta.path)
		TreeBtnId.UNSTAGE:
			if file_meta != null:
				lfs_manager.unstage_file(file_meta.path)
		TreeBtnId.DISCARD:
			if file_meta != null:
				_confirm_discard_file(file_meta.path)
		TreeBtnId.LOCK:
			if file_meta != null:
				lfs_manager.checkout_file(file_meta.path)
		TreeBtnId.UNLOCK:
			if file_meta != null:
				lfs_manager.unlock_file(file_meta.path)
		TreeBtnId.HIJACK:
			if file_meta != null:
				lfs_manager.hijack_file(file_meta.path)
		TreeBtnId.MOVE:
			if file_meta != null:
				_show_move_menu(_selected_or(file_meta.path))
		TreeBtnId.CL_SUBMIT:
			_prompt_submit(cl_id)
		TreeBtnId.CL_SHELVE:
			lfs_manager.shelve_changelist(cl_id)
		TreeBtnId.CL_UNSHELVE:
			lfs_manager.unshelve_changelist(cl_id)
		TreeBtnId.CL_RENAME:
			var cl := lfs_manager.changelists.get_changelist(cl_id)
			if cl != null:
				_prompt_name("Rename Changelist", cl.name, func(n): lfs_manager.rename_changelist(cl_id, n))
		TreeBtnId.CL_DELETE:
			lfs_manager.delete_changelist(cl_id)

## The selected file rows' paths, or just `path` if it isn't among them
func _selected_or(path: String) -> PackedStringArray:
	var paths := PackedStringArray()
	var sel := data_tree.get_next_selected(null)
	while sel != null:
		var m = sel.get_metadata(0)
		if m is GitTypes.FileStatusItem and m.is_data:
			paths.append(m.path)
		sel = data_tree.get_next_selected(sel)
	return paths if paths.has(path) else PackedStringArray([path])

# =========================================================================
# BRANCH MENU
# =========================================================================

func _build_branch_menu() -> void:
	var menu := branch_button.get_popup()
	menu.clear()
	_branch_actions.clear()
	var snapshot := lfs_manager.current_snapshot
	if not snapshot.is_repo:
		return

	for branch in snapshot.local_branches:
		var current := branch == snapshot.branch_name
		var label := branch
		if GitCLI.branch_matches(branch, snapshot.data_branches):
			label += "  (data)"
		menu.add_radio_check_item(label, _branch_actions.size())
		menu.set_item_checked(menu.item_count - 1, current)
		_branch_actions.append(func():
			if not current:
				lfs_manager.switch_branch(branch))

	if not snapshot.remote_branches.is_empty():
		menu.add_separator("Remote")
		for ref in snapshot.remote_branches:
			menu.add_item(ref, _branch_actions.size())
			_branch_actions.append(func(): lfs_manager.switch_to_remote_branch(ref))

	menu.add_separator()
	menu.add_item("New Branch...", _branch_actions.size())
	_branch_actions.append(func():
		var from := snapshot.branch_name if not snapshot.branch_name.is_empty() else "the current commit"
		_prompt_name("New Branch from %s" % from, "", func(n): lfs_manager.create_branch(n), "Branch name, e.g. feature/jump"))

# =========================================================================
# CONTEXT MENU
# =========================================================================

func _on_tree_mouse_selected(_position: Vector2, button: int, tree: Tree) -> void:
	if button != MOUSE_BUTTON_RIGHT:
		return
	_build_context_menu(tree)
	_popup_context_menu()

## Section rows can't be selected, so Tree would collapse or expand one on a
## right-click. Take the click first: a changelist gets its menu instead.
func _on_tree_gui_input(event: InputEvent, tree: Tree) -> void:
	if not (event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_RIGHT and event.pressed):
		return
	var row := tree.get_item_at_position(event.position)
	if row == null or not row.has_meta(SECTION_KEY):
		return
	tree.accept_event()
	var meta = row.get_metadata(0)
	if meta is Dictionary:
		_build_changelist_menu(meta.changelist)
		_popup_context_menu()

func _popup_context_menu() -> void:
	if context_menu.item_count == 0:
		return
	context_menu.reset_size()
	context_menu.position = Vector2i(get_screen_position() + get_local_mouse_position())
	context_menu.popup()

func _selected_rows(tree: Tree) -> Array[TreeItem]:
	var rows: Array[TreeItem] = []
	var row := tree.get_next_selected(null)
	while row != null:
		if row.get_metadata(0) is GitTypes.FileStatusItem:
			rows.append(row)
		row = tree.get_next_selected(row)
	return rows

func _clear_context_menu() -> void:
	context_menu.clear()
	_context_actions.clear()
	# Free the previous submenu now, so the new one can't clash with its name
	for child in context_menu.get_children():
		context_menu.remove_child(child)
		child.queue_free()

## The same actions as the changelist's buttons
func _build_changelist_menu(cl_id: String) -> void:
	_clear_context_menu()
	var cl := lfs_manager.changelists.get_changelist(cl_id)
	if cl == null:
		return
	var files: Array = lfs_manager.get_changelist_files().get(cl_id, [])
	if cl.is_shelved():
		_add_context_item("Unshelve", "Load", func(): lfs_manager.unshelve_changelist(cl_id))
	else:
		_add_context_item("Submit...", "MoveUp", func(): _prompt_submit(cl_id))
		context_menu.set_item_disabled(context_menu.item_count - 1, files.is_empty() and not cl.pending_push)
		_add_context_item("Shelve", "Save", func(): lfs_manager.shelve_changelist(cl_id))
		context_menu.set_item_disabled(context_menu.item_count - 1, files.is_empty())
	if not cl.is_default():
		context_menu.add_separator()
		_add_context_item("Rename...", "Rename", func():
			_prompt_name("Rename Changelist", cl.name, func(n): lfs_manager.rename_changelist(cl_id, n)))
		_add_context_item("Delete", "Remove", func(): lfs_manager.delete_changelist(cl_id))
		context_menu.set_item_disabled(context_menu.item_count - 1, cl.is_shelved())
	context_menu.add_separator()
	_add_context_item("New Changelist...", "Add", func():
		_prompt_name("New Changelist", "", func(n): lfs_manager.create_changelist(n)))

## Actions for the selected files. Each one applies to the files it makes sense
## for, and says how many when that isn't all of them.
func _build_context_menu(tree: Tree) -> void:
	_clear_context_menu()
	var rows := _selected_rows(tree)
	if rows.is_empty():
		return
	var snapshot := lfs_manager.current_snapshot

	# Keyed by path: a file can have both a staged and an unstaged row
	var all := {}
	var stage := {}
	var unstage := {}
	var check_out := {}
	var release := {}
	var hijack := {}
	var move := {}
	var discard := {}
	for row in rows:
		var item: GitTypes.FileStatusItem = row.get_metadata(0)
		var path := item.path
		all[path] = true
		if tree == code_tree:
			if item.staged_state == GitTypes.StagedState.STAGED:
				unstage[path] = true
			elif not item.submodule_dirty_only:
				stage[path] = true
				discard[path] = true
		elif row.get_parent().get_metadata(0) is Dictionary:
			# A file in a changelist
			move[path] = true
			if item.change_state != GitTypes.ChangeState.UNMODIFIED:
				discard[path] = true
			elif item.lock_state == GitTypes.LockState.LOCKED_BY_ME:
				release[path] = true
			if item.lock_state == GitTypes.LockState.HIJACKED and snapshot.can_lock_data() and item.lock_owner.is_empty():
				check_out[path] = true
		else:
			# Locked by someone else
			hijack[path] = true

	var total := all.size()
	_add_context_action("Stage", "Add", stage, total, func(p): lfs_manager.stage_paths(p))
	_add_context_action("Unstage", "Remove", unstage, total, func(p): lfs_manager.unstage_paths(p))
	_add_context_action("Check Out", "Lock", check_out, total, func(p): lfs_manager.checkout_files(p))
	_add_context_action("Release Lock", "Unlock", release, total, func(p): lfs_manager.unlock_files(p))
	_add_context_action("Hijack", "Edit", hijack, total, func(p): lfs_manager.hijack_files(p))
	if not move.is_empty():
		_add_move_submenu(PackedStringArray(move.keys()), total)
	_add_context_action("Discard Changes...", "Reload", discard, total, _confirm_discard)

	if context_menu.item_count > 0:
		context_menu.add_separator()
	if total == 1:
		var item: GitTypes.FileStatusItem = rows[0].get_metadata(0)
		if not item.res_path.is_empty() and FileAccess.file_exists(lfs_manager.cli.to_abs_path(item.path)):
			_add_context_item("Open", "Load", func(): _open_file(item))
			_add_context_item("Show in FileSystem", "Filesystem", func(): EditorInterface.select_file(item.res_path))
	var listed := "\n".join(PackedStringArray(all.keys()))
	_add_context_item("Copy Path" if total == 1 else "Copy Paths", "ActionCopy", func(): DisplayServer.clipboard_set(listed))

func _add_context_item(label: String, icon_name: String, action: Callable) -> void:
	context_menu.add_icon_item(_get_icon(icon_name), label, _context_actions.size())
	_context_actions.append(action)

## An item acting on `paths` (a set), left out when there are none
func _add_context_action(label: String, icon_name: String, paths: Dictionary, total: int, action: Callable) -> void:
	if paths.is_empty():
		return
	var list := PackedStringArray(paths.keys())
	if list.size() < total:
		label = "%s (%d of %d)" % [label, list.size(), total]
	_add_context_item(label, icon_name, action.bind(list))

func _add_move_submenu(paths: PackedStringArray, total: int) -> void:
	var menu := PopupMenu.new()
	var ids: Array[String] = []
	for cl: Changelists.Changelist in lfs_manager.changelists.get_all():
		if not cl.is_shelved():
			menu.add_item(cl.name, ids.size())
			ids.append(cl.id)
	menu.add_separator()
	menu.add_item("New Changelist...", 10000)
	menu.id_pressed.connect(func(id: int):
		if id == 10000:
			_prompt_name("New Changelist", "", func(n):
				lfs_manager.move_to_changelist(paths, lfs_manager.create_changelist(n)))
		else:
			lfs_manager.move_to_changelist(paths, ids[id])
	)
	var label := "Move to Changelist"
	if paths.size() < total:
		label += " (%d of %d)" % [paths.size(), total]
	context_menu.add_submenu_node_item(label, menu)

# =========================================================================
# DIALOGS
# =========================================================================

func _show_move_menu(paths: PackedStringArray) -> void:
	_move_paths = paths
	move_menu.clear()
	var all := lfs_manager.changelists.get_all()
	for i in all.size():
		if not all[i].is_shelved():
			move_menu.add_item(all[i].name, i)
	move_menu.add_separator()
	move_menu.add_item("New Changelist...", 10000)
	move_menu.position = Vector2i(get_screen_position() + get_local_mouse_position())
	move_menu.popup()

func _on_move_menu_id(id: int) -> void:
	var paths := _move_paths
	if id == 10000:
		_prompt_name("New Changelist", "", func(n):
			lfs_manager.move_to_changelist(paths, lfs_manager.create_changelist(n)))
		return
	var all := lfs_manager.changelists.get_all()
	if id >= 0 and id < all.size():
		lfs_manager.move_to_changelist(paths, all[id].id)

func _prompt_name(title: String, initial: String, on_ok: Callable, placeholder := "Changelist name") -> void:
	var dialog := ConfirmationDialog.new()
	dialog.title = title
	var edit := LineEdit.new()
	edit.text = initial
	edit.placeholder_text = placeholder
	edit.custom_minimum_size = Vector2(320, 0)
	dialog.add_child(edit)
	dialog.register_text_enter(edit)
	dialog.confirmed.connect(func():
		var n := edit.text.strip_edges()
		if not n.is_empty():
			on_ok.call(n)
	)
	_popup(dialog)
	edit.grab_focus()

func _prompt_submit(cl_id: String) -> void:
	var cl := lfs_manager.changelists.get_changelist(cl_id)
	if cl == null:
		return
	if cl.pending_push:
		lfs_manager.submit_changelist(cl_id, "")
		return
	var s := lfs_manager.current_snapshot
	var dialog := ConfirmationDialog.new()
	dialog.title = "Submit '%s'" % cl.name
	dialog.ok_button_text = "Submit"
	var box := VBoxContainer.new()
	dialog.add_child(box)
	var info := Label.new()
	if s.can_commit_data():
		info.text = "Commits the changelist to %s, pushes it, and releases its locks." % s.branch_name
	else:
		info.text = "Switches to %s, commits the changelist, pushes it, releases its locks, then switches back to %s.\nYour other changes are stashed during the switch and restored afterwards." % [s.primary_data_branch, s.branch_name]
	info.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	info.custom_minimum_size = Vector2(420, 0)
	box.add_child(info)
	var edit := TextEdit.new()
	edit.placeholder_text = "Describe the change (commit message)"
	edit.text = cl.description if not cl.description.is_empty() else ("" if cl.is_default() else cl.name)
	edit.custom_minimum_size = Vector2(420, 90)
	edit.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	box.add_child(edit)
	dialog.confirmed.connect(func():
		lfs_manager.changelists.set_description(cl_id, edit.text)
		lfs_manager.submit_changelist(cl_id, edit.text)
	)
	_popup(dialog)
	edit.grab_focus()

func _popup(dialog: Window) -> void:
	dialog.visibility_changed.connect(func():
		if not dialog.visible:
			dialog.queue_free()
	)
	add_child(dialog)
	dialog.popup_centered()

func _confirm_discard_file(path: String) -> void:
	_confirm("Discard local changes to %s? This can't be undone." % path.get_file(), func():
		lfs_manager.revert_file(path))

func _confirm_discard(paths: PackedStringArray) -> void:
	if paths.size() == 1:
		_confirm_discard_file(paths[0])
		return
	_confirm("Discard local changes to %d files? New files are moved to the trash. This can't be undone." % paths.size(), func():
		lfs_manager.revert_files(paths))

func _confirm_discard_all() -> void:
	var paths := PackedStringArray()
	for f in lfs_manager.current_snapshot.working_files:
		if not f.is_data and not f.submodule_dirty_only:
			paths.append(f.path)
	if paths.is_empty():
		return
	_confirm("Discard all %d unstaged code changes? New files are moved to the trash. This can't be undone." % paths.size(), func():
		lfs_manager.revert_files(paths))

func _confirm(text: String, on_ok: Callable) -> void:
	var dialog := ConfirmationDialog.new()
	dialog.title = "Discard Changes"
	dialog.dialog_text = text
	dialog.ok_button_text = "Discard"
	dialog.confirmed.connect(on_ok)
	_popup(dialog)

func _on_item_double_clicked(tree: Tree) -> void:
	var selected := tree.get_selected()
	if selected == null:
		return
	var meta = selected.get_metadata(0)
	if meta is GitTypes.FileStatusItem:
		_open_file(meta)

func _open_file(item: GitTypes.FileStatusItem) -> void:
	var res_p := item.res_path
	if res_p.is_empty():
		return
	if ResourceLoader.exists(res_p):
		var res = ResourceLoader.load(res_p)
		if res != null:
			EditorInterface.edit_resource(res)
	elif FileAccess.file_exists(lfs_manager.cli.to_abs_path(item.path)):
		EditorInterface.select_file(res_p)

func _get_icon(icon_name: String) -> Texture2D:
	if EditorInterface.get_editor_theme().has_icon(icon_name, "EditorIcons"):
		return EditorInterface.get_editor_theme().get_icon(icon_name, "EditorIcons")
	return null
