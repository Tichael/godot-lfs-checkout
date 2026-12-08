@tool
extends RefCounted

## Owns the repository snapshot and runs every git operation off the main thread.
## All public methods must be called from the main thread; callbacks and signals
## are always delivered on the main thread.

const GitTypes = preload("git_types.gd")
const GitCLI = preload("git_cli.gd")
const Changelists = preload("changelists.gd")

signal snapshot_updated(snapshot: GitTypes.RepoSnapshot)
signal operation_started(op_name: String)
signal operation_completed(op_name: String, success: bool, message: String)
## What the running operation is doing, "" once nothing is running
signal progress_changed(text: String)
signal hijacked_staged_detected(hijacked_items: Array[GitTypes.FileStatusItem])
## Git LFS isn't fully set up in this clone. fixable: install_lfs() can fix part of it.
signal lfs_setup_problem(problems: PackedStringArray, fixable: bool)

var cli: GitCLI
var changelists: Changelists
var current_snapshot: GitTypes.RepoSnapshot

# The local status and the server locks are refreshed separately: the status is quick
# to read, the locks need the server. All of this is main thread only.
var _local: GitTypes.RepoSnapshot   # null until the first status is read
var _reading_local := false
var _local_queued := false
var _locks: Dictionary = {}         # repo path -> LockRecord
var _locks_known := false           # the first lock query has finished
var _lock_error := ""
var _reading_locks := false
var _locks_queued := false
var _lockable_cache: Dictionary = {}  # repo path -> bool, main thread only
var _running_ops := 0               # main thread only

## The addon folder as a repo path (e.g. "game/addons/lfs_checkout"), for the hook
var addon_repo_dir: String = ""

func _init(base_dir: String = ""):
	cli = GitCLI.new(base_dir)
	current_snapshot = GitTypes.RepoSnapshot.new()
	# This script is in <addon>/core/
	var addon_res_dir: String = (get_script() as Script).resource_path.get_base_dir().get_base_dir()
	addon_repo_dir = cli.to_repo_path(addon_res_dir)
	changelists = Changelists.new()
	if cli.is_repo():
		changelists.load_from(cli.get_state_dir())
	else:
		changelists.load_from("")

# =========================================================================
# REFRESH
# =========================================================================

## Refresh the local status and the server locks in the background
func refresh_async() -> void:
	refresh_local()
	refresh_locks()

## Read the git status again. If it's already being read, it's read once more
## afterwards, since the result may miss the latest change.
func refresh_local() -> void:
	if _reading_local:
		_local_queued = true
		return
	_note_refresh_started()
	_reading_local = true
	_local_queued = false
	WorkerThreadPool.add_task(func():
		_on_local_ready.call_deferred(_read_local_sync())
	)

## Ask the server for the locks again
func refresh_locks() -> void:
	if _reading_locks:
		_locks_queued = true
		return
	_note_refresh_started()
	_reading_locks = true
	_locks_queued = false
	# An empty answer only needs checking when it would change something
	var check_empty := not _locks_known or not _locks.is_empty() or not _lock_error.is_empty()
	WorkerThreadPool.add_task(func():
		var res := {"success": true, "error": "", "locks": []}
		if cli.is_repo():
			var config := cli.get_config_state()
			res = cli.get_lfs_locks(config.name, config.email, check_empty)
		_on_locks_ready.call_deferred(res)
	)

func _note_refresh_started() -> void:
	if not _reading_local and not _reading_locks:
		operation_started.emit("Refreshing Status")

func _note_refresh_done() -> void:
	if not _reading_local and not _reading_locks:
		operation_completed.emit("Refresh", true, "Status updated")

func _on_local_ready(snapshot: GitTypes.RepoSnapshot) -> void:
	_reading_local = false
	if _local_queued:
		# Something changed while the status was being read; it may be stale.
		refresh_local()
		return
	_local = snapshot
	_lockable_cache.clear()
	_publish(true)
	_note_refresh_done()

func _on_locks_ready(res: Dictionary) -> void:
	_reading_locks = false
	if _locks_queued:
		# A lock was taken or released since; this list may not have it.
		refresh_locks()
		return
	# When the query fails, the last known locks are a better guess than none
	_lock_error = "" if res.success else res.error
	if res.success:
		_locks.clear()
		for lock: GitTypes.LockRecord in res.locks:
			_locks[lock.path] = lock
	_locks_known = true
	_publish(true)
	_note_refresh_done()

## Show the latest status and locks. Waits for the first of each: without the locks,
## every checked out file would look hijacked.
## prune: forget changelist assignments for files that are no longer changed or checked out
func _publish(prune: bool = false) -> void:
	if _local == null or not _locks_known:
		return
	_local.active_server_locks = _locks.duplicate()
	_local.lock_error = _lock_error
	_sort_files(_local)
	current_snapshot = _local

	# As below, but this doesn't depend on the locks
	if prune and _running_ops == 0 and not _reading_local:
		var edited := {}
		for entry in _local.entries:
			edited[entry.path] = true
		for p in changelists.shelved_paths():
			edited[p] = true
		changelists.prune_loaded(edited)

	# Not during an operation, which may have stashed files or switched branches, and
	# not while the status is outdated or it's unknown which files are checked out
	if prune and _running_ops == 0 and not _reading_local and _lock_error.is_empty():
		var live := {}
		for f in current_snapshot.data_files:
			live[f.path] = true
		for p in changelists.shelved_paths():
			live[p] = true
		changelists.prune(live)
	snapshot_updated.emit(current_snapshot)

	var staged_hijacked: Array[GitTypes.FileStatusItem] = []
	for f in current_snapshot.staged_files:
		if f.lock_state == GitTypes.LockState.HIJACKED:
			staged_hijacked.append(f)
	if not staged_hijacked.is_empty():
		hijacked_staged_detected.emit(staged_hijacked)

