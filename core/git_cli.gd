@tool
extends RefCounted

## Thin wrapper around the git and git-lfs command line tools.
##
## Path conventions:
## - "repo path": relative to the repository root, forward slashes (what git prints)
## - "res path": res://..., only for files inside the Godot project
## The Godot project may live in a subfolder of the repository.
##
## Output is parsed line by line. Paths git quotes (control characters, double
## quotes, backslashes) go through unquote().

const GitTypes = preload("git_types.gd")

const BATCH_SIZE := 200

var project_dir: String = ""    ## Absolute, no trailing slash
var repo_root: String = ""      ## Absolute, no trailing slash; empty if not a repo
var _lfs_found := false
var project_prefix: String = "" ## Project folder relative to repo root, "" or ending with "/"

func _init(base_dir: String = ""):
	if base_dir.is_empty():
		base_dir = ProjectSettings.globalize_path("res://")
	project_dir = _normalize(base_dir)
	_detect_repo()

func _normalize(path: String) -> String:
	return path.replace("\\", "/").trim_suffix("/")

func _detect_repo() -> void:
	var res := _run(PackedStringArray(["-C", project_dir, "rev-parse", "--show-toplevel"]), false)
	if not res.success or res.output.is_empty():
		repo_root = ""
		project_prefix = ""
		return
	repo_root = _normalize(res.output)
	if project_dir.to_lower() == repo_root.to_lower():
		project_prefix = ""
	else:
		project_prefix = project_dir.substr(repo_root.length() + 1) + "/"

func is_repo() -> bool:
	return not repo_root.is_empty()

## Convert a res://, absolute, or repo-relative path to a repo path
func to_repo_path(path: String) -> String:
	var clean := path.replace("\\", "/")
	if clean.begins_with("res://"):
		return project_prefix + clean.trim_prefix("res://")
	if not repo_root.is_empty() and clean.to_lower().begins_with(repo_root.to_lower() + "/"):
		return clean.substr(repo_root.length() + 1)
	return clean

## Convert a repo path to a res:// path, or "" if it's outside the project
func to_res_path(repo_path: String) -> String:
	if not repo_path.begins_with(project_prefix):
		return ""
	return "res://" + repo_path.substr(project_prefix.length())

## Convert any supported path to an absolute path
func to_abs_path(path: String) -> String:
	var base := repo_root if not repo_root.is_empty() else project_dir
	return base + "/" + to_repo_path(path)

## Run git with the given arguments in the repository.
## merge_stderr: include stderr in the output (for user-facing messages).
## Leave it off when parsing output, so warnings don't corrupt it.
func execute_git(args: PackedStringArray, merge_stderr: bool = true) -> Dictionary:
	var full := PackedStringArray(["-C", repo_root if not repo_root.is_empty() else project_dir, "-c", "core.quotepath=false"])
	full.append_array(args)
	return _run(full, merge_stderr)

## Uses execute_with_pipe rather than OS.execute: on Windows, OS.execute decodes
## output with the system code page, which garbles git's UTF-8 (non-ASCII paths,
## author names). Reading the raw bytes lets us decode UTF-8 ourselves.
func _run(args: PackedStringArray, merge_stderr: bool) -> Dictionary:
	var proc := OS.execute_with_pipe("git", args, false)
	if proc.is_empty():
		return result_fail("Couldn't run git. Is it installed and on your PATH?")
	var stdio: FileAccess = proc.stdio
	var stderr: FileAccess = proc.stderr
	var pid: int = proc.pid
	var out_bytes := PackedByteArray()
	var err_bytes := PackedByteArray()

	# Read both pipes as we go, so a full stderr pipe can't block git.
	while true:
		var got_out := _drain(stdio, out_bytes)
		var got_err := _drain(stderr, err_bytes)
		if not got_out and not got_err:
			if not OS.is_process_running(pid):
				break
			OS.delay_msec(2)
	while _drain(stdio, out_bytes) or _drain(stderr, err_bytes):
		pass
	stdio.close()
	stderr.close()

	var exit_code := OS.get_process_exit_code(pid)
	var out_str := out_bytes.get_string_from_utf8().replace("\r\n", "\n")
	var err_str := err_bytes.get_string_from_utf8().replace("\r\n", "\n")
	var raw := out_str + err_str if merge_stderr else out_str
	return {
		"exit_code": exit_code,
		"output": raw.strip_edges(),
		"raw": raw,
		"stderr": err_str.strip_edges(),
		"success": exit_code == 0
	}

## Append whatever the pipe has right now. Returns true if anything was read.
func _drain(pipe: FileAccess, into: PackedByteArray) -> bool:
	var chunk := pipe.get_buffer(65536)
	if chunk.is_empty():
		return false
	into.append_array(chunk)
	return true

func result_ok(message: String = "") -> Dictionary:
	return {"exit_code": 0, "output": message, "raw": message, "stderr": "", "success": true}

func result_fail(message: String) -> Dictionary:
	return {"exit_code": 1, "output": message, "raw": message, "stderr": message, "success": false}

## The config values a refresh needs, in one git run: {name, email, bypass, filter_ok}
func get_config_state() -> Dictionary:
	var state := {"name": "", "email": "", "bypass": OS.get_environment(BYPASS_ENV) == "1", "filter_ok": false}
	var res := execute_git(PackedStringArray(["config", "--get-regexp", "^(user\\.(name|email)|filter\\.lfs\\.(process|smudge)|lfs-checkout\\.bypass)$"]), false)
	var bypass := false
	# "<key> <value>", keys in lower case. The last value of a key wins.
	for line: String in (res.raw as String).split("\n", false):
		var key := line.get_slice(" ", 0)
		var value := line.substr(key.length() + 1).strip_edges()
		match key:
			"user.name": state.name = value
			"user.email": state.email = value
			BYPASS_CONFIG: bypass = value.to_lower() in ["true", "yes", "on", "1"]
			_: state.filter_ok = state.filter_ok or not value.is_empty()
	state.bypass = state.bypass or bypass
	return state

## Undo git's C-style quoting of unusual paths, e.g. "a\"b" or "tab\there" or octal bytes.
## With core.quotepath=false, non-ASCII stays unquoted and only control characters,
## double quotes and backslashes cause quoting.
static func unquote(path: String) -> String:
	if path.length() < 2 or not path.begins_with("\"") or not path.ends_with("\""):
		return path
	var body := path.substr(1, path.length() - 2)
	var bytes := PackedByteArray()
	var i := 0
	while i < body.length():
		var c := body[i]
		if c != "\\" or i + 1 >= body.length():
			bytes.append_array(c.to_utf8_buffer())
			i += 1
			continue
		var n := body[i + 1]
		if n >= "0" and n <= "7" and i + 3 < body.length() + 1:
			var v := 0
			for d in body.substr(i + 1, 3):
				v = v * 8 + d.to_int()
			bytes.append(v & 0xff)
			i += 4
			continue
		match n:
			"n": bytes.append(0x0a)
			"t": bytes.append(0x09)
			"r": bytes.append(0x0d)
			"a": bytes.append(0x07)
			"b": bytes.append(0x08)
			"f": bytes.append(0x0c)
			"v": bytes.append(0x0b)
			_: bytes.append_array(n.to_utf8_buffer())
		i += 2
	return bytes.get_string_from_utf8()

