-- Read-only discovery uses argv subprocesses; creation and removal run in a terminal.
local budget = require("./budget")
local M = {}
local TIMEOUT_MS = 15000

local function deferred_error(done, message)
	budget.later("worktrunk error", 0, function(cx)
		done(nil, message, cx)
	end)
end

-- Starts argv and calls fn(result, cx) when it ends, or fn(nil, cx, err) in
-- a timer callback when it can't start. Starting a process is a native call,
-- so it doesn't count against the caller's 50 ms budget.
function M.spawn(argv, options, fn)
	local label = argv[1]:match("([^/]+)$") or argv[1]
	local ok, err = pcall(budget.process, label .. " result", argv, options, fn)
	if not ok then
		budget.later("start " .. label, 0, function(cx) fn(nil, cx, tostring(err)) end)
	end
end

-- The folders directly in `path` (symlinks to folders too; hidden ones left
-- out), one path per line, for the folder picker on a host without macOS's.
-- `path` is absolute, so find never reads it as an option.
function M.folders(path, done)
	M.spawn({ "find", "-L", path, "-mindepth", "1", "-maxdepth", "1", "-type", "d", "!", "-name", ".*" }, { timeout_ms = 5000 }, done)
end

local function run(argv, done, cwd)
	M.spawn(argv, { timeout_ms = TIMEOUT_MS, cwd = cwd }, function(result, cx, err)
		if not result then
			done(nil, "Could not start " .. argv[1] .. ": " .. err, cx)
		elseif result.timed_out then
			done(nil, "Command timed out after 15 seconds: " .. argv[1], cx)
		else
			done(result, nil, cx)
		end
	end)
end

local function output_line(text)
	-- Remove only Git's final record delimiter, never whitespace in a path.
	return (string.gsub(text, "\n$", ""))
end

local function command_error(label, result)
	local detail = output_line(result.stderr)
	if detail == "" then
		detail = "exit status " .. tostring(result.status)
	end
	return label .. ": " .. detail
end

local function git(path, args, done)
	local argv = { "git", "--no-optional-locks", "-C", path }
	for _, arg in ipairs(args) do
		table.insert(argv, arg)
	end
	run(argv, done)
end

local function find_executable(name)
	-- Match executable-name lookup without invoking the user's shell or its hooks.
	local path = tern.getenv("PATH") or ""
	for directory in string.gmatch(path .. ":", "(.-):") do
		if string.sub(directory, 1, 1) == "/" then
			local candidate = directory .. "/" .. name
			if tern.fs.exists(candidate) then
				return candidate
			end
		end
	end
	local home = tern.getenv("HOME") or ""
	for _, candidate in ipairs({
		"/opt/homebrew/bin/" .. name, "/usr/local/bin/" .. name,
		home .. "/.bun/bin/" .. name, home .. "/.local/bin/" .. name,
	}) do
		if tern.fs.exists(candidate) then
			return candidate
		end
	end
	return nil
end
M.find_executable = find_executable

local function resolve_wt()
	return find_executable("wt")
		or error("Worktrunk (wt) was not found. Install it and make wt available on Tern's PATH.", 0)
end

local function primary_checkout(porcelain)
	local path = nil
	local bare = false
	for field in string.gmatch(porcelain, "([^\0]*)\0") do
		if field == "" then
			if path and not bare then
				return path
			end
			path = nil
			bare = false
		elseif string.sub(field, 1, 9) == "worktree " then
			path = string.sub(field, 10)
		elseif field == "bare" then
			bare = true
		end
	end
	return nil
end

local function discover_base(project, done)
	git(project.path, { "for-each-ref", "--format=%(refname)", "refs/heads/" }, function(result, err, cx)
		if not result then
			done(nil, err, cx)
			return
		end
		if result.status ~= 0 then
			done(nil, command_error("Cannot read local branches", result), cx)
			return
		end
		local branches = {}
		for ref in string.gmatch(result.stdout, "([^\n]+)\n") do
			branches[ref] = true
		end
		if branches["refs/heads/master"] then
			project.base = "master"
			done(project, nil, cx)
			return
		end
		git(project.path, { "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD" }, function(head, head_err, next_cx)
			if not head then
				done(nil, head_err, next_cx)
				return
			end
			local default = if head.status == 0 then string.match(output_line(head.stdout), "^refs/remotes/origin/(.+)$") else nil
			if default and branches["refs/heads/" .. default] then
				project.base = default
			elseif branches["refs/heads/main"] then
				project.base = "main"
			else
				-- Nothing conventional: use the primary checkout's current branch.
				git(project.path, { "symbolic-ref", "--quiet", "--short", "HEAD" }, function(current, current_err, current_cx)
					if not current then
						done(nil, current_err, current_cx)
						return
					end
					project.base = if current.status == 0 then output_line(current.stdout) else ""
					done(project, nil, current_cx)
				end)
				return
			end
			done(project, nil, next_cx)
		end)
	end)
end