## Show what an operation did, without waiting for a refresh. res can have:
## - locked: Array[LockRecord], locks it took
## - unlocked: PackedStringArray, locks it released
## - cleaned: PackedStringArray, files that no longer have local changes
func _apply_result(res: Dictionary) -> void:
	var locked: Array = res.get("locked", [])
	var unlocked: PackedStringArray = res.get("unlocked", PackedStringArray())
	for lock: GitTypes.LockRecord in locked:
		_locks[lock.path] = lock
	for p in unlocked:
		_locks.erase(p)
	if _reading_locks and not (locked.is_empty() and unlocked.is_empty()):
		_locks_queued = true
	var cleaned: PackedStringArray = res.get("cleaned", PackedStringArray())
	if _local != null and not cleaned.is_empty():
		_local.entries = _local.entries.filter(func(e): return not cleaned.has(e.path))

## Everything in a snapshot except the locks and the file lists.
## Runs on a worker thread. Only touches `cli` and the new snapshot.
func _read_local_sync() -> GitTypes.RepoSnapshot:
	var snapshot := GitTypes.RepoSnapshot.new()
	snapshot.is_repo = cli.is_repo()
	if not snapshot.is_repo:
		return snapshot

	# 1. Data workflow state
	var config := cli.get_config_state()
	snapshot.current_user_name = config.name
	snapshot.current_user_email = config.email
	snapshot.bypass_enabled = config.bypass
	var data_config := cli.get_data_config()
	snapshot.data_branches = data_config.branches
	snapshot.allow_lock_on_code_branches = data_config.allow_lock_on_code_branches
	var git_paths := cli.get_git_paths(PackedStringArray(["hooks", "MERGE_HEAD"]))
	snapshot.hook_state = cli.get_hook_state(addon_repo_dir, git_paths[0])
	snapshot.lfs_setup = cli.build_lfs_setup(config.filter_ok, git_paths[0])
	snapshot.merge_in_progress = FileAccess.file_exists(git_paths[1])
	var branches := cli.get_branches()
	snapshot.local_branches = branches.local
	snapshot.remote_branches = branches.remote
	snapshot.primary_data_branch = GitCLI.get_primary_data_branch(snapshot.data_branches, branches.refs)

	# 2. Working tree and index status
	var status := cli.get_status()
	snapshot.branch_name = status.branch.head
	snapshot.upstream_name = status.branch.upstream
	snapshot.ahead_count = status.branch.ahead
	snapshot.behind_count = status.branch.behind
	snapshot.on_data_branch = GitCLI.branch_matches(snapshot.branch_name, snapshot.data_branches)
	snapshot.entries = status.entries

	# 3. Lockable attribute for every changed path, and for the asset each changed
	#    .import file belongs to
	var to_check := PackedStringArray()
	for entry in status.entries:
		to_check.append(entry.path)
		if (entry.path as String).ends_with(".import"):
			to_check.append((entry.path as String).trim_suffix(".import"))
	snapshot.lockable = cli.check_lockable_attributes(to_check)
	return snapshot

## Work out the file lists of a snapshot from its changed files and its locks.
## Makes new lists, so one that's being read elsewhere doesn't change.
func _sort_files(snapshot: GitTypes.RepoSnapshot) -> void:
	var staged: Array[GitTypes.FileStatusItem] = []
	var working: Array[GitTypes.FileStatusItem] = []
	var hijacked: Array[GitTypes.FileStatusItem] = []
	var by_others: Array[GitTypes.FileStatusItem] = []
	var data: Array[GitTypes.FileStatusItem] = []
	var changed := {}

	# 1. Changed files
	for entry in snapshot.entries:
		var p: String = entry.path
		var is_new: bool = entry.index == "?" or entry.index == "A"

		var item := GitTypes.FileStatusItem.new()
		item.path = p
		item.res_path = cli.to_res_path(p)
		item.is_lockable = snapshot.lockable.get(p, false)
		item.is_data = GitCLI.is_data_path(p, snapshot.lockable)
		item.submodule_dirty_only = entry.get("submodule_dirty_only", false)
		item.change_state = _code_to_change_state(entry.work if entry.work != " " else entry.index)
		if is_new:
			item.change_state = GitTypes.ChangeState.UNTRACKED if entry.index == "?" else GitTypes.ChangeState.ADDED

		var lock: GitTypes.LockRecord = snapshot.active_server_locks.get(p, null)
		if lock != null:
			item.lock_owner = lock.owner
			item.lock_id = lock.id

		if lock != null and lock.is_mine:
			item.lock_state = GitTypes.LockState.LOCKED_BY_ME
		elif item.is_lockable and is_new:
			# Not in HEAD yet: nobody can hold its lock, so committing it is fine.
			item.lock_state = GitTypes.LockState.NEW_FILE
		elif item.is_lockable:
			# Changed without holding the lock (unlocked, or locked by someone else).
			item.lock_state = GitTypes.LockState.HIJACKED
		elif lock != null:
			item.lock_state = GitTypes.LockState.LOCKED_BY_OTHER
		else:
			item.lock_state = GitTypes.LockState.NOT_LOCKABLE

		if entry.index != " " and entry.index != "?":
			var staged_item := item.duplicate_item()
			staged_item.staged_state = GitTypes.StagedState.STAGED
			staged_item.change_state = _code_to_change_state(entry.index)
			staged.append(staged_item)

		if entry.work != " ":
			var work_item := item.duplicate_item()
			work_item.staged_state = GitTypes.StagedState.UNSTAGED
			if work_item.lock_state == GitTypes.LockState.HIJACKED:
				hijacked.append(work_item)
			else:
				working.append(work_item)

		changed[p] = item
		if item.is_data:
			data.append(item)

	# 2. Files locked by others, whether or not they're changed locally.
	#    Files you've checked out but not changed yet go in the changelists.
	for l_path in snapshot.active_server_locks:
		var l: GitTypes.LockRecord = snapshot.active_server_locks[l_path]
		if l.is_mine and changed.has(l_path):
			continue
		var item := GitTypes.FileStatusItem.new()
		item.path = l_path
		item.res_path = cli.to_res_path(l_path)
		item.is_lockable = true
		item.is_data = l.is_mine
		item.lock_state = GitTypes.LockState.LOCKED_BY_ME if l.is_mine else GitTypes.LockState.LOCKED_BY_OTHER
		item.lock_owner = l.owner
		item.lock_id = l.id
		if l.is_mine:
			data.append(item)
		else:
			by_others.append(item)

	snapshot.staged_files = staged
	snapshot.working_files = working
	snapshot.hijacked_files = hijacked
	snapshot.locked_by_other_files = by_others
	snapshot.data_files = data
	snapshot.changed_files = changed