# =========================================================================
# STATUS
# =========================================================================

## Parsed `git status --porcelain=v2 --branch`.
## Returns {success, branch: {head, upstream, ahead, behind}, entries: [{path, orig_path, index, work, submodule_dirty_only}]}
## Never takes the index lock, so a refresh can't make another git command fail.
## index/work codes use v1 letters: " " unchanged, M, A, D, R, C, U, ? untracked.
func get_status() -> Dictionary:
	var result := {"success": false, "branch": {"head": "", "upstream": "", "ahead": 0, "behind": 0}, "entries": []}
	var res := execute_git(PackedStringArray(["--no-optional-locks", "status", "--porcelain=v2", "--branch", "--untracked-files=all"]), false)
	if not res.success:
		return result
	result.success = true

	for rec in res.raw.split("\n", false):
		if rec.begins_with("# "):
			var parts: PackedStringArray = rec.split(" ", false)
			if parts.size() < 3:
				continue
			match parts[1]:
				"branch.head":
					result.branch.head = "" if parts[2] == "(detached)" else parts[2]
				"branch.upstream":
					result.branch.upstream = parts[2]
				"branch.ab":
					result.branch.ahead = parts[2].trim_prefix("+").to_int()
					if parts.size() > 3:
						result.branch.behind = parts[3].trim_prefix("-").to_int()
			continue

		match rec.substr(0, 1):
			"1":
				# 1 XY sub mH mI mW hH hI path
				var f: PackedStringArray = rec.split(" ", true, 8)
				if f.size() == 9:
					result.entries.append(_entry(unquote(f[8]), "", f[1], f[2]))
			"2":
				# 2 XY sub mH mI mW hH hI Xscore path<TAB>origPath
				var f: PackedStringArray = rec.split(" ", true, 9)
				if f.size() == 10:
					var paths: PackedStringArray = f[9].split("\t")
					var orig := unquote(paths[1]) if paths.size() > 1 else ""
					result.entries.append(_entry(unquote(paths[0]), orig, f[1], f[2]))
			"u":
				# u XY sub m1 m2 m3 mW h1 h2 h3 path
				var f: PackedStringArray = rec.split(" ", true, 10)
				if f.size() == 11:
					result.entries.append({"path": unquote(f[10]), "orig_path": "", "index": "U", "work": "U"})
			"?":
				result.entries.append({"path": unquote(rec.substr(2)), "orig_path": "", "index": "?", "work": "?"})
	return result

func _entry(path: String, orig_path: String, xy: String, sub: String = "N...") -> Dictionary:
	var x := xy.substr(0, 1)
	var y := xy.substr(1, 1)
	return {
		"path": path,
		"orig_path": orig_path,
		"index": " " if x == "." else x,
		"work": " " if y == "." else y,
		# Submodule changed inside, but still at the same commit
		"submodule_dirty_only": sub.begins_with("S."),
	}

# =========================================================================
# LFS LOCKS
# =========================================================================

## Query LFS locks. Returns {success, error, locks: Array[LockRecord]}.
## Uses --verify so the server says which locks are ours. Falls back to comparing
## the owner with git user.name/email when the server doesn't support verify.
## check_empty: with --json, Git LFS reports no locks when it can't reach the server.
## Ask again without it when there are none, to tell the two apart.
func get_lfs_locks(user_name: String, user_email: String, check_empty: bool = true) -> Dictionary:
	var locks: Array[GitTypes.LockRecord] = []
	var result := {"success": false, "error": "", "locks": locks}

	var res := execute_git(PackedStringArray(["lfs", "locks", "--verify", "--json"]), false)
	var data = JSON.parse_string(res.output) if res.success else null
	if data is Dictionary:
		for item in data.get("ours", []):
			locks.append(_lock_from_json(item, true))
		for item in data.get("theirs", []):
			locks.append(_lock_from_json(item, false))
		if locks.is_empty() and check_empty:
			res = execute_git(PackedStringArray(["lfs", "locks", "--verify"]), false)
			if not res.success:
				result.error = res.stderr
				return result
		result.success = true
		return result

	res = execute_git(PackedStringArray(["lfs", "locks", "--json"]), false)
	data = JSON.parse_string(res.output) if res.success else null
	if data is Array:
		for item in data:
			var rec := _lock_from_json(item, false)
			rec.is_mine = not rec.owner.is_empty() and (rec.owner == user_name or rec.owner == user_email)
			locks.append(rec)
		result.success = true
		return result

	result.error = res.stderr if not res.stderr.is_empty() else "git lfs locks failed"
	return result

func _lock_from_json(item, is_mine: bool) -> GitTypes.LockRecord:
	var rec := GitTypes.LockRecord.new()
	if not item is Dictionary:
		return rec
	rec.id = str(item.get("id", ""))
	rec.path = str(item.get("path", "")).replace("\\", "/")
	var owner_data = item.get("owner", {})
	if owner_data is Dictionary:
		rec.owner = str(owner_data.get("name", ""))
	elif owner_data is String:
		rec.owner = owner_data
	rec.locked_at = str(item.get("locked_at", ""))
	rec.is_mine = is_mine
	return rec

## Which repo paths are lockable in .gitattributes. Returns repo path -> bool.
func check_lockable_attributes(repo_paths: PackedStringArray) -> Dictionary:
	var result: Dictionary = {}
	for i in range(0, repo_paths.size(), BATCH_SIZE):
		var args := PackedStringArray(["check-attr", "lockable", "--"])
		args.append_array(repo_paths.slice(i, mini(i + BATCH_SIZE, repo_paths.size())))
		var res := execute_git(args, false)
		if not res.success:
			continue
		# "<path>: lockable: <value>", path quoted if unusual
		for line in res.raw.split("\n", false):
			var parts: PackedStringArray = line.rsplit(": ", true, 2)
			if parts.size() == 3:
				var value: String = parts[2].strip_edges()
				result[unquote(parts[0]).replace("\\", "/")] = value == "set" or value == "true"
	return result

func is_path_lockable(path: String) -> bool:
	var repo_path := to_repo_path(path)
	return check_lockable_attributes(PackedStringArray([repo_path])).get(repo_path, false)

# =========================================================================
# DATA WORKFLOW
# =========================================================================
# Data files (lockable, plus their Godot .import files) are only committed on
# data branches, listed in .lfscheckout at the repo root:
#   [lfs-checkout]
#       dataBranch = main
#       dataBranch = release/*
# The pre-commit hook in hooks/pre-commit.sh enforces the same rule for every
# commit, whatever tool makes it.

const DATA_CONFIG_FILE := ".lfscheckout"
const DEFAULT_DATA_BRANCHES := ["main", "master"]
const BYPASS_ENV := "LFS_CHECKOUT_BYPASS"
const BYPASS_CONFIG := "lfs-checkout.bypass"
const HOOK_MARKER := "# Installed by LFS Checkout"

