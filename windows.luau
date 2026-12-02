-- Every Tern window runs its own Overseer and sees only its own panes, while
-- `overseer-lead` and briefs are shared by all of them. So each window
-- publishes its running agents (kv "agent-panes": {["w" .. window key] =
-- {at, panes = {[pane id] = worktree path}}}), and the others leave alone a
-- lead or brief those hold. Without it, a window with no agent in a worktree
-- cleared the lead another window had just set, and briefs started in
-- whichever window listed them first. A record older than TTL_S (its window
-- closed, or Tern paused its timers past the 5-minute cap) counts as gone.
local M = {}

local EVERY_S, TTL_S = 60, 330
-- A brief another window's pane asked for, whose pane no window runs as an
-- agent, is anyone's this long after it was written.
local BRIEF_CLAIM_S = 150

local publishedSig, publishedAt = nil, -math.huge
-- Per callback: a callback gets a fresh `cx`.
local seen = setmetatable({}, { __mode = "k" })

local function stored()
	local value = tern.kv.get("agent-panes")
	return if type(value) == "table" then value else {}
end

local function key(cx)
	return "w" .. cx:window_key()
end

-- Whether this window's record is due again.
function M.due()
	return os.time() - publishedAt >= EVERY_S
end

-- Publishes this window's running agents (`agents`: worktree path -> {{pane}}),
-- when they changed or the record is due.
function M.publish(cx, agents)
	local panes, lines = {}, {}
	for path, list in agents do
		for _, agent in list do
			local pane = string.format("%d", agent.pane)
			panes[pane] = path
			table.insert(lines, pane .. "=" .. path)
		end
	end
	table.sort(lines)
	local sig, now = table.concat(lines, "\n"), os.time()
	if sig == publishedSig and now - publishedAt < EVERY_S then return end
	local all = stored()
	for name, record in all do
		if type(record) ~= "table" or type(record.at) ~= "number" or now - record.at > TTL_S then all[name] = nil end
	end
	all[key(cx)] = { at = now, panes = panes }
	tern.kv.set("agent-panes", all)
	publishedSig, publishedAt = sig, now
end

-- Running agents other windows published: panes = {[pane id] = path}, count = {[path] = n}.
function M.others(cx)
	local found = seen[cx]
	if found then return found end
	found = { panes = {}, count = {} }
	local own, now = key(cx), os.time()
	for name, record in stored() do
		if name ~= own and type(record) == "table" and type(record.at) == "number"
			and now - record.at <= TTL_S and type(record.panes) == "table" then
			for pane, path in record.panes do
				if type(path) == "string" and not found.panes[pane] then
					found.panes[pane] = path
					found.count[path] = (found.count[path] or 0) + 1
				end
			end
		end
	end
	seen[cx] = found
	return found
end

-- overseer-subworktree writes `.from` beside a brief: the pane it ran in
-- (`TERN_PANE`) and when.
function M.briefFrom(file)
	local from = string.gsub(file, "%.md$", ".from")
	return from
end

-- Whether another window should start the brief at `file`. The window holding
-- the pane that asked starts it, so its session opens in the window you're
-- working in; the others leave it while that pane's agent runs there, and
-- take it only after BRIEF_CLAIM_S (the pane closed, or wasn't an agent's).
-- A brief without `.from` (made outside Tern) is anyone's.
function M.briefElsewhere(cx, file)
	local ok, text = pcall(tern.fs.read, M.briefFrom(file), 256)
	local pane, at = nil, nil
	if ok and type(text) == "string" then pane, at = string.match(text, "^(%d+)%s+(%d+)") end
	if not pane then return false end
	if cx.session:pane(tonumber(pane)) then return false end
	if M.others(cx).panes[pane] then return true end
	return os.time() - tonumber(at) < BRIEF_CLAIM_S
end

return M