func _code_to_change_state(code: String) -> GitTypes.ChangeState:
	match code:
		"M": return GitTypes.ChangeState.MODIFIED
		"A": return GitTypes.ChangeState.ADDED
		"D": return GitTypes.ChangeState.DELETED
		"R", "C": return GitTypes.ChangeState.RENAMED
		"?": return GitTypes.ChangeState.UNTRACKED
		"U": return GitTypes.ChangeState.CONFLICTED
		_: return GitTypes.ChangeState.MODIFIED

# =========================================================================
# QUERIES (main thread)
# =========================================================================

## Whether a path is lockable. Uses the snapshot when it can; otherwise asks git once
## and caches the answer until the next refresh.
func is_path_lockable(path: String) -> bool:
	var repo_path := cli.to_repo_path(path)
	if current_snapshot.lockable.has(repo_path):
		return current_snapshot.lockable[repo_path]
	if not _lockable_cache.has(repo_path):
		_lockable_cache[repo_path] = cli.is_path_lockable(repo_path)
	return _lockable_cache[repo_path]

func get_lock(path: String) -> GitTypes.LockRecord:
	return current_snapshot.active_server_locks.get(cli.to_repo_path(path), null)

func get_changed_item(path: String) -> GitTypes.FileStatusItem:
	return current_snapshot.changed_files.get(cli.to_repo_path(path), null)

func is_file_hijacked(path: String) -> bool:
	var item := get_changed_item(path)
	return item != null and item.lock_state == GitTypes.LockState.HIJACKED

# =========================================================================
# ACTIONS
# =========================================================================

## Run work() on a worker thread, then report on the main thread. What the result says
## it did (see _apply_result) shows right away; the rest shows once the status is read again.
## work() must return a result Dictionary from GitCLI.
## callback(success: bool, message: String)
func _run_op(started_label: String, op_name: String, work: Callable, callback: Callable, ok_message: String = "") -> void:
	operation_started.emit(started_label)
	_running_ops += 1
	progress_changed.emit(started_label)
	WorkerThreadPool.add_task(func():
		var res: Dictionary = work.call()
		_finish_op.call_deferred(op_name, res, ok_message, callback)
	)

func _finish_op(op_name: String, res: Dictionary, ok_message: String, callback: Callable) -> void:
	_running_ops -= 1
	var success: bool = res.success
	var message: String = ok_message if success and not ok_message.is_empty() else res.output
	_apply_result(res)
	if _running_ops == 0:
		progress_changed.emit("")
	operation_completed.emit(op_name, success, message)
	if callback.is_valid():
		callback.call(success, message)
	_publish()
	refresh_local()
	# A failure may come from a lock that isn't known here yet
	if not success or op_name in ["Fetch", "Pull"]:
		refresh_locks()

## Say what the running operation is doing. Can be called from its worker thread.
func _report_progress(text: String) -> void:
	_emit_progress.call_deferred(text)

func _emit_progress(text: String) -> void:
	if _running_ops > 0:
		progress_changed.emit(text)

func _fail_now(op_name: String, message: String, callback: Callable) -> void:
	operation_completed.emit(op_name, false, message)
	if callback.is_valid():
		callback.call(false, message)

func checkout_file(path: String, callback: Callable = Callable(), changelist_id: String = "") -> void:
	checkout_files(PackedStringArray([path]), callback, changelist_id)

## Check out (lock) files on the LFS server, optionally into a changelist.
## Files that can't be checked out don't stop the others.
##
## On a data branch: only when you have the latest version of the file.
## On a code branch: only when .lfscheckout allows it. The data will be submitted
## to the primary data branch, so the file must match that branch on the server.
## If your copy is unchanged and older, it's replaced with the latest version first.
func checkout_files(paths: PackedStringArray, callback: Callable = Callable(), changelist_id: String = "") -> void:
	var repo_paths := _to_repo_paths(paths)
	if repo_paths.is_empty():
		return
	var described := _describe(repo_paths)
	var locked := []  # an Array, so both lambdas share it
	var loaded_blobs := {}  # shared too
	_run_op("Checking out " + described, "Lock File", func():
		var branch := cli.get_current_branch()
		var data_config := cli.get_data_config()
		var patterns: PackedStringArray = data_config.branches
		var on_data := GitCLI.branch_matches(branch, patterns) or cli.is_bypass_enabled()
		if not on_data and not data_config.allow_lock_on_code_branches:
			return cli.result_fail("Can't check out %s on %s. Data changes go on a data branch (%s). Hijack the file instead to try a change locally." % [
				described, branch if not branch.is_empty() else "a detached HEAD", ", ".join(patterns)])

		var primary := GitCLI.get_primary_data_branch(patterns, cli.get_branches().refs)
		var base := cli.get_data_base_ref(on_data, primary)
		var stale := cli.get_stale_files(repo_paths, base)
		var to_lock := PackedStringArray()
		var loaded := PackedStringArray()
		var errors := PackedStringArray()
		for p in repo_paths:
			match stale.get(p, ""):
				"stale_clean":
					if on_data:
						errors.append("A newer version of %s is on the server. Pull before checking it out." % p)
						continue
					var restored := cli.restore_from(base, p)
					if not restored.success:
						errors.append(restored.output)
						continue
					loaded.append(p)
				"stale_modified":
					errors.append("A newer version of %s is on %s, and loading it would overwrite your local copy or its .import file. Revert them, or save a copy and reapply your edits after checking out." % [p, base])
					continue
			to_lock.append(p)
		if not loaded.is_empty():
			var with_imports := loaded.duplicate()
			for p in loaded:
				with_imports.append(p + ".import")
			loaded_blobs.merge(cli.get_blobs(base, with_imports).blobs)

		var res := cli.lock_files(to_lock)
		locked.append_array(res.locked)
		if not res.success:
			errors.append(res.output)
		var message := "Locked " + described
		if not loaded.is_empty():
			message += " (loaded the latest version of %s from %s)" % [_describe(loaded), base]
		var result := cli.result_ok(message) if errors.is_empty() else cli.result_fail("\n".join(errors))
		result.locked = res.locked
		return result
	, func(ok, msg):
		changelists.set_loaded(loaded_blobs)
		if not changelist_id.is_empty() and not locked.is_empty():
			changelists.assign(PackedStringArray(locked.map(func(lock): return lock.path)), changelist_id)
		if callback.is_valid():
			callback.call(ok, msg)
	)