## The settings in .lfscheckout, as {branches, allow_lock_on_code_branches}:
## - branches: patterns where data can be committed. Defaults to main and master.
## - allow_lock_on_code_branches: files can be checked out on code branches (they
##   still can't be committed there). Off by default.
func get_data_config() -> Dictionary:
	var patterns := PackedStringArray()
	var allow := false
	var path := repo_root + "/" + DATA_CONFIG_FILE
	if FileAccess.file_exists(path):
		var res := execute_git(PackedStringArray(["config", "-f", path, "--get-regexp", "^lfs-checkout\\."]), false)
		for line: String in (res.raw as String).split("\n", false):
			var key := line.get_slice(" ", 0)
			var value := line.substr(key.length() + 1).strip_edges()
			if key == "lfs-checkout.databranch" and not value.is_empty():
				patterns.append(value)
			elif key == "lfs-checkout.allowlockoncodebranches":
				allow = value.to_lower() in ["true", "yes", "on", "1"]
	if patterns.is_empty():
		patterns.append_array(DEFAULT_DATA_BRANCHES)
	return {"branches": patterns, "allow_lock_on_code_branches": allow}

static func branch_matches(branch: String, patterns: PackedStringArray) -> bool:
	if branch.is_empty():
		return false
	for p in patterns:
		if branch.match(p):
			return true
	return false

## Current branch, or "" when HEAD is detached
func get_current_branch() -> String:
	var res := execute_git(PackedStringArray(["symbolic-ref", "--short", "-q", "HEAD"]), false)
	return res.output if res.success else ""

func is_merge_in_progress() -> bool:
	return execute_git(PackedStringArray(["rev-parse", "-q", "--verify", "MERGE_HEAD"]), false).success

## Emergency bypass: the repo-local git config, or the environment variable
func is_bypass_enabled() -> bool:
	if OS.get_environment(BYPASS_ENV) == "1":
		return true
	return execute_git(PackedStringArray(["config", "--bool", BYPASS_CONFIG]), false).output == "true"

func set_bypass(enabled: bool) -> Dictionary:
	if enabled:
		return execute_git(PackedStringArray(["config", "--local", BYPASS_CONFIG, "true"]))
	var res := execute_git(PackedStringArray(["config", "--local", "--unset", BYPASS_CONFIG]))
	# Exit code 5 means it wasn't set
	return result_ok() if res.exit_code == 5 else res

## Whether a repo path counts as data: lockable, or the .import file of a lockable file
static func is_data_path(repo_path: String, lockable: Dictionary) -> bool:
	if lockable.get(repo_path, false):
		return true
	return repo_path.ends_with(".import") and lockable.get(repo_path.trim_suffix(".import"), false)

## Staged data files, as {success, output, paths}. A rename counts both paths.
func get_staged_data_paths() -> Dictionary:
	var status := get_status()
	if not status.success:
		return result_fail("Couldn't read git status")
	var staged := PackedStringArray()
	var to_check := PackedStringArray()
	for entry in status.entries:
		if entry.index == " " or entry.index == "?":
			continue
		for path: String in [entry.path, entry.orig_path]:
			if not path.is_empty():
				staged.append(path)
				to_check.append(path)
				if path.ends_with(".import"):
					to_check.append(path.trim_suffix(".import"))
	var lockable := check_lockable_attributes(to_check)
	var data := PackedStringArray()
	for path in staged:
		if is_data_path(path, lockable):
			data.append(path)
	var res := result_ok()
	res.paths = data
	return res

func _ref_exists(ref: String) -> bool:
	return execute_git(PackedStringArray(["rev-parse", "-q", "--verify", ref + "^{commit}"]), false).success

## The data branch that code-branch work is submitted to: the first data branch
## (without wildcards) that exists locally or on a remote. "" if none.
## refs: full ref names, from get_branches()
static func get_primary_data_branch(patterns: PackedStringArray, refs: PackedStringArray) -> String:
	for p in patterns:
		if p.contains("*") or p.contains("?") or p.contains("["):
			continue
		if refs.has("refs/heads/" + p) or refs.has("refs/remotes/origin/" + p):
			return p
	return ""

## What data edits are compared with: the upstream of a data branch, or, on a
## code branch, the primary data branch on the server. "" when there's nothing to compare with.
func get_data_base_ref(on_data_branch: bool, primary: String) -> String:
	if on_data_branch:
		return "@{upstream}" if _ref_exists("@{upstream}") else ""
	if primary.is_empty():
		return ""
	var upstream := execute_git(PackedStringArray(["rev-parse", "--abbrev-ref", primary + "@{upstream}"]), false)
	if upstream.success and not upstream.output.is_empty():
		return upstream.output
	if _ref_exists("refs/remotes/origin/" + primary):
		return "origin/" + primary
	return primary if _ref_exists("refs/heads/" + primary) else ""

## Which files aren't based on the latest version in base_ref. Fetches first.
## Returns path -> "stale_clean" (newer version available, no local edits) or
## "stale_modified" (newer version available, and loading it with restore_from would
## lose local edits, to the file or its .import file).
## Up-to-date files aren't listed.
func get_stale_files(repo_paths: PackedStringArray, base_ref: String) -> Dictionary:
	var stale := {}
	if base_ref.is_empty():
		return stale
	# With submodule.recurse on, a plain fetch also contacts every submodule's server
	execute_git(PackedStringArray(["fetch", "-q", "--no-recurse-submodules"]), false)
	# HEAD...ref: only changes made on the base side since the merge base
	var newer := get_changed_between("HEAD..." + base_ref)
	for p in repo_paths:
		if newer.has(p):
			var modified := _would_lose_edits(base_ref, p) or _would_lose_edits(base_ref, p + ".import")
			stale[p] = "stale_modified" if modified else "stale_clean"
	return stale

## Whether replacing a file with base_ref's version would lose local changes
func _would_lose_edits(base_ref: String, path: String) -> bool:
	var changed: bool = not execute_git(PackedStringArray(["--literal-pathspecs", "diff", "--quiet", "HEAD", "--", path]), false).success
	if not changed and FileAccess.file_exists(to_abs_path(path)):
		# The diff skips files git doesn't track
		changed = not execute_git(PackedStringArray(["--literal-pathspecs", "ls-files", "--error-unmatch", "--", path]), false).success
	if not changed:
		return false
	# restore_from leaves an .import file alone when base_ref doesn't have it
	if path.ends_with(".import") and not execute_git(PackedStringArray(["cat-file", "-e", base_ref + ":" + path]), false).success:
		return false
	# It may already be that version, loaded by a checkout that then couldn't lock it
	return not _files_match(base_ref, PackedStringArray([path]))

## Put base_ref's version of a file (and its .import file) in the working tree
func restore_from(base_ref: String, path: String) -> Dictionary:
	var repo_path := to_repo_path(path)
	var res := execute_git(PackedStringArray(["restore", "--source=" + base_ref, "--worktree", "--", repo_path]))
	if res.success and execute_git(PackedStringArray(["cat-file", "-e", base_ref + ":" + repo_path + ".import"]), false).success:
		execute_git(PackedStringArray(["restore", "--source=" + base_ref, "--worktree", "--", repo_path + ".import"]))
	return res

