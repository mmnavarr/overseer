local ui = tern.ui
local Input = require("./input")
local Prefs = require("./prefs")
local wt = require("./worktrunk")
-- The Settings block lives in its own module.
require("./settings")

-- The New worktree page: a tab of its own, like Settings. It checks what you
-- typed itself, here in Tern's host, where Overseer's timers can't hold it up;
-- the window only opens the setup tab and closes this one, in its link hook
-- (window.luau's pageLink). Nothing is saved: leaving the page ends it.
--
-- A worktree starts from one of three sources (`state.source`): a new branch
-- from the project's base, an existing branch (local, or a remote one, read
-- from local refs without fetching), or an open pull request, whose branch
-- Worktrunk fetches. The last two pick from a list the typed text filters.

local SOURCES = {
	{ id = "new", label = "New branch" },
	{ id = "branch", label = "Existing branch" },
	{ id = "pr", label = "Pull request" },
}
-- The input each source types into, then the display name; Tab cycles them.
local FIELDS = { new = { "branch", "name" }, branch = { "branch", "name" }, pr = { "pr", "name" } }
-- Rows shown at once; typing narrows the rest.
local SHOWN = 60

-- Each input sits in a `field` keyed by its name, so its node id nests (the
-- root's own key isn't part of it).
local function inputId(name)
	return "main.fields.field-" .. name .. "." .. name
end

local function focus(state, cx)
	pcall(function() cx:frame({ { "focus", inputId(state.focus) } }) end)
end

local function render(cx)
	pcall(function() cx:render() end)
end

local function encode(text)
	return (string.gsub(text, "[^%w%-%._~]", function(char)
		return string.format("%%%02X", string.byte(char))
	end))
end