func _to_repo_paths(paths: PackedStringArray) -> PackedStringArray:
	var repo_paths := PackedStringArray()
	for p in paths:
		repo_paths.append(cli.to_repo_path(p))
	return repo_paths

static func _describe(paths: PackedStringArray) -> String:
	return paths[0] if paths.size() == 1 else "%d files" % paths.size()

func unlock_file(path: String, force: bool = false, callback: Callable = Callable()) -> void:
	unlock_files(PackedStringArray([path]), force, callback)

## Release locks on the LFS server.
## Refused while commits touching the file haven't been pushed: releasing the lock
## then would let someone else edit an older version. force skips that check.
func unlock_files(paths: PackedStringArray, force: bool = false, callback: Callable = Callable()) -> void:
	var repo_paths := _to_repo_paths(paths)
	if repo_paths.is_empty():
		return
	_run_op("Unlocking " + _describe(repo_paths), "Unlock File", func():
		var to_unlock := PackedStringArray()
		var errors := PackedStringArray()
		for p in repo_paths:
			if not force and cli.has_unpushed_commits(p):
				errors.append("%s has commits that aren't pushed yet. Push them before releasing the lock." % p)
			else:
				to_unlock.append(p)
		var res := cli.unlock_files(to_unlock, force)
		if not res.success:
			errors.append(res.output)
		var result := cli.result_ok("Unlocked") if errors.is_empty() else cli.result_fail("\n".join(errors))
		result.unlocked = res.unlocked
		return result
	, callback)

## Turn the emergency bypass for the data branch rules on or off (this clone only)
func set_bypass(enabled: bool, callback: Callable = Callable()) -> void:
	_run_op("Changing bypass", "Bypass", func(): return cli.set_bypass(enabled), callback,
		"Data branch rules bypassed" if enabled else "Data branch rules enforced")

## Install or update the pre-commit hook
func install_hook(callback: Callable = Callable()) -> void:
	_run_op("Installing hook", "Install Hook", func(): return cli.install_hook(addon_repo_dir), callback)

## Install the hook if it's missing or outdated. Leaves a hook the addon didn't install alone.
func ensure_hook() -> void:
	WorkerThreadPool.add_task(func():
		if not cli.is_repo():
			return
		if cli.get_hook_state(addon_repo_dir) != "installed":
			# For a foreign hook this returns the instructions to add the check by hand
			_report_hook.call_deferred(cli.install_hook(addon_repo_dir))
	)

## Set lfs.<endpoint>.locksverify to true where it's unset. Leaves explicit values alone.
func ensure_locksverify() -> void:
	WorkerThreadPool.add_task(func():
		if not cli.is_repo():
			return
		var res := cli.ensure_locksverify()
		if not res.success or not res.output.is_empty():
			_report_config.call_deferred(res)
	)

## Stop Git LFS from trying pure SSH first on servers that refuse it. Leaves explicit values alone.
func ensure_ssh_transfer() -> void:
	WorkerThreadPool.add_task(func():
		if not cli.is_repo():
			return
		var res := cli.ensure_ssh_transfer()
		if not res.success or not res.output.is_empty():
			_report_config.call_deferred(res)
	)

func _report_config(res: Dictionary) -> void:
	if res.success:
		print("LFS Checkout: ", res.output)
	else:
		push_warning("LFS Checkout: " + res.output)

func _report_hook(res: Dictionary) -> void:
	if res.success:
		print("LFS Checkout: ", res.output)
	else:
		push_warning("LFS Checkout: " + res.output)
	refresh_async()

## Configure the LFS filter and add missing LFS hooks. Never replaces existing hooks.
func install_lfs(callback: Callable = Callable()) -> void:
	_run_op("Setting up Git LFS", "Set Up Git LFS", func(): return cli.install_lfs(), func(ok, msg):
		if ok:
			print("LFS Checkout: ", msg)
		if callback.is_valid():
			callback.call(ok, msg)
	)

## Check the Git LFS setup of this clone. If something is missing, warn in the
## Output panel and emit lfs_setup_problem so the user can be offered a fix.
func check_lfs_setup() -> void:
	WorkerThreadPool.add_task(func():
		if not cli.is_repo():
			return
		var setup := cli.get_lfs_setup()
		if not GitCLI.lfs_setup_ok(setup):
			_report_lfs_setup.call_deferred(setup)
	)

func _report_lfs_setup(setup: Dictionary) -> void:
	var problems := describe_lfs_problems(setup)
	push_warning("LFS Checkout: Git LFS isn't fully set up in this clone.\n  " + "\n  ".join(problems))
	lfs_setup_problem.emit(problems, GitCLI.lfs_setup_fixable(setup))