## True when commits touching the file haven't been pushed to any remote
func has_unpushed_commits(path: String) -> bool:
	var res := execute_git(PackedStringArray(["log", "--format=%H", "-n", "1", "HEAD", "--not", "--remotes", "--", to_repo_path(path)]), false)
	return res.success and not res.output.is_empty()

func _hooks_dir() -> String:
	return get_git_paths(PackedStringArray(["hooks"]))[0]

## Absolute paths of files in the git folder, "" for each if git fails
func get_git_paths(names: PackedStringArray) -> PackedStringArray:
	var args := PackedStringArray(["rev-parse"])
	for n in names:
		args.append_array(["--git-path", n])
	var res := execute_git(args, false)
	var lines: PackedStringArray = (res.output as String).split("\n")
	var paths := PackedStringArray()
	for i in names.size():
		var path := lines[i].replace("\\", "/") if res.success and i < lines.size() else ""
		paths.append(path if path.is_empty() or path.is_absolute_path() else repo_root + "/" + path)
	return paths

## The pre-commit hook the addon installs. It runs the addon's hook script,
## so updating the addon updates the check.
func _hook_stub(addon_repo_dir: String) -> String:
	return "\n".join([
		"#!/bin/sh",
		HOOK_MARKER + " (Godot addon). The addon rewrites this file; local edits are lost.",
		"hook=\"$(git rev-parse --show-toplevel)/%s/hooks/pre-commit.sh\"" % addon_repo_dir,
		"if [ -f \"$hook\" ]; then",
		"\ttr -d '\\r' < \"$hook\" | sh -s -- \"$@\"",
		"\texit $?",
		"fi",
		"echo \"LFS Checkout: $hook not found, skipping the data branch check.\" >&2",
		"exit 0",
		"",
	])

## "installed", "outdated", "missing", or "foreign" (a hook the addon didn't install)
## hooks_dir: the hooks folder, if you already have it
func get_hook_state(addon_repo_dir: String, hooks_dir: String = "") -> String:
	var dir := hooks_dir if not hooks_dir.is_empty() else _hooks_dir()
	if dir.is_empty():
		return "missing"
	var path := dir + "/pre-commit"
	if not FileAccess.file_exists(path):
		return "missing"
	var content := FileAccess.get_file_as_string(path)
	if not content.contains(HOOK_MARKER):
		return "foreign"
	return "installed" if content == _hook_stub(addon_repo_dir) else "outdated"

## Install or update the pre-commit hook. Never replaces a hook the addon didn't install.
func install_hook(addon_repo_dir: String) -> Dictionary:
	var state := get_hook_state(addon_repo_dir)
	if state == "installed":
		return result_ok("Hook already installed")
	if state == "foreign":
		return result_fail("A pre-commit hook already exists in %s. Add this line to it to run the data branch check:\n  sh \"$(git rev-parse --show-toplevel)/%s/hooks/pre-commit.sh\" || exit 1" % [_hooks_dir(), addon_repo_dir])
	var dir := _hooks_dir()
	if dir.is_empty():
		return result_fail("Couldn't find the git hooks folder")
	DirAccess.make_dir_recursive_absolute(dir)
	var path := dir + "/pre-commit"
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return result_fail("Couldn't write %s: %s" % [path, error_string(FileAccess.get_open_error())])
	file.store_string(_hook_stub(addon_repo_dir))
	file.close()
	if OS.get_name() != "Windows":
		FileAccess.set_unix_permissions(path, 0x1ED)  # 0755
	return result_ok("Installed the pre-commit hook")

# =========================================================================
# GIT LFS SETUP: the filter and the hooks LFS needs in this clone
# =========================================================================

## Without pre-push, pushes send pointer files without the LFS objects.
## Without post-checkout/post-commit/post-merge, lockable files aren't made read-only.
const LFS_HOOKS: PackedStringArray = ["pre-push", "post-checkout", "post-commit", "post-merge"]

## What's missing from the Git LFS setup of this clone:
## - lfs_found: git-lfs is installed
## - filter_ok: the LFS filter is configured (any config level)
## - missing_hooks: LFS hooks that don't exist
## - foreign_hooks: hooks that exist but don't run git lfs (never overwritten)
func get_lfs_setup() -> Dictionary:
	return build_lfs_setup(get_config_state().filter_ok, _hooks_dir())

## The same, from a filter state and hooks folder you already have
func build_lfs_setup(filter_ok: bool, dir: String) -> Dictionary:
	# Once found, Git LFS isn't looked for again: it doesn't go away while the editor runs
	if not _lfs_found:
		_lfs_found = _run(PackedStringArray(["lfs", "version"]), false).success
	var setup := {
		"lfs_found": _lfs_found,
		"filter_ok": filter_ok,
		"missing_hooks": PackedStringArray(),
		"foreign_hooks": PackedStringArray(),
	}
	for hook in LFS_HOOKS:
		var path := dir + "/" + hook
		if dir.is_empty() or not FileAccess.file_exists(path):
			setup.missing_hooks.append(hook)
		elif not _is_lfs_hook(FileAccess.get_file_as_string(path), hook):
			setup.foreign_hooks.append(hook)
	return setup

static func _is_lfs_hook(content: String, hook: String) -> bool:
	return content.contains("git lfs " + hook) or content.contains("git-lfs " + hook)

static func lfs_setup_ok(setup: Dictionary) -> bool:
	return setup.lfs_found and setup.filter_ok and setup.missing_hooks.is_empty() and setup.foreign_hooks.is_empty()

## Whether install_lfs() can fix something
static func lfs_setup_fixable(setup: Dictionary) -> bool:
	return setup.lfs_found and (not setup.filter_ok or not setup.missing_hooks.is_empty())

## Configure the LFS filter if it's missing, and add the missing LFS hooks.
## Never replaces an existing hook: `git lfs update` stops at the first hook it
## didn't write and installs none of the others, so LFS writes its hooks to a
## temporary folder and only the missing ones are copied over.
func install_lfs() -> Dictionary:
	var setup := get_lfs_setup()
	if not setup.lfs_found:
		return result_fail("Git LFS isn't installed. Install it from https://git-lfs.com, then restart the editor.")
	var done := PackedStringArray()

	if not setup.filter_ok:
		var res := execute_git(PackedStringArray(["lfs", "install", "--local", "--skip-repo"]))
		if not res.success:
			return result_fail("Couldn't configure the Git LFS filter: " + res.output)
		done.append("Configured the Git LFS filter")

	if not setup.missing_hooks.is_empty():
		var res := _copy_lfs_hooks(setup.missing_hooks)
		if not res.success:
			return res
		done.append("Installed the Git LFS hooks: " + ", ".join(setup.missing_hooks))

	var message := "Git LFS setup already complete" if done.is_empty() else ". ".join(done)
	if not setup.foreign_hooks.is_empty():
		return result_fail(message + "\n" + foreign_lfs_hooks_message(setup.foreign_hooks))
	return result_ok(message)