-- Inspects a folder chosen in the picker. done(project, err, cx, notRepo):
-- notRepo is true when the folder isn't inside a Git checkout at all.
function M.inspect(path, done)
	if type(path) ~= "string" or string.sub(path, 1, 1) ~= "/" or string.find(path, "\0", 1, true) then
		deferred_error(done, "The folder picker returned an unexpected path.")
		return
	end
	git(path, { "rev-parse", "--path-format=absolute", "--git-common-dir" }, function(common, err, cx)
		if not common then
			done(nil, err, cx)
			return
		end
		if common.status ~= 0 then
			if string.find(common.stderr or "", "not a git repository", 1, true) then
				done(nil, "Choose a repository folder.", cx, true)
			else
				done(nil, command_error("Cannot open Git repository", common), cx)
			end
			return
		end
		local common_dir = output_line(common.stdout)
		if string.sub(common_dir, 1, 1) ~= "/" then
			done(nil, "Git did not return an absolute common directory. Update Git and try again.", cx)
			return
		end
		-- pwd -P resolves symlinks in a separate process without changing Tern's cwd.
		run({ "/bin/pwd", "-P" }, function(physical, physical_err, physical_cx)
			if not physical then
				done(nil, physical_err, physical_cx)
				return
			end
			if physical.status ~= 0 then
				done(nil, command_error("Cannot resolve Git common directory", physical), physical_cx)
				return
			end
			local id = output_line(physical.stdout)
			git(path, { "worktree", "list", "--porcelain", "-z" }, function(trees, trees_err, trees_cx)
				if not trees then
					done(nil, trees_err, trees_cx)
					return
				end
				if trees.status ~= 0 then
					done(nil, command_error("Cannot discover worktrees", trees), trees_cx)
					return
				end
				local primary = primary_checkout(trees.stdout)
				if not primary then
					done(nil, "This bare repository has no checkout. Add a Git worktree before adding this project.", trees_cx)
					return
				end
				git(primary, { "rev-parse", "--show-toplevel" }, function(top, top_err, top_cx)
					if not top then
						done(nil, top_err, top_cx)
						return
					end
					if top.status ~= 0 then
						done(nil, command_error("The primary checkout is unavailable", top), top_cx)
						return
					end
					local checkout = output_line(top.stdout)
					discover_base({ id = id, name = string.match(checkout, "([^/]+)$") or checkout, path = checkout, base = "" }, done)
				end)
			end)
		end, common_dir)
	end)
end

local function require_array(value, label)
	if type(value) ~= "table" then
		error(label .. " must be a JSON array", 0)
	end
	if #value == 0 and tern.json.encode(value) ~= "[]" then
		error(label .. " must be a JSON array, not an object", 0)
	end
	local count = 0
	for key in pairs(value) do
		if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
			error(label .. " must be a JSON array", 0)
		end
		count += 1
	end
	if count ~= #value then
		error(label .. " contains missing array entries", 0)
	end
end

-- Optional display details: absent or malformed values are dropped, not errors.
local function count(value)
	return if type(value) == "number" and value >= 0 then value else nil
end

-- Ahead/behind counts. Worktrunk 0.81 names the upstream's remote `remote`;
-- earlier versions call it `name`.
local function divergence(value)
	if type(value) ~= "table" then return nil end
	local ahead, behind = count(value.ahead), count(value.behind)
	if not ahead or not behind then return nil end
	local name = if type(value.name) == "string" then value.name elseif type(value.remote) == "string" then value.remote else nil
	return { ahead = ahead, behind = behind, name = name }
end

local function sha_of(value)
	if type(value) ~= "table" or type(value.sha) ~= "string" then return nil end
	return if string.match(value.sha, "^0+$") then nil else value.sha
end

-- `fallow audit` registers a detached worktree in the temp directory while it checks
-- out its base snapshot, then deregisters it. A listing that lands in that window has
-- no working-tree status for it, and it is never one of the user's worktrees.
local function is_fallow_snapshot(path)
	return string.find(path, "/fallow%-audit%-base%-[^/]*$") ~= nil
end

local function parse_worktrees(text, project)
	local value = tern.json.decode(text)
	local schema2 = type(value) == "table" and value.schema ~= nil
	local items = value
	if schema2 then
		if value.schema ~= 2 then
			error("Unsupported Worktrunk JSON schema: " .. tostring(value.schema), 0)
		end
		items = value.items
	end
	require_array(items, "Worktrunk listing")
	local trees = {}
	for index, row in ipairs(items) do
		if type(row) ~= "table" then
			error("Worktrunk row " .. tostring(index) .. " must be an object", 0)
		end
		if (schema2 and row.worktree ~= nil) or (not schema2 and row.kind == "worktree") then
			local facts = row.worktree
			local path = if schema2 then (if type(facts) == "table" then facts.path else nil) else row.path
			local main = if schema2 then (if type(facts) == "table" then facts.main else nil) else row.is_main
			local detached = if type(facts) == "table" then facts.detached else nil
			local changes = if schema2 then (if type(facts) == "table" then facts.changes else nil) else row.working_tree
			if type(path) ~= "string" or string.sub(path, 1, 1) ~= "/" or string.find(path, "\0", 1, true) then
				error("Worktrunk returned a worktree without a valid absolute path", 0)
			end
			if is_fallow_snapshot(path) then
				continue
			end
			if type(main) ~= "boolean" or type(detached) ~= "boolean" then
				error("Worktrunk returned invalid main/detached flags for " .. path, 0)
			end
			if row.branch ~= nil and type(row.branch) ~= "string" then
				error("Worktrunk returned an invalid branch for " .. path, 0)
			end
			if not detached and (row.branch == nil or row.branch == "") then
				error("Worktrunk omitted the branch for " .. path, 0)
			end
			-- Worktrunk 0.81 moved the commit to `head`, and the ahead/behind counts to
			-- `default_branch` and `upstream`; earlier versions use `commit`, `main` and `remote`.
			local commit = sha_of(row.head) or sha_of(row.commit)
			local conflicts = row.operation_state == "conflicts"
			local dirty = conflicts
			local parsed_changes = nil
			if type(changes) == "table" then
				for _, flag in ipairs({ "staged", "modified", "untracked", "renamed", "deleted" }) do
					if type(changes[flag]) ~= "boolean" then
						error("Worktrunk returned incomplete working-tree status for " .. path, 0)
					end
					dirty = dirty or changes[flag]
				end
				if changes.conflicted ~= nil and type(changes.conflicted) ~= "boolean" then
					error("Worktrunk returned an invalid conflict flag for " .. path, 0)
				end
				conflicts = conflicts or changes.conflicted == true
				dirty = dirty or conflicts
				local diff = type(changes.diff) == "table" and changes.diff or {}
				parsed_changes = {
					staged = changes.staged, modified = changes.modified, untracked = changes.untracked,
					renamed = changes.renamed, deleted = changes.deleted,
					added_lines = count(diff.added), deleted_lines = count(diff.deleted),
				}
			elseif commit ~= nil or changes ~= nil then
				-- An unborn repository (no commits yet) has no head commit and null changes.
				-- Any other worktree with missing status is a transient Worktrunk failure.
				error("Worktrunk could not determine working-tree status for " .. path .. ". Refresh to try again.", 0)
			end
			table.insert(trees, {
				path = path, branch = if detached then nil else row.branch, is_main = main or path == project.path,
				dirty = dirty, conflicts = conflicts, head = commit,
				changes = parsed_changes,
				-- Commits ahead/behind the default branch and the upstream.
				base = divergence(row.default_branch) or divergence(row.main),
				remote = divergence(row.upstream) or divergence(row.remote),
			})
		elseif not schema2 and type(row.kind) ~= "string" then
			error("Worktrunk returned a row without a kind", 0)
		end
	end
	table.sort(trees, function(a, b)
		if a.is_main ~= b.is_main then
			return a.is_main
		end
		local left = a.branch or a.path
		local right = b.branch or b.path
		return if left == right then a.path < b.path else left < right
	end)
	return trees