## One line per problem, for the Output panel and dialogs
func describe_lfs_problems(setup: Dictionary) -> PackedStringArray:
	var lines := PackedStringArray()
	if setup.is_empty():
		return lines
	if not setup.lfs_found:
		lines.append("Git LFS isn't installed (git lfs version failed). Install it from https://git-lfs.com.")
		return lines
	if not setup.filter_ok:
		lines.append("The Git LFS filter isn't configured, so LFS files are committed as normal git files.")
	if not setup.missing_hooks.is_empty():
		var missing: PackedStringArray = setup.missing_hooks
		var effects := PackedStringArray()
		var push_missing := "pre-push" in missing
		if push_missing:
			effects.append("pushes don't upload LFS files")
		if missing.size() > (1 if push_missing else 0):
			effects.append("lockable files aren't always made read-only")
		lines.append("Missing Git LFS hooks: %s, so %s." % [", ".join(missing), " and ".join(effects)])
	if not setup.foreign_hooks.is_empty():
		lines.append(cli.foreign_lfs_hooks_message(setup.foreign_hooks))
	return lines

func hijack_file(path: String, callback: Callable = Callable()) -> void:
	hijack_files(PackedStringArray([path]), callback)

## Make files writable locally without taking their locks
func hijack_files(paths: PackedStringArray, callback: Callable = Callable()) -> void:
	if paths.is_empty():
		return
	_run_op("Hijacking " + _describe(paths), "Hijack File", func():
		var errors := PackedStringArray()
		for p in paths:
			var res := cli.hijack_file(p)
			if not res.success:
				errors.append(res.output)
		return cli.result_ok("Writable (hijacked for local edits)") if errors.is_empty() else cli.result_fail("\n".join(errors))
	, callback)

## Discard local changes. New files are moved to the trash.
func revert_file(path: String, callback: Callable = Callable()) -> void:
	revert_files(PackedStringArray([path]), callback)

func revert_files(paths: PackedStringArray, callback: Callable = Callable()) -> void:
	# Gather what each file needs on the main thread, where the snapshot lives.
	var jobs: Array[Dictionary] = []
	for p in paths:
		var item := get_changed_item(p)
		var lock := get_lock(p)
		# Never touch a submodule's uncommitted work from here
		if item != null and item.submodule_dirty_only:
			_fail_now("Revert", "'%s' has uncommitted changes inside the submodule. Revert them in its own repository." % item.path, callback)
			return
		jobs.append({
			"path": cli.to_repo_path(p),
			"is_new": item != null and item.is_new(),
			"keep_writable": lock != null and lock.is_mine,
		})
	var label: String = "Reverting " + (jobs[0].path if jobs.size() == 1 else "%d files" % jobs.size())
	_run_op(label, "Revert", func():
		for job in jobs:
			var res: Dictionary = cli.revert_file(job.path, job.is_new, job.keep_writable)
			if not res.success:
				return res
		var done := cli.result_ok("Reverted")
		done.cleaned = PackedStringArray(jobs.map(func(job): return job.path))
		return done
	, callback)

## Data is committed by submitting a changelist, so it's only staged by hand
## to finish a merge. Changes inside a submodule can't be staged from here.
func can_stage(item: GitTypes.FileStatusItem) -> bool:
	if item == null:
		return true
	return not item.submodule_dirty_only and (not item.is_data or current_snapshot.merge_in_progress)

## Stage a file. Hijacked files are refused: take the lock first.
## Data files are refused too, outside a merge.
func stage_file(path: String, callback: Callable = Callable()) -> void:
	var repo_path := cli.to_repo_path(path)
	if is_file_hijacked(repo_path):
		_fail_now("Stage Blocked", "Cannot stage hijacked file '%s'. Check it out (take the lock) first." % repo_path, callback)
		return
	var item := get_changed_item(repo_path)
	if not can_stage(item):
		var reason := "'%s' is a data file. Submit its changelist to commit it."
		if item.submodule_dirty_only:
			reason = "'%s' has uncommitted changes inside the submodule. Commit them in its own repository."
		_fail_now("Stage Blocked", reason % repo_path, callback)
		return
	_run_op("Staging " + repo_path, "Stage", func(): return cli.stage_files(PackedStringArray([repo_path])), callback, "Staged")

## Stage every change except hijacked files and, outside a merge, data files
func stage_all_valid_changes(callback: Callable = Callable()) -> void:
	var paths := PackedStringArray()
	for item in current_snapshot.working_files:
		if can_stage(item):
			paths.append(item.path)
	_run_op("Staging Changes", "Stage All", func(): return cli.stage_files(paths), callback, "Staged all valid changes")

func unstage_file(path: String, callback: Callable = Callable()) -> void:
	_run_op("Unstaging " + path, "Unstage", func(): return cli.unstage_files(PackedStringArray([path])), callback, "Unstaged")

## Stage several files in one git run (one run each would fight over the index
## lock). Files that can't be staged are left out.
func stage_paths(paths: PackedStringArray, callback: Callable = Callable()) -> void:
	var valid := PackedStringArray()
	for p in paths:
		if not is_file_hijacked(p) and can_stage(get_changed_item(p)):
			valid.append(p)
	_run_op("Staging %d files" % valid.size(), "Stage", func(): return cli.stage_files(valid), callback, "Staged")

func unstage_paths(paths: PackedStringArray, callback: Callable = Callable()) -> void:
	_run_op("Unstaging %d files" % paths.size(), "Unstage", func(): return cli.unstage_files(paths), callback, "Unstaged")

## Unstage every staged hijacked file
func unstage_all_hijacked(callback: Callable = Callable()) -> void:
	var paths := PackedStringArray()
	for f in current_snapshot.staged_files:
		if f.lock_state == GitTypes.LockState.HIJACKED:
			paths.append(f.path)
	_run_op("Unstaging Hijacked Files", "Unstage Hijacked", func(): return cli.unstage_files(paths), callback, "Unstaged hijacked files")

func unstage_all(callback: Callable = Callable()) -> void:
	_run_op("Unstaging All", "Unstage All", func(): return cli.unstage_all(), callback, "Unstaged all")

## Take data files out of the index, keeping their changes
func unstage_data(callback: Callable = Callable()) -> void:
	_run_op("Unstaging Data", "Unstage Data", func():
		var staged := cli.get_staged_data_paths()
		if not staged.success:
			return staged
		return cli.unstage_files(staged.paths)
	, callback, "Unstaged data files")