func _copy_lfs_hooks(hooks: PackedStringArray) -> Dictionary:
	var dir := _hooks_dir()
	var state_dir := get_state_dir()
	if dir.is_empty() or state_dir.is_empty():
		return result_fail("Couldn't find the git hooks folder")
	var tmp := state_dir + "/lfs-hooks-tmp"
	_remove_dir(tmp)
	var res := execute_git(PackedStringArray(["-c", "core.hooksPath=" + tmp, "lfs", "update"]))
	if not res.success:
		_remove_dir(tmp)
		return result_fail("Couldn't generate the Git LFS hooks: " + res.output)
	DirAccess.make_dir_recursive_absolute(dir)
	var err := OK
	for hook in hooks:
		var dest := dir + "/" + hook
		if FileAccess.file_exists(dest):
			continue  # Appeared in the meantime; leave it alone
		err = DirAccess.copy_absolute(tmp + "/" + hook, dest)
		if err != OK:
			break
		if OS.get_name() != "Windows":
			FileAccess.set_unix_permissions(dest, 0x1ED)  # 0755
	_remove_dir(tmp)
	if err != OK:
		return result_fail("Couldn't write the Git LFS hooks to %s: %s" % [dir, error_string(err)])
	return result_ok()

static func _remove_dir(path: String) -> void:
	var dir := DirAccess.open(path)
	if dir == null:
		return
	for f in dir.get_files():
		dir.remove(f)
	DirAccess.remove_absolute(path)

func foreign_lfs_hooks_message(hooks: PackedStringArray) -> String:
	return "These hooks exist but don't run Git LFS: %s (in %s). Run `git lfs update --manual` to see the lines to add to them." % [", ".join(hooks), _hooks_dir()]

## The LFS endpoint of each remote, from `git lfs env`. Read from LFS rather than
## built from the remote URLs: SSH remotes, lfs.url and remote.<name>.lfsurl all change it.
func get_lfs_endpoints() -> PackedStringArray:
	var endpoints := PackedStringArray()
	var res := execute_git(PackedStringArray(["lfs", "env"]), false)
	if not res.success:
		return endpoints
	for line: String in res.output.split("\n"):
		# "Endpoint=<url> (auth=...)" for the default remote, "Endpoint (<remote>)=<url> (auth=...)" for others
		var url := ""
		if line.begins_with("Endpoint="):
			url = line.substr("Endpoint=".length())
		elif line.begins_with("Endpoint ("):
			var eq := line.find(")=")
			if eq < 0:
				continue
			url = line.substr(eq + 2)
		else:
			continue
		var auth := url.rfind(" (auth=")
		if auth >= 0:
			url = url.left(auth)
		url = url.strip_edges()
		if url.contains("://") and not url in endpoints:
			endpoints.append(url)
	return endpoints

## Set lfs.<endpoint>.locksverify to true in the local config for each endpoint
## where it's unset at every level, so a push fails when its locks can't be
## verified instead of warning and pushing anyway. Never overrides an explicit value.
## The output lists the endpoints that were changed, or is empty if none were.
func ensure_locksverify() -> Dictionary:
	var changed := PackedStringArray()
	var errors := PackedStringArray()
	for endpoint in get_lfs_endpoints():
		# Same URL matching as Git LFS, so a value set for a shorter URL counts. Exit code 1: unset.
		var current := execute_git(PackedStringArray(["config", "--get-urlmatch", "lfs.locksverify", endpoint]), false)
		if current.exit_code != 1:
			continue
		var res := execute_git(PackedStringArray(["config", "--local", "lfs.%s.locksverify" % endpoint, "true"]))
		if res.success:
			changed.append(endpoint)
		else:
			errors.append("%s: %s" % [endpoint, res.output])
	if not errors.is_empty():
		return result_fail("Couldn't set lfs.<endpoint>.locksverify:\n  " + "\n  ".join(errors))
	if changed.is_empty():
		return result_ok()
	return result_ok("Set locksverify to true, so pushes fail when their LFS locks can't be verified: " + ", ".join(changed))

## Stop Git LFS from trying the pure SSH protocol on servers that refuse it.
##
## For an SSH remote, Git LFS first tries to do everything over SSH, then falls back
## to SSH for signing in and HTTPS for the rest. Where the server refuses the first,
## that costs a wasted connection on every command. This sets
## lfs.<ssh url>.sshtransfer to never in the local config, but only once the server
## has refused pure SSH and answered over HTTPS. Never overrides an explicit value.
## The output lists the remotes that were changed, or is empty if none were.
func ensure_ssh_transfer() -> Dictionary:
	var changed := PackedStringArray()
	for remote: String in (execute_git(PackedStringArray(["remote"]), false).output as String).split("\n", false):
		var url := to_ssh_url(execute_git(PackedStringArray(["remote", "get-url", remote]), false).output)
		# Same URL matching as Git LFS. Exit code 1: unset at every level.
		if url.is_empty() or execute_git(PackedStringArray(["config", "--get-urlmatch", "lfs.sshtransfer", url]), false).exit_code != 1:
			continue
		# Only the trace tells which protocol was used. An alias runs in a shell, so the
		# variable is set for this one command and not for the whole editor.
		var probe := execute_git(PackedStringArray(["-c",
			"alias.lfs-checkout-probe=!GIT_TRACE=1 git lfs locks --json --limit=1 --remote='%s' 2>&1" % remote.replace("'", "'\\''"),
			"lfs-checkout-probe"]))
		var refused: int = probe.output.find("pure SSH protocol connection failed")
		if refused < 0 or probe.output.find("HTTP: 200", refused) < 0:
			continue
		var res := execute_git(PackedStringArray(["config", "--local", "lfs.%s.sshtransfer" % url, "never"]))
		if not res.success:
			return result_fail("Couldn't set lfs.<url>.sshtransfer: " + res.output)
		changed.append(url)
	if changed.is_empty():
		return result_ok()
	return result_ok("The server doesn't support Git LFS over pure SSH, so Git LFS won't try it first anymore (set sshtransfer to never): " + ", ".join(changed))

## A remote URL as ssh://, the way Git LFS matches it in config, or "" if it doesn't use SSH
static func to_ssh_url(url: String) -> String:
	for scheme: String in ["ssh://", "git+ssh://", "ssh+git://"]:
		if url.begins_with(scheme):
			return "ssh://" + url.trim_prefix(scheme)
	# user@host:path. A single letter before the colon is a Windows drive.
	var colon := url.find(":")
	if colon < 2 or url.contains("://") or url.left(colon).contains("/") or url.left(colon).contains("\\"):
		return ""
	return "ssh://%s/%s" % [url.left(colon), url.substr(colon + 1).trim_prefix("/")]

# =========================================================================
# CHANGELISTS: commits, stashes and branch switches limited to a set of files
# =========================================================================

## Folder for the addon's local state (changelists), inside .git so it's never committed
func get_state_dir() -> String:
	return get_git_paths(PackedStringArray(["lfs-checkout"]))[0]

