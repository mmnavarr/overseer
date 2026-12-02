-- Keeps the Mac awake with `/usr/bin/caffeinate -i -s -w $PPID`:
-- `-i` prevents idle system sleep (the display can still sleep), `-s` also
-- prevents sleep with the lid closed while plugged in, and `-w` ties the
-- assertion to Tern's PID so a crash never leaves sleep blocked.
-- Modes (stored in kv `keep-awake`, shared across windows and Settings):
--   "off"  — normal system sleep
--   "auto" — stay awake while an agent in this window is working
--   "on"   — stay awake continuously (for agents and remote Tern sessions)
-- Each window manages its own caffeinate child; macOS reference-counts
-- assertions across processes, so multiple windows cooperate without locking.
local oplog = require("./oplog")
local Prefs = require("./prefs")

local M = {}

local RETRY_BASE_MS = 30000
local MAX_BACKOFF = 16

local child = nil
local startedAt = 0
local failures = 0
local retryAt = 0
local warnedFailure = false
local lastError = nil
local getSnapshot, isAgentCmd, requestRedraw

function M.configure(snapshotFn, runsAgentFn, redrawFn)
	getSnapshot, isAgentCmd, requestRedraw = snapshotFn, runsAgentFn, redrawFn
end

local function hasWorkingAgent(cx)
	if not cx or not getSnapshot then return false end
	local seen = getSnapshot(cx)
	for _, agent in seen.agents do
		if agent.state == "working" then return true end
	end
	if isAgentCmd then
		for _, pane in seen.panes do
			if pane.kind ~= "agent" and pane.busy and pane.running and isAgentCmd(pane.running.line) then
				return true
			end
		end
	end
	return false
end
local lastMode = "off"
local unloading = false

local function firstLine(text)
	return (string.match(text or "", "^%s*([^\n]-)%s*\n") or string.match(text or "", "^%s*(.-)%s*$") or "")
end

local function normalize(mode)
	return if mode == "on" or mode == "auto" then mode else "off"
end

local function recordFailure(detail, onChange, cx)
	lastError = detail
	failures += 1
	retryAt = tern.now() + RETRY_BASE_MS * math.min(2 ^ (failures - 1), MAX_BACKOFF)
	if not warnedFailure then
		warnedFailure = true
		tern.log.warn("Overseer: keep-awake failed: " .. detail)
		oplog.write("warn", { op = "awake", event = "failed", detail = detail })
	end
	if onChange and cx then onChange(cx) end
end

local function start(mode, onChange)
	if child or unloading or tern.now() < retryAt then return false end
	local spawned = nil
	local ok, result = pcall(tern.process.spawn, { "/bin/sh", "-c", 'exec /usr/bin/caffeinate -i -s -w "$PPID"' }, {
		exit = function(info, exitCx)
			if child ~= spawned then return end
			child = nil
			if unloading then return end
			-- A child that outlived the base retry window counts as recovered.
			if tern.now() - startedAt >= RETRY_BASE_MS then
				failures = 0
				warnedFailure = false
			end
			local detail = firstLine(info and info.stderr or "")
			if detail == "" then detail = "caffeinate exited (status " .. tostring(info and info.status) .. ")" end
			recordFailure(detail, onChange, exitCx)
		end,
	})
	if not ok then
		recordFailure("couldn't start caffeinate: " .. tostring(result))
		return false
	end
	spawned = result
	child = spawned
	startedAt = tern.now()
	lastError = nil
	oplog.write("info", { op = "awake", event = "started",
		detail = if mode == "on" then "on" else "while agents work" })
	return true
end

local function stopChild(reason)
	failures, retryAt, warnedFailure, lastError = 0, 0, false, nil
	if not child then return false end
	local handle = child
	child = nil
	pcall(function() handle:kill() end)
	if reason then oplog.write("info", { op = "awake", event = "stopped", detail = reason }) end
	return true
end

-- Reconciles caffeinate with `mode` and whether an agent is working in this
-- window. Returns true if the mode or active state changed.
function M.sync(mode, working, onChange)
	mode = normalize(mode)
	local prevMode, prevActive = lastMode, child ~= nil
	lastMode = mode
	local want = mode == "on" or (mode == "auto" and working == true)
	if want then
		start(mode, onChange)
	else
		stopChild(if mode == "off" then "off" else "agents idle")
	end
	return mode ~= prevMode or (child ~= nil) ~= prevActive
end

function M.syncWindow(cx, forceRedraw)
	local mode = Prefs.keepAwake()
	local working = if mode == "auto" and cx then hasWorkingAgent(cx) else false
	local changed = M.sync(mode, working, requestRedraw)
	if (changed or forceRedraw) and cx and requestRedraw then requestRedraw(cx) end
end

function M.setMode(cx, mode)
	Prefs.setKeepAwake(mode)
	M.syncWindow(cx, true)
end

function M.toggle(cx)
	M.setMode(cx, if Prefs.keepAwake() == "off" then "on" else "off")
end

function M.state(mode)
	return { mode = normalize(mode or Prefs.keepAwake()), active = child ~= nil, error = lastError }
end

function M.active()
	return child ~= nil
end

-- Ends the child on plugin unload without logging a routine stop.
function M.stop()
	unloading = true
	stopChild(nil)
end

return M