end

function M.list(project, done)
	local ok, wt = pcall(resolve_wt)
	if not ok then
		deferred_error(done, tostring(wt))
		return
	end
	run({ wt, "-C", project.path, "list", "--format=json" }, function(result, err, cx)
		if not result then
			done(nil, err, cx)
		elseif result.status ~= 0 then
			done(nil, command_error("Cannot list worktrees", result), cx)
		else
			local parsed, trees = pcall(parse_worktrees, result.stdout, project)
			if parsed then
				done(trees, nil, cx)
			else
				done(nil, "Cannot read Worktrunk JSON: " .. tostring(trees), cx)
			end
		end
	end)
end

local function branch_error(branch)
	if type(branch) ~= "string" or branch == "" then
		return "Enter a branch name."
	end
	if string.sub(branch, 1, 1) == "-" or string.find(branch, "[%c]") or string.find(branch, "@{-", 1, true) then
		return "Use a literal branch name without a leading dash, control characters, or @{-n} expansion."
	end
	return nil
end

-- Per-branch Worktrunk variables Overseer and its agents share, so agents,
-- `wt` and every Overseer install read the same values:
-- `overseer-parent` (sub-worktree links) and `overseer-lead` (the pane id of
-- the worktree's overseer session, which Overseer's messages go to).
local PARENT_KEY = "overseer-parent"
local LEAD_KEY = "overseer-lead"
M.PARENT_KEY, M.LEAD_KEY = PARENT_KEY, LEAD_KEY

-- done({ parents = child branch -> parent branch, leads = branch -> pane id }, err, cx). Read-only.
function M.links(project, done)
	local ok, wt = pcall(resolve_wt)
	if not ok then
		deferred_error(done, tostring(wt))
		return
	end
	run({ wt, "-C", project.path, "config", "state", "get", "--format=json" }, function(result, err, cx)
		if not result then done(nil, err, cx); return end
		if result.status ~= 0 then done(nil, command_error("Cannot read sub-worktree links", result), cx); return end
		local parsed, value = pcall(tern.json.decode, result.stdout)
		if not parsed or type(value) ~= "table" then done(nil, "Cannot read Worktrunk state JSON", cx); return end
		local links = { parents = {}, leads = {} }
		for _, var in (if type(value.vars) == "table" then value.vars else {}) do
			if type(var) == "table" and type(var.branch) == "string" and type(var.value) == "string" and var.value ~= "" then
				if var.key == PARENT_KEY and var.value ~= var.branch then
					links.parents[var.branch] = var.value
				elseif var.key == LEAD_KEY and string.match(var.value, "^%d+$") then
					links.leads[var.branch] = var.value
				end
			end
		end
		done(links, nil, cx)
	end)
end

-- Sets one of the shared variables on `branch`, or clears it when `value` is nil. done(true, err, cx)
function M.set_var(project, branch, key, value, done)
	local invalid = branch_error(branch)
	if invalid then
		deferred_error(done, invalid)
		return
	end
	local ok, wt = pcall(resolve_wt)
	if not ok then
		deferred_error(done, tostring(wt))
		return
	end
	local argv = if value
		then { wt, "-C", project.path, "config", "state", "vars", "set", "--branch=" .. branch, key .. "=" .. value }
		else { wt, "-C", project.path, "config", "state", "vars", "clear", "--branch=" .. branch, key }
	run(argv, function(result, err, cx)
		if not result then done(nil, err, cx)
		elseif result.status ~= 0 then done(nil, command_error("Cannot save " .. key, result), cx)
		else done(true, nil, cx) end
	end)
end

-- Agent coordination is opt-in per repository: `overseer.coordination` in the
-- repository's shared git config, which the omp extension reads too.
local COORDINATION_KEY = "overseer.coordination"