## Write paths to a NUL-separated pathspec file, so any number of paths with any
## characters can be passed with --pathspec-from-file --pathspec-file-nul
func _write_pathspec(paths: PackedStringArray) -> String:
	var dir := get_state_dir()
	DirAccess.make_dir_recursive_absolute(dir)
	var file_path := dir + "/pathspec"
	var f := FileAccess.open(file_path, FileAccess.WRITE)
	for p in paths:
		f.store_buffer(to_repo_path(p).to_utf8_buffer())
		f.store_8(0)
	f.close()
	return file_path

func _with_pathspec(args: PackedStringArray, paths: PackedStringArray) -> PackedStringArray:
	var full := args.duplicate()
	full.append_array(["--pathspec-from-file=" + _write_pathspec(paths), "--pathspec-file-nul"])
	return full

## Commit exactly these paths (new, changed or deleted), leaving anything else
## that's staged out of the commit
func commit_paths(message: String, paths: PackedStringArray) -> Dictionary:
	if paths.is_empty():
		return result_fail("Nothing to commit")
	var add := execute_git(_with_pathspec(PackedStringArray(["add", "-A"]), paths))
	if not add.success:
		return add
	return execute_git(_with_pathspec(PackedStringArray(["commit", "-m", message, "--only"]), paths))

## Stash exactly these paths, including new files. Returns the stash commit in "output",
## or "" when there was nothing to stash (like changes inside a submodule).
func stash_paths(message: String, paths: PackedStringArray) -> Dictionary:
	if paths.is_empty():
		return result_fail("Nothing to shelve")
	var before := _latest_stash()
	var res := execute_git(_with_pathspec(PackedStringArray(["stash", "push", "--include-untracked", "-m", message]), paths))
	var sha := _latest_stash()
	if not res.success:
		# It can fail after stashing, when another program has one of the files open.
		# Some files may be gone from the working tree then, so put them back.
		if sha != before and not _undo_stash(sha):
			return result_fail("%s\nThese changes are in the stash (%s)." % [res.output, sha.left(8)])
		return res
	# git also succeeds when it stashed nothing; the latest stash is then an unrelated one
	return result_ok(sha if sha != before else "")

func _latest_stash() -> String:
	return execute_git(PackedStringArray(["rev-parse", "-q", "--verify", "refs/stash"]), false).output

## What a stash did to its files, as {changed, added, deleted}. added: files git didn't track.
func get_stash_files(sha: String) -> Dictionary:
	var files := {"success": false, "changed": PackedStringArray(), "added": PackedStringArray(), "deleted": PackedStringArray()}
	var diff := execute_git(PackedStringArray(["diff", "--name-status", "--no-renames", sha + "^1", sha, "--"]), false)
	if not diff.success:
		return files
	for line: String in (diff.raw as String).split("\n", false):
		files["deleted" if line.begins_with("D") else "changed"].append(unquote(line.get_slice("\t", 1)))
	# New files are in a third parent, which is only there when there are some
	if _ref_exists(sha + "^3"):
		var added := execute_git(PackedStringArray(["ls-tree", "-r", "--full-tree", "--name-only", sha + "^3"]), false)
		if not added.success:
			return files
		for line: String in (added.raw as String).split("\n", false):
			files.added.append(unquote(line))
	files.success = true
	return files

## Make the working tree's copies exactly what they were when stashed, whatever the
## current commit has. Unlike pop_stash, this doesn't merge, and it keeps the stash.
func write_stash_files(sha: String, files: Dictionary) -> Dictionary:
	for p: String in files.deleted:
		if not _delete_file(p):
			return result_fail("Couldn't delete " + p)
	for source: Array in [[sha, files.changed], [sha + "^3", files.added]]:
		if not source[1].is_empty():
			var res := execute_git(_with_pathspec(PackedStringArray(["--literal-pathspecs", "restore", "--source=" + source[0], "--worktree"]), source[1]))
			# git can't replace a file that another program has open. That's fine if it never left.
			if not res.success and not _files_match(source[0], source[1]):
				return res
	return result_ok()

## Whether the working tree has exactly a commit's version of these files
func _files_match(ref: String, paths: PackedStringArray) -> bool:
	if paths.is_empty():
		return true
	var wanted := get_blobs(ref, paths)
	for p in paths:
		var hashed := execute_git(PackedStringArray(["hash-object", "--", p]), false)
		if not hashed.success or hashed.output != wanted.blobs.get(p, ""):
			return false
	return true

## Put back the files of a stash that was only just made, then delete it.
## If that fails, the stash is kept.
func _undo_stash(sha: String) -> bool:
	var files := get_stash_files(sha)
	return files.success and write_stash_files(sha, files).success and drop_stash(sha).success

## Make these files match the current commit, deleting the ones it doesn't have.
## Only for files whose contents are saved elsewhere. A file that can't be deleted is
## left there: it's untracked, so it doesn't block switching branches.
func reset_files(paths: PackedStringArray) -> Dictionary:
	var res := unstage_paths(paths)
	if not res.success:
		return res
	var in_head := get_blobs("HEAD", paths)
	if not in_head.success:
		return in_head
	var to_restore := PackedStringArray()
	for p in paths:
		if in_head.blobs.has(p):
			to_restore.append(p)
		else:
			_delete_file(p)
	if to_restore.is_empty():
		return result_ok()
	return execute_git(_with_pathspec(PackedStringArray(["--literal-pathspecs", "restore", "--worktree"]), to_restore))

## Unstage exactly these paths, including staged deletions
func unstage_paths(paths: PackedStringArray) -> Dictionary:
	if paths.is_empty():
		return result_ok()
	return execute_git(_with_pathspec(PackedStringArray(["--literal-pathspecs", "reset", "-q"]), paths))

func _delete_file(path: String) -> bool:
	var abs_path := to_abs_path(path)
	if not FileAccess.file_exists(abs_path):
		return true
	set_file_writable(path, true)
	return DirAccess.remove_absolute(abs_path) == OK

## The version of each of these files in a commit, as {success, output, blobs: path -> id}.
## Files it doesn't have aren't listed. A folder with that name counts as a version.
func get_blobs(ref: String, paths: PackedStringArray) -> Dictionary:
	var blobs := {}
	var wanted := {}
	for p in paths:
		wanted[p] = true
	# Lists everything, so any number of paths works
	var res := execute_git(PackedStringArray(["ls-tree", "-r", "-t", "--full-tree", ref]), false)
	# "<mode> <type> <id><TAB><path>"
	for line: String in (res.raw as String).split("\n", false):
		var p := unquote(line.get_slice("\t", 1))
		if wanted.has(p):
			blobs[p] = line.get_slice("\t", 0).get_slice(" ", 2)
	var result := result_ok() if res.success else result_fail("Couldn't read the files in %s:\n%s" % [ref, res.stderr])
	result.blobs = blobs
	return result