## Commit what's staged. Refused while data files are staged, except to finish a merge.
func commit(message: String, callback: Callable = Callable()) -> void:
	if message.strip_edges().is_empty():
		_fail_now("Commit", "Commit message cannot be empty", callback)
		return
	_run_op("Committing", "Commit", func():
		# Ask git now: the snapshot may not show what was staged outside the editor
		if not cli.is_merge_in_progress():
			var staged := cli.get_staged_data_paths()
			if not staged.success:
				return staged
			var data: PackedStringArray = staged.paths
			if not data.is_empty():
				var listed := "\n  ".join(data.slice(0, 10))
				if data.size() > 10:
					listed += "\n  ...and %d more" % (data.size() - 10)
				return cli.result_fail("Commit is for code, but %d data files are staged. Unstage them, then commit. Data is committed by submitting its changelist.\n  %s" % [data.size(), listed])
		return cli.commit(message)
	, callback, "Committed")

func push(callback: Callable = Callable()) -> void:
	_run_op("Pushing to remote", "Push", func(): return cli.push(), callback, "Pushed")

func pull(callback: Callable = Callable()) -> void:
	_run_op("Pulling latest changes", "Pull", func(): return cli.pull(), callback, "Pulled latest")

func fetch(callback: Callable = Callable()) -> void:
	_run_op("Fetching remote", "Fetch", func(): return cli.fetch(), callback, "Fetched")

# =========================================================================
# BRANCHES
# =========================================================================

func switch_branch(branch: String, callback: Callable = Callable()) -> void:
	_change_branch("Switch Branch", branch, func(): return cli.switch_branch(branch), callback)

## Check out "<remote>/<name>" as a new local branch
func switch_to_remote_branch(ref: String, callback: Callable = Callable()) -> void:
	_change_branch("Switch Branch", ref, func(): return cli.switch_to_remote_branch(ref), callback)

func create_branch(branch: String, callback: Callable = Callable()) -> void:
	_change_branch("Create Branch", branch, func(): return cli.create_branch(branch), callback)

## Uncommitted changes come along to the new branch; git refuses the switch if it
## would overwrite one of them. Refused while another operation runs, since a
## submit may be switching branches itself.
func _change_branch(op_name: String, branch: String, action: Callable, callback: Callable) -> void:
	if _running_ops > 0:
		_fail_now(op_name, "Wait for the current operation to finish, then try again.", callback)
		return
	if Engine.is_editor_hint():
		EditorInterface.save_all_scenes()
	var changed := []  # an Array, so both lambdas share it
	_run_op("Switching to " + branch, op_name, func():
		if cli.is_merge_in_progress():
			return cli.result_fail("Finish or abort the merge before changing branches.")
		var before: String = cli.execute_git(PackedStringArray(["rev-parse", "HEAD"]), false).output
		var res: Dictionary = action.call()
		if res.success:
			changed.append_array(cli.get_changed_between(before + "..HEAD"))
		return res
	, func(ok, msg):
		if ok:
			_reload_from_disk(changed)
		if callback.is_valid():
			callback.call(ok, msg)
	, "Switched to " + branch)

## Show what a branch switch changed on disk, including in open scenes
func _reload_from_disk(changed: Array) -> void:
	_rescan_filesystem()
	if not Engine.is_editor_hint():
		return
	for scene in EditorInterface.get_open_scenes():
		if changed.has(cli.to_repo_path(scene)) and FileAccess.file_exists(scene):
			EditorInterface.reload_scene_from_path(scene)

# =========================================================================
# CHANGELISTS
# =========================================================================

const PENDING_PREFIX := "Committed, but "

## Redraw anything showing changelists, without waiting for a refresh
func _changelists_changed() -> void:
	snapshot_updated.emit(current_snapshot)

## Data files grouped by changelist id
func get_changelist_files() -> Dictionary:
	return changelists.group(current_snapshot.data_files)

func create_changelist(cl_name: String) -> String:
	var cl := changelists.create(cl_name)
	_changelists_changed()
	return cl.id

func rename_changelist(id: String, new_name: String) -> void:
	changelists.rename(id, new_name)
	_changelists_changed()

func delete_changelist(id: String) -> bool:
	var ok := changelists.remove(id)
	_changelists_changed()
	return ok

func move_to_changelist(paths: PackedStringArray, id: String) -> void:
	changelists.assign(_to_repo_paths(paths), id)
	_changelists_changed()

## Submit a changelist: commit its files, push, then release its locks.
##
## On a data branch (or with the bypass on), this happens on the current branch.
## On a code branch, the addon switches to the primary data branch for it:
##   1. stash every local change, so none can block the switch: the changelist's
##      files in one stash, everything else in another
##   2. switch to the data branch and fast-forward it
##   3. check that the edits are based on its version of each file, and put the
##      changelist's files back exactly as they were
##   4. commit, push, unlock
##   5. switch back and restore the other changes
## If a step fails, it stops and puts things back as far as it safely can.
## callback(success: bool, message: String)
func submit_changelist(id: String, message: String, callback: Callable = Callable()) -> void:
	var cl := changelists.get_changelist(id)
	var s := current_snapshot
	if cl == null:
		_fail_now("Submit", "That changelist no longer exists", callback)
		return
	if cl.is_shelved():
		_fail_now("Submit", "Unshelve '%s' before submitting it" % cl.name, callback)
		return
	message = message.strip_edges()
	if message.is_empty() and not cl.pending_push:
		_fail_now("Submit", "Describe the change first: the description is the commit message", callback)
		return

	var items: Array = get_changelist_files().get(id, [])
	var to_commit := PackedStringArray()
	var to_unlock := PackedStringArray()
	var hijacked := PackedStringArray()
	for item: GitTypes.FileStatusItem in items:
		if item.lock_state == GitTypes.LockState.HIJACKED:
			hijacked.append(item.path)
		if item.change_state != GitTypes.ChangeState.UNMODIFIED:
			to_commit.append(item.path)
		if item.lock_state == GitTypes.LockState.LOCKED_BY_ME:
			to_unlock.append(item.path)
	if not hijacked.is_empty():
		_fail_now("Submit", "Check out these files before submitting (they're changed without their lock):\n  " + "\n  ".join(hijacked), callback)
		return
	if to_commit.is_empty() and not cl.pending_push:
		_fail_now("Submit", "'%s' has no changes to submit" % cl.name, callback)
		return

	var direct := s.can_commit_data()
	if not direct and s.primary_data_branch.is_empty():
		_fail_now("Submit", "No data branch to submit to. Create %s, or list your data branches in .lfscheckout." % " or ".join(s.data_branches), callback)
		return

	var plan := {
		"direct": direct,
		"pending": cl.pending_push,
		"pending_branch": cl.pending_branch,
		"message": message,
		"to_commit": to_commit,
		"to_unlock": to_unlock,
		"original": s.branch_name,
		"target": s.branch_name if direct else s.primary_data_branch,
		"name": cl.name,
		"loaded": changelists.get_loaded(),
	}
	if Engine.is_editor_hint():
		EditorInterface.save_all_scenes()
	_run_op("Submitting " + cl.name, "Submit", func(): return _submit_work(plan), func(ok, msg):
		if ok:
			changelists.finish_submit(id, to_commit + to_unlock)
		elif (msg as String).begins_with(PENDING_PREFIX):
			changelists.set_pending_push(id, true, plan.target)
		_rescan_filesystem()
		if callback.is_valid():
			callback.call(ok, msg)
	)