-- done(true | false, err, cx): whether coordination is on. Read-only.
function M.coordination(project, done)
	git(project.path, { "config", "--bool", "--get", COORDINATION_KEY }, function(result, err, cx)
		if not result then done(nil, err, cx)
		elseif result.status == 0 then done(output_line(result.stdout) == "true", nil, cx)
		elseif result.status == 1 then done(false, nil, cx)
		else done(nil, command_error("Cannot read " .. COORDINATION_KEY, result), cx) end
	end)
end

-- Turns coordination on or off for the repository. done(true, err, cx)
function M.set_coordination(project, on, done)
	local args = if on then { "config", "--local", COORDINATION_KEY, "true" }
		else { "config", "--local", "--unset", COORDINATION_KEY }
	git(project.path, args, function(result, err, cx)
		if not result then done(nil, err, cx)
		-- Unsetting a key that isn't set (status 5) leaves it off, as asked.
		elseif result.status == 0 or (not on and result.status == 5) then done(true, nil, cx)
		else done(nil, command_error("Cannot save " .. COORDINATION_KEY, result), cx) end
	end)
end

-- done(true | false, err, cx): whether commit `ancestor` is in `ref`'s history. Read-only.
function M.is_ancestor(project, ancestor, ref, done)
	git(project.path, { "merge-base", "--is-ancestor", ancestor, ref }, function(result, err, cx)
		if not result then done(nil, err, cx)
		elseif result.status == 0 then done(true, nil, cx)
		elseif result.status == 1 then done(false, nil, cx)
		else done(nil, command_error("Cannot compare commits", result), cx) end
	end)
end

-- done({ "abc1234 subject", ... }, count, cx): commits in `to` that `from` lacks, newest first, at most `limit`. Read-only.
function M.new_commits(project, from, to, limit, done)
	git(project.path, { "log", "--format=%h %s", "-n" .. tostring(limit), from .. ".." .. to }, function(result, _err, cx)
		local lines = {}
		if result and result.status == 0 then
			for line in string.gmatch(result.stdout, "[^\n]+") do table.insert(lines, line) end
		end
		git(project.path, { "rev-list", "--count", from .. ".." .. to }, function(count, _countErr, nextCx)
			done(lines, count and count.status == 0 and tonumber(string.match(count.stdout, "%d+")) or #lines, nextCx or cx)
		end)
	end)
end

-- done({{path, branch?}, …}, err, cx): Git's own worktree list, the primary
-- checkout first. It takes milliseconds, where `wt list` reads every
-- worktree's status (over a second, and several seconds of CPU, in a large
-- repository).
local function git_worktrees(project, done)
	git(project.path, { "worktree", "list", "--porcelain", "-z" }, function(result, err, cx)
		if not result then done(nil, err, cx); return end
		if result.status ~= 0 then done(nil, command_error("Cannot list worktrees", result), cx); return end
		local records, record = {}, {}
		for field in string.gmatch(result.stdout, "([^\0]*)\0") do
			if field == "" then
				if record.path then table.insert(records, record) end
				record = {}
			elseif string.sub(field, 1, 9) == "worktree " then
				record.path = string.sub(field, 10)
			elseif string.sub(field, 1, 7) == "branch " then
				local ref = string.sub(field, 8)
				record.branch = string.match(ref, "^refs/heads/(.+)$") or ref
			end
		end
		if record.path then table.insert(records, record) end
		done(records, nil, cx)
	end)
end