-- Asks the window to act: `tern-overseer:<act>?k=v&…`. The window acts only
-- on links opened from this block's pane.
local function tellWindow(state, cx, act, fields)
	local query = {}
	for _, key in { "project", "branch", "name", "parent", "parentBranch", "source", "track", "pr" } do
		if fields and fields[key] then table.insert(query, key .. "=" .. encode(tostring(fields[key]))) end
	end
	local url = "tern-overseer:" .. act .. (if #query > 0 then "?" .. table.concat(query, "&") else "")
	return pcall(function() cx:open(url, if state.window then { window = state.window } else nil) end)
end

local function projectById(id)
	local all = tern.kv.get("projects")
	for _, project in (if type(all) == "table" then all else {}) do
		if project.id == id then return project end
	end
	return nil
end

local function cancel(state, cx)
	if not tellWindow(state, cx, "close") then cx:exit(0) end
end

local function fail(state, message, field)
	state.busy, state.error, state.errorField = nil, message, field
	if field then state.focus = field end
end

-- "3d" for a commit three days old.
local function age(seconds)
	if not seconds or seconds <= 0 then return nil end
	local elapsed = math.max(0, os.time() - seconds)
	for _, step in { { 31536000, "y" }, { 604800, "w" }, { 86400, "d" }, { 3600, "h" } } do
		if elapsed >= step[1] then return tostring(elapsed // step[1]) .. step[2] end
	end
	return tostring(math.max(1, elapsed // 60)) .. "m"
end

-- "12", "#12", "pr:12" or a pull request's URL.
local function prNumber(text)
	local digits = string.match(text, "^#?(%d+)$") or string.match(text, "^pr:(%d+)$")
		or string.match(text, "/pull/(%d+)/?[#?]?.*$")
	return digits and tonumber(digits)
end

local function query(state)
	return state.fields[FIELDS[state.source][1]].text:match("^%s*(.-)%s*$")
end

-- Indexes of the list's items the typed text matches, in the list's order, at
-- most SHOWN.
local function visible(state)
	local list = state.lists[state.source]
	local shown, needle = {}, string.lower(query(state))
	for index, item in list and list.items or {} do
		if needle == "" or string.find(item.hay, needle, 1, true) then
			table.insert(shown, index)
			if #shown >= SHOWN then break end
		end
	end
	return shown
end

-- Picks the item the typed text names exactly, else the first match.
local function repick(state)
	local list = state.lists[state.source]
	if not list then return end
	local text = query(state)
	local number = if state.source == "pr" then prNumber(text) else nil
	for index, item in list.items or {} do
		if item.label == text or item.branch == text or (number and item.number == number) then
			state.picked[state.source] = index
			return
		end
	end
	state.picked[state.source] = visible(state)[1]
end

-- Moves the pick by `step` among the shown items.
local function movePick(state, step)
	local shown = visible(state)
	if #shown == 0 then return end
	local at = table.find(shown, state.picked[state.source]) or (if step > 0 then 0 else #shown + 1)
	state.picked[state.source] = shown[math.clamp(at + step, 1, #shown)]
end

-- Reads the existing branches or open pull requests again, keeping the old
-- list on screen until the new one arrives.
local function load(state, cx, source)
	local project = projectById(state.project)
	if not project or source == "new" then return end
	local list = state.lists[source] or {}
	state.lists[source] = list
	if list.loading then return end
	list.loading = true
	local function finish(items, err)
		list.loading, list.error = false, err
		if items then list.items = items end
		if state.source == source then repick(state) end
		render(cx)
	end
	if source == "branch" then
		wt.branch_choices(project, function(found, err)
			for _, choice in found or {} do
				choice.hay = string.lower(choice.label)
			end
			finish(found, err)
		end)
	else
		wt.pull_request_choices(project, function(prs, err, _cx, worktrees)
			for _, pr in prs or {} do
				pr.label = "#" .. pr.number .. " " .. pr.title
				pr.open = worktrees and worktrees[pr.branch]
				pr.hay = string.lower(pr.label .. " " .. pr.branch .. " " .. (pr.author or ""))
			end
			finish(prs, err)
		end)
	end
end

local function switchSource(state, cx, source)
	if state.busy or source == state.source or not FIELDS[source] then return end
	state.source, state.error, state.errorField = source, nil, nil
	state.focus = FIELDS[source][1]
	repick(state)
	load(state, cx, source)
end

-- Asks the window to start the creation the page checked.
local function launch(state, cx, project, name, fields)
	state.busy = "Creating…"
	fields.project, fields.name = project.id, name
	fields.parent = state.parent and state.parent.path
	fields.parentBranch = state.parent and state.parent.branch
	if not tellWindow(state, cx, "create", fields) then
		fail(state, "Couldn't reach the Projects panel. Reload the Overseer plugin.")
	end
end

local function submit(state, cx)
	if state.busy then return end
	local source, text = state.source, query(state)
	local field = FIELDS[source][1]
	local list = state.lists[source]
	local picked = list and list.items and list.items[state.picked[source]]
	local name, nameError = Prefs.displayName(state.fields.name.text)
	if nameError then fail(state, nameError, "name"); return end
	local project = projectById(state.project)
	if not project then fail(state, "This project is no longer in Projects."); return end
	local function settled(ok, err, fields)
		if not ok then
			fail(state, err or "Couldn't check that.", field)
		else
			launch(state, cx, project, name, fields)
		end
		render(cx)
		if not state.busy then focus(state, cx) end
	end
	if source == "new" then
		if text == "" then fail(state, "Enter a branch name.", field); return end
		state.busy, state.error, state.errorField = "Checking…", nil, nil
		wt.validate(project, text, function(ok, err)
			settled(ok, err, { branch = text })
		end)
	elseif source == "branch" then
		local wanted = if picked then picked.label else text
		if wanted == "" then fail(state, "Pick a branch, or type its name.", field); return end
		state.busy, state.error, state.errorField = "Checking…", nil, nil
		wt.resolve_branch(project, wanted, function(found, err)
			settled(found, err, found and { source = "branch", branch = found.branch, track = found.track })
		end)
	else
		local number = if picked then picked.number else prNumber(text)
		if not number then fail(state, "Pick a pull request, or type its number.", field); return end
		state.busy, state.error, state.errorField = "Checking…", nil, nil
		wt.resolve_pull_request(project, number, function(found, err)
			settled(found, err, found and { source = "pr", pr = found.number, branch = found.branch })
		end)
	end
end

local function choiceRows(state, list)
	local rows = {}
	for _, index in visible(state) do
		local item = list.items[index]
		if state.source == "branch" then
			table.insert(rows, ui.node("item", {
				key = "i" .. index, label = item.label, icon = if item.track then "globe" else "git-branch",
				detail = if item.track then "remote" else nil, value = age(item.date),
			}))
		else
			table.insert(rows, ui.node("item", {
				key = "i" .. index, label = item.label, icon = "pr",
				detail = (if item.author then item.author .. " · " else "") .. item.branch,
				value = if item.open then "has a worktree" elseif item.draft then "draft" elseif item.fork then "fork" else nil,
				tone = if item.open then "muted" else nil,
			}))
		end
	end
	return rows
end

local function choices(state)
	local list = state.lists[state.source] or {}
	local empty = if list.error then list.error
		elseif not list.items then (if state.source == "pr" then "Loading pull requests…" else "Loading branches…")
		elseif #list.items == 0 then (if state.source == "pr" then "No open pull requests." else "Every branch already has a worktree.")
		else "Nothing matches. Enter still looks it up."
	local picked = state.picked[state.source]
	return ui.node("list", {
		key = "choices", filter = query(state), max = { lines = 8 },
		selected = if picked then "main.fields.choices.i" .. picked else nil,
		empty = { ui.span(empty, if list.error then "error" else "muted") },
	}, choiceRows(state, list))
end

local PLACEHOLDERS = {
	new = "feature/branch-name", branch = "Type to filter, or a branch name", pr = "Number, title, branch or author",
}
local LABELS = { new = "Branch name", branch = "Branch", pr = "Pull request" }

local function page(state)
	local project = projectById(state.project)
	local base = project and project.base or "the base branch"
	local help = ({
		new = "on a new branch from " .. base .. ".",
		branch = "on a branch that's already here or on a remote. Overseer doesn't fetch; a remote branch gets a local branch tracking it.",
		pr = "on an open pull request's branch, a fork's too. Worktrunk fetches it and sets it to track the pull request.",
	})[state.source]
	help = if state.parent
		then "Nested under " .. state.parent.label .. ", " .. help
		else string.upper(string.sub(help, 1, 1)) .. string.sub(help, 2)
	local fields = {}
	for _, name in FIELDS[state.source] do
		local props = Input.props(state.fields[name])
		props.key = name
		props.placeholder = if name == "name" then "e.g. Fix onboarding" else PLACEHOLDERS[state.source]
		table.insert(fields, ui.node("field", {
			key = "field-" .. name, label = if name == "name" then "Display name" else LABELS[state.source],
			required = name ~= "name",
			hint = if name == "name" then "Optional. Shown in Projects instead of the branch." else nil,
			error = if state.errorField == name then state.error else nil,
		}, { ui.node("input", props) }))
		if name ~= "name" and state.source ~= "new" then table.insert(fields, choices(state)) end
	end
	local modes = { ui.node("tabs", { key = "source", variant = "segmented", active = state.source, items = SOURCES }) }
	if state.source ~= "new" then
		local list = state.lists[state.source]
		table.insert(modes, ui.button("", {
			key = "reload", icon = "refresh", size = "sm", variant = "quiet", title = "Read the list again",
			busy = list and list.loading or false, actions = { click = "reload" },
		}))
	end
	local children = {
		ui.node("row", { key = "top", align = "baseline", gap = "sm" }, {
			ui.node("text", { key = "title", role = "overseer.settingsTitle", text = state.heading }),
			ui.node("text", { key = "project", spans = { ui.span(if project then project.name else "", "muted") } }),
		}),
		ui.node("row", { key = "modes", gap = "sm", align = "center" }, modes),
		ui.node("text", { key = "help", spans = {
			ui.span(help .. " Worktrunk sets it up in a tab of its own, hooks included.", "muted"),
		} }),
		ui.node("col", { key = "fields", gap = "md" }, fields),
	}
	-- Errors that belong to no field (Worktrunk's refusal, a gone project) show under the fields.
	if state.error and not state.errorField then
		table.insert(children, ui.card("Couldn't create the worktree", {
			ui.node("text", { key = "message", text = state.error }),
		}, { key = "error", tone = "error", icon = "warn" }))
	end
	table.insert(children, ui.node("row", { key = "buttons", gap = "sm", justify = "end" }, {
		ui.button("Cancel", { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }),
		ui.button(state.busy or state.submitLabel, {
			key = "submit", variant = "primary", keys = { "enter" }, busy = state.busy ~= nil, actions = { click = "submit" },
		}),
	}))
	return ui.node("col", { key = "page", role = "overseer.newWorktree", gap = "lg" }, children)
end

-- args: project id, then for a sub-worktree its parent's path, branch and label.
tern.block.define("new-worktree", {
	font = "sans",
	init = function(_cx, args, _saved)
		local parent = if args[2] and args[3]
			then { path = args[2], branch = args[3], label = args[4] or args[3] }
			else nil
		return {
			project = args[1] or "", parent = parent,
			heading = if parent then "New sub-worktree" else "New worktree",
			submitLabel = if parent then "Create sub-worktree" else "Create worktree",
			source = "new", lists = {}, picked = {},
			fields = { branch = Input.new(""), pr = Input.new(""), name = Input.new("") },
			focus = "branch", focusScheduled = false,
		}
	end,
	title = function(state)
		return state.heading
	end,
	view = function(state, cx)
		if not state.focusScheduled then
			state.focusScheduled = true
			-- Runs after this view mounts.
			tern.timer(30, function() focus(state, cx) end)
		end
		return { main = page(state) }
	end,
	key = function(state, key, cx)
		local fields = FIELDS[state.source]
		if key.name == "escape" or key.name == "esc" then
			cancel(state, cx)
		elseif state.busy then
			return false
		elseif key.name == "enter" then
			submit(state, cx)
			focus(state, cx)
		elseif key.name == "tab" then
			local index = table.find(fields, state.focus) or 1
			state.focus = fields[((index - 1 + (if key.shift then -1 else 1)) % #fields) + 1]
			focus(state, cx)
		elseif (key.name == "up" or key.name == "down") and state.source ~= "new" and state.focus == fields[1] then
			movePick(state, if key.name == "up" then -1 else 1)
		elseif key.meta and string.lower(key.name) == "c" then
			local selection = Input.selection(state.fields[state.focus])
			if selection == "" then return false end
			cx:copy(selection)
		else
			local handled, err = Input.key(state.fields[state.focus], key)
			if not handled then return false end
			state.error, state.errorField = err, if err then state.focus else nil
			if state.focus == fields[1] then repick(state) end
			focus(state, cx)
		end
		return true
	end,
	event = function(state, ev, cx)
		if ev.window then state.window = ev.window end
		if ev.ev == "action" and ev.act == "retry" then
			-- The window couldn't start the creation.
			fail(state, if type(ev.value) == "string" then ev.value else "Couldn't create the worktree.")
			focus(state, cx)
		elseif ev.ev == "focus" then
			for _, name in FIELDS[state.source] do
				if ev.id == inputId(name) then
					state.focus = name
					focus(state, cx)
					break
				end
			end
		elseif ev.ev == "select" and ev.id and string.match(ev.id, "%.source$") then
			switchSource(state, cx, ev.item)
			focus(state, cx)
		elseif (ev.ev == "select" or ev.ev == "activate") and ev.id and string.match(ev.id, "%.choices$") then
			local index = tonumber(string.match(tostring(ev.item or ""), "%.i(%d+)$"))
			if index and not state.busy then
				state.picked[state.source], state.error, state.errorField = index, nil, nil
				if ev.ev == "activate" then submit(state, cx) end
			end
			state.focus = FIELDS[state.source][1]
			focus(state, cx)
		elseif ev.ev == "action" and ev.act == "reload" then
			load(state, cx, state.source)
			focus(state, cx)
		elseif ev.ev == "action" and ev.act == "cancel" then
			cancel(state, cx)
		elseif ev.ev == "action" and ev.act == "submit" then
			submit(state, cx)
			focus(state, cx)
		end
	end,
})