## Runs on a worker thread
func _submit_work(plan: Dictionary) -> Dictionary:
	if plan.pending:
		# A previous submit committed but didn't finish pushing or unlocking
		_report_progress("Submitting %s: pushing" % plan.name)
		var retry := cli.push_branch(plan.pending_branch)
		if not retry.success:
			return cli.result_fail(PENDING_PREFIX + "the push failed again:\n" + retry.output)
		return _unlock_submitted(plan, "Pushed and released the locks")

	if plan.direct:
		_report_progress("Submitting %s: committing" % plan.name)
		var commit_res := cli.commit_paths(plan.message, plan.to_commit)
		if not commit_res.success:
			return commit_res
		_report_progress("Submitting %s: pushing" % plan.name)
		var push_res := cli.push_branch(plan.target)
		if not push_res.success:
			var failed := cli.result_fail(PENDING_PREFIX + "the push failed. Submit again to retry:\n" + push_res.output)
			failed.cleaned = plan.to_commit
			return failed
		return _unlock_submitted(plan, "Submitted '%s' to %s" % [plan.name, plan.target])

	# Code branch: submit from the data branch, then come back.
	# First set every change aside. Unstage the changelist's files, so that the stash
	# of the other changes doesn't include them.
	if cli.is_merge_in_progress():
		return cli.result_fail("Finish or abort the merge before submitting.")
	_report_progress("Submitting %s: setting your changes aside" % plan.name)
	var unstaged := cli.unstage_paths(plan.to_commit)
	if not unstaged.success:
		return unstaged
	# Read the status now: saving the open scenes may have changed files since the last refresh
	var status := cli.get_status()
	if not status.success:
		return cli.result_fail("Couldn't read git status")
	var others := PackedStringArray()
	for entry in status.entries:
		if not plan.to_commit.has(entry.path):
			others.append(entry.path)
	var others_sha := ""
	if not others.is_empty():
		var stash := cli.stash_paths("lfs-checkout: other changes while submitting " + plan.name, others)
		if not stash.success:
			return cli.result_fail("Couldn't set your other changes aside:\n" + stash.output)
		others_sha = stash.output

	var mine := cli.stash_paths("lfs-checkout: submitting " + plan.name, plan.to_commit)
	var mine_sha: String = mine.output if mine.success else ""
	if mine_sha.is_empty():
		var reason: String = "'%s' has no changes to submit" % plan.name if mine.success else "Couldn't set the changelist's files aside:\n" + mine.output
		return cli.result_fail(_return_from_submit(plan.original, others_sha, reason))

	var base_res := cli.get_blobs("HEAD", plan.to_commit)
	if not base_res.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, base_res.output, mine_sha))
	var base: Dictionary = base_res.blobs
	base.merge(plan.loaded, true)

	_report_progress("Submitting %s: switching to %s" % [plan.name, plan.target])
	var switched := cli.switch_branch(plan.target)
	if not switched.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, "Couldn't switch to %s:\n%s" % [plan.target, switched.output], mine_sha))

	if not cli.get_data_base_ref(true, plan.target).is_empty():
		var pulled := cli.pull_fast_forward()
		if not pulled.success:
			return cli.result_fail(_return_from_submit(plan.original, others_sha, "Couldn't update %s from the server:\n%s" % [plan.target, pulled.output], mine_sha))

	# Putting the files back replaces the data branch's versions, so never do it for
	# edits that started from another version: that would undo someone's work
	var latest := cli.get_blobs("HEAD", plan.to_commit)
	if not latest.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, latest.output, mine_sha))
	var outdated := PackedStringArray()
	for p: String in plan.to_commit:
		if latest.blobs.get(p, "") != base.get(p, "") or cli.is_inside_file(p):
			outdated.append(p)
	if not outdated.is_empty():
		return cli.result_fail(_return_from_submit(plan.original, others_sha,
			"Your edits to these files aren't based on the version on %s. Save a copy, revert them, release their locks, check them out again and reapply your edits:\n  %s" % [plan.target, "\n  ".join(outdated)], mine_sha))

	_report_progress("Submitting %s: committing" % plan.name)
	var files := cli.get_stash_files(mine_sha)
	var written := cli.write_stash_files(mine_sha, files) if files.success else cli.result_fail("Couldn't read the stash")
	if not written.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, "Couldn't put the changelist's files on %s:\n%s" % [plan.target, written.output], mine_sha, plan.to_commit))
	var committed := cli.commit_paths(plan.message, files.changed + files.added + files.deleted)
	if not committed.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, "Couldn't commit on %s:\n%s" % [plan.target, committed.output], mine_sha, plan.to_commit))
	cli.drop_stash(mine_sha)

	_report_progress("Submitting %s: pushing" % plan.name)
	var pushed := cli.push_branch(plan.target)
	if not pushed.success:
		return cli.result_fail(_return_from_submit(plan.original, others_sha, PENDING_PREFIX + "the push failed. Submit again to retry:\n" + pushed.output))

	var unlocked := _unlock_submitted(plan, "Submitted '%s' to %s" % [plan.name, plan.target])
	_report_progress("Submitting %s: switching back to %s" % [plan.name, plan.original])
	var msg := _return_from_submit(plan.original, others_sha, unlocked.output)
	var back_ok: bool = cli.get_current_branch() == plan.original and (others_sha.is_empty() or cli.find_stash(others_sha).is_empty())
	var result := cli.result_ok(msg) if unlocked.success and back_ok else cli.result_fail(msg)
	result.unlocked = unlocked.unlocked
	result.cleaned = plan.to_commit
	return result