-- Everything an existing branch can be, read from local refs only (nothing is
-- fetched): done({locals = {[name] = date}, remotes = {{ref = "origin/x",
-- remote, branch, date}, …}, order = {{local = name} | {remote = index}, …}
-- newest commit first, worktrees = {[branch] = path}}, err, cx). Remote names
-- may hold slashes, so a remote ref is split at the longest remote it starts with.
local function branch_refs(project, done)
	git(project.path, { "remote" }, function(remotes, err, cx)
		if not remotes then done(nil, err, cx); return end
		if remotes.status ~= 0 then done(nil, command_error("Cannot list remotes", remotes), cx); return end
		local names = {}
		for name in string.gmatch(remotes.stdout, "[^\n]+") do table.insert(names, name) end
		table.sort(names, function(a, b) return #a > #b end)
		git(project.path, {
			"for-each-ref", "--sort=-committerdate", "--format=%(refname)%09%(committerdate:unix)%09%(symref)",
			"refs/heads/", "refs/remotes/",
		}, function(refs, refs_err, refs_cx)
			if not refs then done(nil, refs_err, refs_cx); return end
			if refs.status ~= 0 then done(nil, command_error("Cannot list branches", refs), refs_cx); return end
			local found = { locals = {}, remotes = {}, order = {}, worktrees = {} }
			for ref, date, symref in string.gmatch(refs.stdout, "([^\t\n]+)\t(%d*)\t([^\n]*)\n") do
				local when = tonumber(date) or 0
				local name = string.match(ref, "^refs/heads/(.+)$")
				if name then
					found.locals[name] = when
					table.insert(found.order, { ["local"] = name })
				elseif symref == "" then
					-- refs/remotes/<remote>/HEAD is a symref and never a branch.
					local rest = string.sub(ref, 14)
					for _, remote in names do
						if string.sub(rest, 1, #remote + 1) == remote .. "/" then
							table.insert(found.remotes, { ref = rest, remote = remote, branch = string.sub(rest, #remote + 2), date = when })
							table.insert(found.order, { remote = #found.remotes })
							break
						end
					end
				end
			end
			git_worktrees(project, function(trees, trees_err, trees_cx)
				if not trees then done(nil, trees_err, trees_cx); return end
				for _, tree in trees do
					if tree.branch then found.worktrees[tree.branch] = tree.path end
				end
				done(found, nil, trees_cx)
			end)
		end)
	end)
end

local function remote_matches(refs, branch)
	local hits = {}
	for _, remote in refs.remotes do
		if remote.branch == branch then table.insert(hits, remote.ref) end
	end
	return hits
end

-- A new branch starts from the base, so its name must be free here and on
-- every remote: given a remote branch's name, `wt switch --create` only warns
-- and makes an unrelated branch of that name from the base.
function M.validate(project, branch, done)
	local invalid = branch_error(branch)
	if invalid then
		deferred_error(done, invalid)
		return
	end
	git(project.path, { "check-ref-format", "--branch", branch }, function(result, err, cx)
		if not result then
			done(nil, err, cx)
			return
		end
		if result.status ~= 0 then
			done(nil, command_error("Invalid branch name", result), cx)
			return
		end
		branch_refs(project, function(refs, refs_err, refs_cx)
			if not refs then
				done(nil, refs_err, refs_cx)
			elseif next(refs.locals) == nil then
				done(nil, "This repository has no commits yet. Make an initial commit before creating a worktree.", refs_cx)
			elseif not refs.locals[project.base] then
				done(nil, "Local base branch '" .. project.base .. "' is unavailable. Restore it or re-add the project.", refs_cx)
			elseif refs.locals[branch] then
				done(nil, "Branch '" .. branch .. "' already exists. Open it as an existing branch, or choose a new name.", refs_cx)
			else
				local remote = remote_matches(refs, branch)[1]
				if remote then
					done(nil, "'" .. branch .. "' is already a branch on the remote (" .. remote
						.. "). Open it as an existing branch, or choose a new name.", refs_cx)
				else
					done(true, nil, refs_cx)
				end
			end
		end)
	end)
end

-- Branches a worktree can open as they are, newest commit first:
-- done({{label, branch, track?, date}, …}, err, cx). Local branches without a
-- worktree, then (in the same order) remote branches with no local branch of
-- that name; `track` is the remote branch a local one would be made from.
function M.branch_choices(project, done)
	branch_refs(project, function(refs, err, cx)
		if not refs then done(nil, err, cx); return end
		local choices = {}
		for _, entry in refs.order do
			local name = entry["local"]
			if name then
				if not refs.worktrees[name] then
					table.insert(choices, { label = name, branch = name, date = refs.locals[name] })
				end
			else
				local remote = refs.remotes[entry.remote]
				if not refs.locals[remote.branch] then
					table.insert(choices, { label = remote.ref, branch = remote.branch, track = remote.ref, date = remote.date })
				end
			end
		end
		done(choices, nil, cx)
	end)
end

-- What an existing branch typed as `text` opens: done({branch, track?}, err, cx).
-- `text` is a local branch, a remote branch (`origin/x`), or the bare name of a
-- branch on one remote. Read-only; a remote branch gets its local branch when
-- the creation runs.
function M.resolve_branch(project, text, done)
	local invalid = branch_error(text)
	if invalid then
		deferred_error(done, invalid)
		return
	end
	branch_refs(project, function(refs, err, cx)
		if not refs then done(nil, err, cx); return end
		local function open(branch, track)
			local path = refs.worktrees[branch]
			if path then
				done(nil, "Branch '" .. branch .. "' already has a worktree at " .. path .. ".", cx)
			else
				done({ branch = branch, track = track }, nil, cx)
			end
		end
		if refs.locals[text] then open(text); return end
		for _, remote in refs.remotes do
			if remote.ref == text then
				if refs.locals[remote.branch] then
					done(nil, "There's already a local branch '" .. remote.branch .. "'. Open that one, or rename it first.", cx)
				else
					open(remote.branch, remote.ref)
				end
				return
			end
		end
		local hits = remote_matches(refs, text)
		if #hits == 1 then
			open(text, hits[1])
		elseif #hits > 1 then
			done(nil, "'" .. text .. "' is on " .. table.concat(hits, " and ") .. ". Pick one from the list.", cx)
		else
			done(nil, "No branch '" .. text .. "' here or on a remote. Overseer doesn't fetch: fetch it first, or start a new branch.", cx)
		end
	end)
end

-- Rechecks the worktree's identity right before a removal, from Git's own
-- worktree list. Whether it's clean is local_changes' to say; the helper
-- checks again anyway.
function M.validate_removal(project, worktree, done)
	git_worktrees(project, function(records, err, cx)
		if not records then done(nil, err, cx); return end
		for index, current in records do
			if current.path == worktree.path then
				-- Git lists the primary checkout first.
				if index == 1 or current.path == project.path then
					done(nil, "The primary checkout cannot be deleted.", cx)
				elseif current.branch ~= worktree.branch then
					done(nil, "Branch changed. Refresh Projects.", cx)
				else
					done(table.clone(worktree), nil, cx)
				end
				return
			end
		end
		done(nil, "Worktree not found. Refresh Projects.", cx)
	end)
end

local CHANGES_SHOWN = 200

-- What a removal would lose, like `git status --short` with line counts:
-- done({files = {{code, path, added?, deleted?}}, total}, err, cx). Untracked
-- directories are one entry, as in `git status`; only the first CHANGES_SHOWN
-- entries are kept. Read-only.
function M.local_changes(path, done)
	git(path, { "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal" }, function(status, err, cx)
		if not status then done(nil, err, cx); return end
		if status.status ~= 0 then done(nil, command_error("Cannot read worktree changes", status), cx); return end
		git(path, { "diff", "HEAD", "--numstat", "-z", "--no-renames" }, function(diff, diff_err, next_cx)
			if not diff then done(nil, diff_err, next_cx); return end
			-- Line counts are a nicety: a failed diff (e.g. no commits yet) still lists the files.
			local lines = {}
			if diff.status == 0 then
				for added, deleted, file in string.gmatch(diff.stdout, "([%d%-]+)\t([%d%-]+)\t([^\0]*)\0") do
					lines[file] = { added = tonumber(added), deleted = tonumber(deleted) }
				end
			end
			local files, total = {}, 0
			for code, file in string.gmatch(status.stdout, "(..) ([^\0]*)\0") do
				total += 1
				if total <= CHANGES_SHOWN then
					-- Untracked entries have no diff against HEAD; a same-named deleted file's counts aren't theirs.
					local count = if code == "??" then nil else lines[file]
					table.insert(files, {
						code = code, path = file,
						added = count and count.added, deleted = count and count.deleted,
					})
				end
			end
			done({ files = files, total = total }, nil, next_cx)
		end)
	end)
end

local function octal_bytes(value)
	if type(value) ~= "string" or string.find(value, "\0", 1, true) then
		error("Worktrunk arguments must be strings without NUL bytes", 0)
	end
	return (string.gsub(value, ".", function(byte)
		return string.format("\\0%03o", string.byte(byte))
	end))
end

local function operation_command(mode, project, target, option, receipt)
	if type(receipt) ~= "string" or string.sub(receipt, 1, 1) ~= "/" then
		error("The operation receipt must have an absolute path", 0)
	end
	local args = { tern.plugin.dir .. "/worktree-operation.sh", mode, resolve_wt(), project.path, target, option, receipt }
	local program = {}
	-- macOS Bash 3.2's printf -v can reuse the previous value for an empty
	-- %b result. A prefix makes every assignment nonempty; strip it afterward.
	for index, value in ipairs(args) do
		local variable = "a" .. tostring(index)
		table.insert(program, 'printf -v ' .. variable .. ' "_%b" "' .. octal_bytes(value) .. '"; '
			.. variable .. '=${' .. variable .. '#_}; ')
	end
	table.insert(program, 'exec /bin/bash "$a1" "$a2" "$a3" "$a4" "$a5" "$a6" "$a7"')
	-- A single-quoted ASCII payload, with no apostrophes, is literal in sh/zsh,
	-- fish and Nushell. All decoding happens in Bash, not the user's login shell.
	return "/bin/bash -c '" .. table.concat(program) .. "'"
end

-- job: {branch, source?, track?, pr?}. No source makes `branch` from the
-- project's base; "branch" opens an existing branch (first making a local
-- branch tracking `track`, a remote branch, when there is one); "pr" opens
-- pull request `pr`, whose branch Worktrunk fetches.
function M.creation_command(project, job, receipt)
	local invalid = branch_error(job.branch)
	if invalid then error(invalid, 0) end
	if job.source == "pr" then
		if type(job.pr) ~= "number" or job.pr < 1 or job.pr % 1 ~= 0 then error("Not a pull request number.", 0) end
		return operation_command("pull-request", project, tostring(job.pr), "", receipt)
	elseif job.source == "branch" then
		return operation_command("switch", project, job.branch, job.track or "", receipt)
	end
	return operation_command("create", project, job.branch, project.base, receipt)
end

-- `force` removes uncommitted and untracked files too; only after you confirmed them.
-- `deleteBranch` lets Worktrunk delete the branch too, only if it's merged.
function M.removal_command(project, worktree, receipt, force, deleteBranch)
	if worktree.is_main or worktree.path == project.path then
		error("The primary checkout cannot be deleted.", 0)
	end
	local mode = (if force then "force-remove" else "remove") .. (if deleteBranch then "-with-branch" else "")
	return operation_command(mode, project, worktree.path, worktree.branch or "", receipt)
end

-- "git@github.com:owner/repo.git", "https://github.com/owner/repo", "ssh://git@github.com/owner/repo.git"
local function github_repo(url)
	local owner, name = string.match(url, "github%.com[:/]([^/]+)/([^/]+)$")
	if not owner then return nil end
	name = string.gsub(name, "%.git$", "")
	return owner, name
end

-- done(repo, err, cx, gh): origin's GitHub repository ("owner/name") and the
-- `gh` that reaches it.
local function github_origin(project, done)
	local gh = find_executable("gh")
	if not gh then
		deferred_error(done, "GitHub CLI (gh) isn't installed. Settings › Integrations sets it up.")
		return
	end
	git(project.path, { "remote", "get-url", "origin" }, function(remote, err, cx)
		if not remote then done(nil, err, cx); return end
		local owner, name = github_repo(output_line(remote.stdout))
		if remote.status ~= 0 or not owner then done(nil, "This project's origin isn't a GitHub repository.", cx); return end
		done(owner .. "/" .. name, nil, cx, gh)
	end)
end

-- The repository's open pull requests, newest first (gh's order), at most 100:
-- done({{number, title, branch, author, draft, fork, owner}, …}, err, cx,
-- worktrees = {[branch] = path}). Read-only.
function M.pull_request_choices(project, done)
	github_origin(project, function(repo, err, cx, gh)
		if not repo then done(nil, err, cx); return end
		run({
			gh, "pr", "list", "--repo", repo, "--state", "open", "--limit", "100",
			"--json", "number,title,headRefName,author,isDraft,isCrossRepository,headRepositoryOwner",
		}, function(result, run_err, list_cx)
			if not result then done(nil, run_err, list_cx); return end
			if result.status ~= 0 then done(nil, command_error("GitHub lookup failed", result), list_cx); return end
			local ok, value = pcall(tern.json.decode, result.stdout)
			if not ok or type(value) ~= "table" then done(nil, "GitHub returned an unexpected response", list_cx); return end
			local prs = {}
			for _, pr in value do
				if type(pr) == "table" and type(pr.number) == "number" and type(pr.headRefName) == "string" then
					table.insert(prs, {
						number = pr.number, title = if type(pr.title) == "string" then pr.title else "",
						branch = pr.headRefName, draft = pr.isDraft == true, fork = pr.isCrossRepository == true,
						author = type(pr.author) == "table" and pr.author.login or nil,
						owner = type(pr.headRepositoryOwner) == "table" and pr.headRepositoryOwner.login or nil,
					})
				end
			end
			git_worktrees(project, function(trees, _trees_err, trees_cx)
				local worktrees = {}
				for _, tree in trees or {} do
					if tree.branch then worktrees[tree.branch] = tree.path end
				end
				done(prs, nil, trees_cx, worktrees)
			end)
		end)
	end)
end

-- Which local branch `wt switch pr:<n>` will use, as Worktrunk 0.81 picks it:
-- the PR's head branch name, except that a fork's PR whose name is a local
-- branch tracking something else gets `<fork owner>/<name>`. done(branch, err, cx)
local function pull_request_branch(project, pr, done)
	if not pr.isCrossRepository then
		budget.later("pull request branch", 0, function(cx) done(pr.headRefName, nil, cx) end)
		return
	end
	local function free(name, next)
		git(project.path, { "config", "--get", "branch." .. name .. ".merge" }, function(merge, err, cx)
			if not merge then done(nil, err, cx); return end
			if merge.status == 0 then
				next(output_line(merge.stdout) == "refs/pull/" .. pr.number .. "/head", cx)
				return
			end
			git(project.path, { "show-ref", "--verify", "--quiet", "refs/heads/" .. name }, function(exists, exists_err, exists_cx)
				if not exists then done(nil, exists_err, exists_cx); return end
				next(exists.status ~= 0, exists_cx)
			end)
		end)
	end
	local owner = type(pr.headRepositoryOwner) == "table" and pr.headRepositoryOwner.login or nil
	free(pr.headRefName, function(ok, cx)
		if ok then done(pr.headRefName, nil, cx); return end
		if not owner then done(nil, "A local branch '" .. pr.headRefName .. "' is in the way. Rename it first.", cx); return end
		local prefixed = owner .. "/" .. pr.headRefName
		free(prefixed, function(prefixedOk, next_cx)
			if prefixedOk then done(prefixed, nil, next_cx); return end
			done(nil, "Local branches '" .. pr.headRefName .. "' and '" .. prefixed .. "' are in the way. Rename one first.", next_cx)
		end)
	end)
end

-- What opening pull request `number` makes: done({number, title, branch}, err, cx).
-- Only open PRs, and only ones without a worktree yet. Read-only.
function M.resolve_pull_request(project, number, done)
	if type(number) ~= "number" or number < 1 or number % 1 ~= 0 then
		deferred_error(done, "Enter a pull request number, or pick one from the list.")
		return
	end
	github_origin(project, function(repo, err, cx, gh)
		if not repo then done(nil, err, cx); return end
		run({
			gh, "pr", "view", tostring(number), "--repo", repo,
			"--json", "number,title,state,headRefName,isCrossRepository,headRepositoryOwner",
		}, function(result, run_err, view_cx)
			if not result then done(nil, run_err, view_cx); return end
			if result.status ~= 0 then done(nil, command_error("Couldn't find pull request #" .. number, result), view_cx); return end
			local ok, pr = pcall(tern.json.decode, result.stdout)
			if not ok or type(pr) ~= "table" or type(pr.headRefName) ~= "string" or branch_error(pr.headRefName) then
				done(nil, "GitHub returned an unexpected response", view_cx)
				return
			end
			if pr.state ~= "OPEN" then
				done(nil, "Pull request #" .. number .. " is " .. string.lower(tostring(pr.state))
					.. ". If its branch is still there, open it as an existing branch.", view_cx)
				return
			end
			pull_request_branch(project, pr, function(branch, branch_err, branch_cx)
				if not branch then done(nil, branch_err, branch_cx); return end
				git_worktrees(project, function(trees, trees_err, trees_cx)
					if not trees then done(nil, trees_err, trees_cx); return end
					for _, tree in trees do
						if tree.branch == branch then
							done(nil, "Pull request #" .. number .. " is already open at " .. tree.path .. ".", trees_cx)
							return
						end
					end
					done({ number = number, title = if type(pr.title) == "string" then pr.title else "", branch = branch }, nil, trees_cx)
				end)
			end)
		end)
	end)
end

local PR_FIELDS = "nodes { ... on PullRequest { number state isDraft url updatedAt headRefName } }"

-- Several PRs can share a head branch (reopened, recreated). Prefer an open
-- one; otherwise the most recently updated. GitHub's `head:` search can also
-- match by prefix, so require an exact branch name.
local function pick_pr(nodes, branch)
	local best
	for _, pr in nodes or {} do
		if type(pr) == "table" and pr.headRefName == branch and type(pr.number) == "number" then
			local open = pr.state == "OPEN"
			local best_open = best and best.state == "OPEN"
			if not best or (open and not best_open) or (open == best_open and (pr.updatedAt or "") > (best.updatedAt or "")) then
				best = pr
			end
		end
	end
	if not best then return nil end
	local state = if best.state == "MERGED" then "merged"
		elseif best.state == "CLOSED" then "closed"
		elseif best.isDraft then "draft"
		else "open"
	return { number = best.number, state = state, url = best.url }
end

-- Looks up the pull request for each branch with one GitHub GraphQL request,
-- through the user's authenticated `gh`. Matches by head branch name, so PRs
-- whose branch was deleted after merging are still found.
-- done(map of branch -> { number, state = draft|open|merged|closed, url }, err, cx)
-- An empty map means "nothing to show" (no branches or not a GitHub repository).
function M.pull_requests(project, branches, done)
	local gh = find_executable("gh")
	if not gh then
		deferred_error(done, "GitHub CLI (gh) was not found")
		return
	end
	git(project.path, { "remote", "get-url", "origin" }, function(remote, err, cx)
		if not remote then done(nil, err, cx); return end
		local owner, name = github_repo(output_line(remote.stdout))
		if remote.status ~= 0 or not owner or #branches == 0 then done({}, nil, cx); return end
		local declarations, fields = {}, {}
		local argv = { gh, "api", "graphql" }
		for index, branch in ipairs(branches) do
			-- Search strings travel as GraphQL variables: branch names need no escaping.
			table.insert(declarations, "$q" .. index .. ": String!")
			table.insert(fields, "b" .. index .. ": search(query: $q" .. index .. ", type: ISSUE, first: 10) { " .. PR_FIELDS .. " }")
			table.insert(argv, "-f")
			table.insert(argv, "q" .. index .. "=repo:" .. owner .. "/" .. name .. " is:pr head:" .. branch)
		end
		table.insert(argv, "-f")
		table.insert(argv, "query=query(" .. table.concat(declarations, ", ") .. ") { " .. table.concat(fields, " ") .. " }")
		run(argv, function(result, run_err, next_cx)
			if not result then done(nil, run_err, next_cx); return end
			if result.status ~= 0 then done(nil, command_error("GitHub lookup failed", result), next_cx); return end
			local ok, value = pcall(tern.json.decode, result.stdout)
			if not ok or type(value) ~= "table" or type(value.data) ~= "table" then
				done(nil, "GitHub returned an unexpected response", next_cx)
				return
			end
			local found = {}
			for index, branch in ipairs(branches) do
				local hits = value.data["b" .. index]
				found[branch] = pick_pr(type(hits) == "table" and hits.nodes or nil, branch)
			end
			done(found, nil, next_cx)
		end)
	end)
end

M.find_executable = find_executable

local SNAPSHOT_FIELDS = "number,title,body,url,state,baseRefName,baseRefOid,headRefName,headRefOid,author,files"

-- Reads one pull request's metadata straight from GitHub (so merged PRs whose
-- branch was deleted still work). Read-only. done(meta with .repo = "owner/name", err, cx)
function M.pull_request_meta(project, number, done)
	local gh = find_executable("gh")
	if not gh then
		deferred_error(done, "GitHub CLI (gh) was not found")
		return
	end
	git(project.path, { "remote", "get-url", "origin" }, function(remote, err, cx)
		if not remote then done(nil, err, cx); return end
		local owner, name = github_repo(output_line(remote.stdout))
		if remote.status ~= 0 or not owner then done(nil, "origin is not a GitHub repository", cx); return end
		local repo = owner .. "/" .. name
		run({ gh, "pr", "view", tostring(number), "--repo", repo, "--json", SNAPSHOT_FIELDS }, function(result, run_err, next_cx)
			if not result then done(nil, run_err, next_cx); return end
			if result.status ~= 0 then done(nil, command_error("GitHub lookup failed", result), next_cx); return end
			local ok, meta = pcall(tern.json.decode, result.stdout)
			if not ok or type(meta) ~= "table" or type(meta.title) ~= "string" then
				done(nil, "GitHub returned an unexpected response", next_cx)
				return
			end
			meta.repo = repo
			done(meta, nil, next_cx)
		end)
	end)
end

-- Writes the pull request's complete diff to `path` without passing it through
-- Lua, which a large diff would make slow. Read-only. done(true, err, cx)
function M.pull_request_diff(repo, number, path, done)
	local gh = find_executable("gh")
	if not gh then
		deferred_error(done, "GitHub CLI (gh) was not found")
		return
	end
	-- Arguments arrive as $0..$3, never as shell text.
	run({ "/bin/bash", "-c", '"$0" pr diff "$1" --repo "$2" > "$3"', gh, tostring(number), repo, path }, function(result, err, cx)
		if not result then done(nil, err, cx); return end
		if result.status ~= 0 then done(nil, command_error("GitHub diff failed", result), cx); return end
		done(true, nil, cx)
	end)
end

-- The workspace the Linear CLI (`linear`) is signed in to, so ticket links work
-- without asking. done(slug, err, cx); slug is nil when it can't be found.
function M.linear_workspace(done)
	local linear = find_executable("linear")
	if not linear then
		deferred_error(done, "Linear CLI (linear) was not found")
		return
	end
	run({ linear, "auth", "whoami" }, function(result, err, cx)
		if not result then done(nil, err, cx); return end
		if result.status ~= 0 then done(nil, command_error("Linear CLI lookup failed", result), cx); return end
		local slug = string.match(result.stdout, "Slug:%s*([%w%-]+)")
		if not slug then done(nil, "Linear CLI reported no workspace", cx); return end
		done(string.lower(slug), nil, cx)
	end)
end

return M