## The stash@{n} entry for a stash commit, or "" if it's gone
func find_stash(sha: String) -> String:
	var res := execute_git(PackedStringArray(["stash", "list", "--format=%gd %H"]), false)
	for line in (res.output as String).split("\n", false):
		var parts: PackedStringArray = line.split(" ")
		if parts.size() == 2 and parts[1] == sha:
			return parts[0]
	return ""

## Apply a stash and drop it. On a conflict, the stash is kept.
func pop_stash(sha: String) -> Dictionary:
	var ref := find_stash(sha)
	if ref.is_empty():
		return result_fail("The shelved changes are no longer in the stash list")
	var res := execute_git(PackedStringArray(["stash", "pop", ref]))
	# git also fails when a new file is already there, which is fine if it's the same
	# (it couldn't be moved away because another program had it open)
	if not res.success and not find_stash(sha).is_empty() and _has_stash_files(sha):
		return drop_stash(sha)
	return res

## Whether the working tree has exactly the files of a stash
func _has_stash_files(sha: String) -> bool:
	var files := get_stash_files(sha)
	if not files.success:
		return false
	for p: String in files.deleted:
		if FileAccess.file_exists(to_abs_path(p)):
			return false
	return _files_match(sha, files.changed) and _files_match(sha + "^3", files.added)

## Whether a file has the name of one of this path's folders
func is_inside_file(path: String) -> bool:
	var dir := path.get_base_dir()
	while not dir.is_empty():
		if FileAccess.file_exists(to_abs_path(dir)):
			return true
		dir = dir.get_base_dir()
	return false

## Delete a stash whose changes are saved elsewhere
func drop_stash(sha: String) -> Dictionary:
	var ref := find_stash(sha)
	return result_ok() if ref.is_empty() else execute_git(PackedStringArray(["stash", "drop", "-q", ref]))

## Push a branch that may not be checked out, to its remote (origin by default)
func push_branch(branch: String) -> Dictionary:
	var remote := execute_git(PackedStringArray(["config", "branch.%s.remote" % branch]), false)
	var remote_name: String = remote.output if remote.success and not remote.output.is_empty() else "origin"
	return execute_git(PackedStringArray(["push", remote_name, branch]))

func switch_branch(branch: String) -> Dictionary:
	return execute_git(PackedStringArray(["switch", branch]))

## Local branches, the remote branches with no local branch of the same name, and
## the full names of all their refs
func get_branches() -> Dictionary:
	var local := PackedStringArray()
	var remote := PackedStringArray()
	var res := execute_git(PackedStringArray(["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes"]), false)
	var refs: PackedStringArray = (res.output as String).split("\n", false)
	for ref in refs:
		if ref.begins_with("refs/heads/"):
			local.append(ref.trim_prefix("refs/heads/"))
		elif not ref.ends_with("/HEAD"):
			remote.append(ref.trim_prefix("refs/remotes/"))
	var without_local := PackedStringArray()
	for ref in remote:
		if not local.has(ref.substr(ref.find("/") + 1)):
			without_local.append(ref)
	return {"local": local, "remote": without_local, "refs": refs}

## A new branch from the current commit, keeping uncommitted changes
func create_branch(branch: String) -> Dictionary:
	if not execute_git(PackedStringArray(["check-ref-format", "--branch", branch]), false).success:
		return result_fail("'%s' isn't a valid branch name" % branch)
	return execute_git(PackedStringArray(["switch", "-c", branch]))

## A local branch tracking "<remote>/<name>"
func switch_to_remote_branch(ref: String) -> Dictionary:
	return execute_git(PackedStringArray(["switch", "-c", ref.substr(ref.find("/") + 1), "--track", ref]))

## Files that differ in a commit range ("a..b" or "a...b"), as repo paths
func get_changed_between(commits: String) -> PackedStringArray:
	var res := execute_git(PackedStringArray(["diff", "--name-only", "--no-renames", commits, "--"]), false)
	var paths := PackedStringArray()
	for line in (res.output as String).split("\n", false):
		paths.append(unquote(line))
	return paths

## Bring the current branch up to date with its upstream, without merging or rebasing.
## Uses fetch + merge --ff-only rather than `git pull`, which follows pull.rebase
## and then refuses to run while there are local changes.
func pull_fast_forward() -> Dictionary:
	var fetched := execute_git(PackedStringArray(["fetch", "-q"]))
	if not fetched.success:
		return fetched
	return execute_git(PackedStringArray(["merge", "--ff-only", "-q", "@{upstream}"]))

# =========================================================================
# ACTIONS
# =========================================================================

## Lock LFS files (check out). Carries on past files that fail.
## The result also has "locked", the new locks as Array[LockRecord].
func lock_files(repo_paths: PackedStringArray) -> Dictionary:
	var locked: Array[GitTypes.LockRecord] = []
	var errors := PackedStringArray()
	for run in _run_lock_command(PackedStringArray(["lfs", "lock", "--json"]), repo_paths):
		for item in run.items:
			if item is Dictionary and item.has("id"):
				locked.append(_lock_from_json(item, true))
		if not run.res.success:
			errors.append(run.res.stderr)
	for lock in locked:
		set_file_writable(lock.path, true)
	var res := result_ok() if errors.is_empty() else result_fail("\n".join(errors))
	res.locked = locked
	return res

## Unlock LFS files. Carries on past files that fail.
## The result also has "unlocked", the paths that were released.
func unlock_files(repo_paths: PackedStringArray, force: bool = false) -> Dictionary:
	var unlocked := PackedStringArray()
	var errors := PackedStringArray()
	var args := PackedStringArray(["lfs", "unlock", "--json"])
	if force:
		args.append("--force")
	for run in _run_lock_command(args, repo_paths):
		var explained := false
		for item in run.items:
			if not item is Dictionary:
				continue
			if item.get("unlocked", false):
				# Git LFS before 3.2 leaves the path out, but then there's only one
				unlocked.append(str(item.get("path", run.paths[0])).replace("\\", "/"))
			elif item.has("reason"):
				explained = true
				errors.append("%s: %s" % [item.get("path", run.paths[0]), item.reason])
		if not run.res.success and not explained:
			errors.append(run.res.stderr)
	var lockable := check_lockable_attributes(unlocked)
	for p in unlocked:
		if lockable.get(p, false):
			set_file_writable(p, false)
	var res := result_ok() if errors.is_empty() else result_fail("\n".join(errors))
	res.unlocked = unlocked
	return res

## Run a lock or unlock command, as [{paths, res, items}]. All the files go in one
## process, which signs in to the server once. Running one process per file in
## parallel isn't safe: they would overwrite each other's local lock cache.
func _run_lock_command(args: PackedStringArray, repo_paths: PackedStringArray) -> Array[Dictionary]:
	var runs: Array[Dictionary] = []
	for i in range(0, repo_paths.size(), BATCH_SIZE):
		var paths := repo_paths.slice(i, mini(i + BATCH_SIZE, repo_paths.size()))
		var res := execute_git(args + PackedStringArray(["--"]) + paths, false)
		var items := _json_items(res.output)
		if items.is_empty() and not res.success and paths.size() > 1 and res.stderr.to_lower().contains("usage"):
			# Older Git LFS versions take one path at a time
			for p in paths:
				res = execute_git(args + PackedStringArray(["--", p]), false)
				runs.append({"paths": PackedStringArray([p]), "res": res, "items": _json_items(res.output)})
			continue
		runs.append({"paths": paths, "res": res, "items": items})
	return runs