## Switch back to the original branch and restore the stashed changes.
## mine_sha: the stash with the changelist's files, when they aren't committed
## written: the changelist's files that may have been put back on the data branch
## Returns message, plus what to do if a step failed.
func _return_from_submit(original: String, others_sha: String, message: String, mine_sha: String = "", written: PackedStringArray = []) -> String:
	var stashes := []  # [stash, what's in it]
	if not mine_sha.is_empty():
		stashes.append([mine_sha, "The changelist's files"])
	if not others_sha.is_empty():
		stashes.append([others_sha, "Your other changes"])

	if cli.get_current_branch() != original:
		# The stash has these, and they would block the switch
		var back := cli.reset_files(written) if not written.is_empty() else cli.result_ok()
		if back.success:
			back = cli.switch_branch(original)
		if not back.success:
			message += "\n\nYou're still on %s: switching back to %s failed:\n%s" % [cli.get_current_branch(), original, back.output]
			for stash in stashes:
				message += "\n%s are in the stash (%s). Once you're back on %s, run `git stash pop` to restore them." % [stash[1], stash[0].left(8), original]
			return message
	for stash in stashes:
		var popped := cli.pop_stash(stash[0])
		if not popped.success:
			message += "\n\n%s couldn't be restored and are still in the stash (%s):\n%s" % [stash[1], stash[0].left(8), popped.output]
	return message

## The last step of a submit: release the locks, and say what's now committed
func _unlock_submitted(plan: Dictionary, ok_message: String) -> Dictionary:
	_report_progress("Submitting %s: releasing locks" % plan.name)
	var res := cli.unlock_files(plan.to_unlock)
	var result := cli.result_ok(ok_message)
	if not res.success:
		result = cli.result_fail(ok_message + ", but some locks weren't released:\n  " + (res.output as String).replace("\n", "\n  "))
	result.unlocked = res.unlocked
	if not plan.pending:
		result.cleaned = plan.to_commit
	return result

## Shelve a changelist: stash its changed files. Locks are kept.
func shelve_changelist(id: String, callback: Callable = Callable()) -> void:
	var cl := changelists.get_changelist(id)
	if cl == null or cl.is_shelved():
		_fail_now("Shelve", "Nothing to shelve", callback)
		return
	var paths := PackedStringArray()
	var mine := {}
	for item: GitTypes.FileStatusItem in get_changelist_files().get(id, []):
		if item.change_state != GitTypes.ChangeState.UNMODIFIED:
			paths.append(item.path)
		var lock := get_lock(item.path)
		if lock != null and lock.is_mine:
			mine[item.path] = true
	if paths.is_empty():
		_fail_now("Shelve", "'%s' has no changes to shelve" % cl.name, callback)
		return
	if Engine.is_editor_hint():
		EditorInterface.save_all_scenes()
	var cl_name := cl.name
	var sha := [""]
	_run_op("Shelving " + cl_name, "Shelve", func():
		var res := cli.stash_paths("lfs-checkout: shelved " + cl_name, paths)
		if not res.success:
			return res
		if res.output.is_empty():
			return cli.result_fail("'%s' has no changes to shelve" % cl_name)
		sha[0] = res.output
		# The restored files: writable if you hold the lock, read-only otherwise
		for p in paths:
			if cli.is_path_lockable(p):
				cli.set_file_writable(p, mine.has(p))
		var done := cli.result_ok("Shelved '%s'" % cl_name)
		done.cleaned = paths
		return done
	, func(ok, msg):
		if ok:
			changelists.set_shelved(id, sha[0], paths)
		_rescan_filesystem()
		if callback.is_valid():
			callback.call(ok, msg)
	)

## Bring a shelved changelist's files back
func unshelve_changelist(id: String, callback: Callable = Callable()) -> void:
	var cl := changelists.get_changelist(id)
	if cl == null or not cl.is_shelved():
		_fail_now("Unshelve", "Nothing to unshelve", callback)
		return
	var cl_name := cl.name
	var sha := cl.shelved_sha
	_run_op("Unshelving " + cl_name, "Unshelve", func():
		var res := cli.pop_stash(sha)
		if res.success:
			return cli.result_ok("Unshelved '%s'" % cl_name)
		if cli.find_stash(sha).is_empty():
			# git drops the stash only once it's applied, so this applied with conflicts
			return cli.result_fail("Unshelved '%s' with conflicts. Resolve them, then check the files.\n%s" % [cl_name, res.output])
		return cli.result_fail("Couldn't unshelve '%s'. The shelved changes are kept.\n%s" % [cl_name, res.output])
	, func(ok, msg):
		if ok or cli.find_stash(sha).is_empty():
			changelists.set_shelved(id, "", PackedStringArray())
		_rescan_filesystem()
		if callback.is_valid():
			callback.call(ok, msg)
	)

func _rescan_filesystem() -> void:
	if Engine.is_editor_hint() and EditorInterface.get_resource_filesystem() != null:
		EditorInterface.get_resource_filesystem().scan()