## Git LFS prints a list, or a single object in older versions
static func _json_items(text: String) -> Array:
	if text.is_empty():
		return []
	var json := JSON.new()
	if json.parse(text) != OK:
		return []
	return json.data if json.data is Array else [json.data]

## Hijack a file: make it writable locally without taking the server lock
func hijack_file(path: String) -> Dictionary:
	var repo_path := to_repo_path(path)
	if set_file_writable(repo_path, true):
		return result_ok("File is now writable (hijacked for local edits)")
	return result_fail("Failed to make %s writable" % repo_path)

## Discard local changes to a file.
## Files that aren't in HEAD (untracked or newly added) are unstaged and moved to the trash.
## keep_writable: leave the file writable afterwards (when you hold its lock).
func revert_file(path: String, is_new: bool, keep_writable: bool) -> Dictionary:
	var repo_path := to_repo_path(path)
	if is_new:
		execute_git(PackedStringArray(["rm", "-q", "--cached", "--ignore-unmatch", "--", repo_path]))
		var abs_path := to_abs_path(repo_path)
		if FileAccess.file_exists(abs_path) and OS.move_to_trash(abs_path) != OK:
			return result_fail("Failed to move %s to the trash" % repo_path)
		return result_ok("Moved %s to the trash" % repo_path)

	var res := execute_git(PackedStringArray(["restore", "--source=HEAD", "--staged", "--worktree", "--", repo_path]))
	if not res.success:
		res = execute_git(PackedStringArray(["checkout", "HEAD", "--", repo_path]))
	if res.success and not keep_writable and is_path_lockable(repo_path):
		set_file_writable(repo_path, false)
	return res

## Stage files (git add)
func stage_files(paths: PackedStringArray) -> Dictionary:
	return _batched(PackedStringArray(["add", "--"]), paths)

## Unstage files, including in a repo with no commits yet
func unstage_files(paths: PackedStringArray) -> Dictionary:
	var res := _batched(PackedStringArray(["restore", "--staged", "--"]), paths)
	if not res.success:
		res = _batched(PackedStringArray(["rm", "-q", "--cached", "--"]), paths)
	return res

func unstage_all() -> Dictionary:
	return execute_git(PackedStringArray(["reset", "-q"]))

func _batched(base_args: PackedStringArray, paths: PackedStringArray) -> Dictionary:
	var last := result_ok()
	for i in range(0, paths.size(), BATCH_SIZE):
		var args := base_args.duplicate()
		for p in paths.slice(i, mini(i + BATCH_SIZE, paths.size())):
			args.append(to_repo_path(p))
		last = execute_git(args)
		if not last.success:
			return last
	return last

func commit(message: String) -> Dictionary:
	return execute_git(PackedStringArray(["commit", "-m", message]))

func fetch() -> Dictionary:
	return execute_git(PackedStringArray(["fetch", "--all", "--prune"]))

func pull() -> Dictionary:
	return execute_git(PackedStringArray(["pull"]))

## Push the current branch. A branch that was never pushed gets its upstream set.
func push() -> Dictionary:
	var branch := get_current_branch()
	if not branch.is_empty() and execute_git(PackedStringArray(["config", "branch.%s.merge" % branch]), false).output.is_empty():
		var remote: String = execute_git(PackedStringArray(["config", "remote.pushDefault"]), false).output
		return execute_git(PackedStringArray(["push", "-u", remote if not remote.is_empty() else "origin", branch]))
	return execute_git(PackedStringArray(["push"]))

## Set or clear write permission on a file, without spawning a process
func set_file_writable(path: String, writable: bool) -> bool:
	var abs_path := to_abs_path(path)
	if not FileAccess.file_exists(abs_path):
		return false
	if OS.get_name() == "Windows":
		return FileAccess.set_read_only_attribute(abs_path, not writable) == OK
	var perms := FileAccess.get_unix_permissions(abs_path)
	if writable:
		perms |= FileAccess.UNIX_WRITE_OWNER
	else:
		perms &= ~(FileAccess.UNIX_WRITE_OWNER | FileAccess.UNIX_WRITE_GROUP | FileAccess.UNIX_WRITE_OTHER)
	return FileAccess.set_unix_permissions(abs_path, perms) == OK

func is_file_read_only(path: String) -> bool:
	var abs_path := to_abs_path(path)
	if not FileAccess.file_exists(abs_path):
		return false
	if OS.get_name() == "Windows":
		return FileAccess.get_read_only_attribute(abs_path)
	return (FileAccess.get_unix_permissions(abs_path) & FileAccess.UNIX_WRITE_OWNER) == 0

# =========================================================================
# HISTORY
# =========================================================================

## Commit history for the Git Graph
func get_git_log(max_count: int = 100) -> Array[GitTypes.CommitItem]:
	var result: Array[GitTypes.CommitItem] = []
	# Unit separator (0x1f) between fields, record separator (0x1e) between commits,
	# so commit messages can contain anything.
	var format := "%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%cr%x1f%ci%x1f%D%x1f%s%x1f%b%x1e"
	var res := execute_git(PackedStringArray(["log", "--all", "--date-order", "-n", str(max_count), "--format=" + format]), false)
	if not res.success:
		return result

	for raw: String in (res.raw as String).split(char(0x1e), false):
		var f: PackedStringArray = raw.trim_prefix("\n").split(char(0x1f))
		if f.size() < 10:
			continue
		var c := GitTypes.CommitItem.new()
		c.sha = f[0]
		c.short_sha = f[1]
		if not f[2].is_empty():
			c.parents.assign(f[2].split(" ", false))
		c.author_name = f[3]
		c.author_email = f[4]
		c.date_relative = f[5]
		c.date_iso = f[6]
		for r in f[7].split(",", false):
			var ref: String = r.strip_edges()
			if ref == "HEAD":
				c.is_head = true
			elif ref.begins_with("HEAD -> "):
				c.is_head = true
				c.branches.append(ref.trim_prefix("HEAD -> "))
			elif ref.begins_with("tag: "):
				c.tags.append(ref.trim_prefix("tag: "))
			else:
				c.branches.append(ref)
		c.subject = f[8]
		c.body = f[9].strip_edges()
		result.append(c)
	return result

## Files changed by a commit, as [{code, path}]
func get_commit_files(sha: String) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var res := execute_git(PackedStringArray(["diff-tree", "--no-commit-id", "--name-status", "-r", "--root", sha]), false)
	if not res.success:
		return result
	for line in res.raw.split("\n", false):
		# "M<TAB>path", or "R100<TAB>old<TAB>new" for renames and copies
		var parts: PackedStringArray = line.split("\t")
		if parts.size() < 2:
			continue
		result.append({"code": parts[0].substr(0, 1), "path": unquote(parts[parts.size() - 1])})
	return result
