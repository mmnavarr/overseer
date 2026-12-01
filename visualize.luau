--!nonstrict
-- "Visualize PR": PR Lens diagrams of a pull request. omp, with read-only
-- tools, writes a PR Lens graph document from the PR's diff, following the
-- bundled pr-lens skill. Overseer validates it with the pinned PR Lens CLI
-- (sending the failures back to omp once), renders it to SVGs and writes a
-- local page showing them. Nothing is published: no `canvas push`.
local wt = require("./worktrunk")

local M = {}

local OMP_TIMEOUT_MS = 10 * 60 * 1000
local CLI_TIMEOUT_MS = 3 * 60 * 1000
-- Pinned so a new release can't change what Overseer runs.
local CLI = "@coldtea/pr-lens-cli@0.15.3"
local SCHEMA_VERSION = "0.1.1"
local ATTEMPTS = 2
local SKILL = tern.plugin.dir .. "/skills/pr-lens"
-- No shell, edit, write or extension tools: omp can read files and nothing else,
-- so it can't run git or gh, change the checkout, or touch the pull request.
local READ_ONLY = { "--no-session", "--no-extensions", "--no-skills", "--no-title", "--tools=read,grep,glob" }

local function slug(text)
	return (string.gsub(text, "[^%w%-]", "_"))
end

local function directory(path)
	return string.match(path, "^(.*)/[^/]+$")
end

local function tail(text, lines)
	local kept = {}
	for line in string.gmatch(text, "[^\n]+") do
		table.insert(kept, line)
		if #kept > lines then table.remove(kept, 1) end
	end
	return table.concat(kept, "\n")
end

local function output(result)
	return tail((result.stdout or "") .. "\n" .. (result.stderr or ""), 60)
end

-- Where the PR came from, filled in from GitHub rather than left to omp.
local function provenance(meta)
	local owner, name = string.match(meta.repo, "^([^/]+)/(.+)$")
	return tern.json.encode({
		repo = { owner = owner, name = name, host = "github.com" },
		base = { sha = meta.baseRefOid, ref = meta.baseRefName },
		head = { sha = meta.headRefOid, ref = meta.headRefName },
		pullRequest = { number = meta.number, title = meta.title, url = meta.url },
	})
end

local function prompt(meta, work, worktree, ticketUrl, failure)
	local lines = {
		"Draw GitHub pull request #" .. tostring(meta.number) .. " (" .. meta.url .. ") as a PR Lens graph document, to help a reviewer understand it.",
		"This is a read-only preview shown on a local page: nothing is published, and your tools can only read files.",
		"",
		"Follow the PR Lens skill's rules for the document, not its CLI steps: Overseer validates and renders it for you.",
		"- The skill, especially \"What makes a document worth reading\", \"Choosing architecture views\" and \"Writing a walkthrough\": " .. SKILL .. "/SKILL.md",
		"- The document, field by field: " .. SKILL .. "/references/graph-document.md",
		"- A complete valid document to copy the shape of: " .. SKILL .. "/references/example.graph.json",
		"",
		"The pull request, fetched from GitHub:",
		"- Metadata (title, body, branches, author, changed files with additions and deletions): " .. work .. "/pr.json",
		"- Complete diff: " .. work .. "/pr.diff",
		"- Your working directory is a checkout of this repository on branch " .. (worktree.branch or "(detached)")
			.. ". Read surrounding code for the unchanged neighbours the diff touches; it may not match the PR's head exactly.",
		if ticketUrl then "- Linear ticket: " .. ticketUrl else "",
		"",
		"Use \"schemaVersion\": \"" .. SCHEMA_VERSION .. "\", \"kind\": \"graph\", and exactly this provenance: " .. provenance(meta),
		"Take stats.filesChanged, additions and deletions from pr.json. Write a walkthrough unless the change is trivial.",
	}
	if failure then
		table.insert(lines, "")
		table.insert(lines, "Your previous document, " .. failure.path .. ", failed the PR Lens validator:")
		table.insert(lines, "```text\n" .. failure.errors .. "\n```")
		table.insert(lines, "Fix every failure without deleting the elements it names, and reply with the whole corrected document.")
	end
	table.insert(lines, "")
	table.insert(lines, "Reply with only the document: one JSON object in a ```json fenced block. No preamble and no closing remarks.")
	return table.concat(lines, "\n")
end

-- The JSON object in omp's reply: a fenced block, else everything from the
-- first line opening an object to the last closing brace.
local function documentOf(stdout)
	local text = string.match(stdout, "```json%s*\n(.-)\n%s*```")
	if not text then
		local start = if string.sub(stdout, 1, 1) == "{" then 1 else string.find(stdout, "\n{", 1, true)
		local finish = string.match(stdout, "^.*()}")
		if not start or not finish then return nil end
		text = string.sub(stdout, start, finish)
	end
	local ok, decoded = pcall(tern.json.decode, text)
	if not ok or type(decoded) ~= "table" then return nil end
	return text
end

-- The PR Lens CLI, run by omp itself: omp is a compiled Bun executable, and
-- BUN_BE_BUN=1 makes it behave as the `bun` CLI, so `omp x --bun <package>`
-- fetches and runs the CLI without Node.js or a separate Bun. `--bun` ignores
-- the CLI's `#!/usr/bin/env node` shebang.
local function runCli(omp, args, cwd, fn)
	local argv = { omp, "x", "--bun", CLI }
	for _, arg in args do table.insert(argv, arg) end
	wt.spawn(argv, { cwd = cwd, timeout_ms = CLI_TIMEOUT_MS, env = { BUN_BE_BUN = "1" } }, function(result, cx, startErr)
		if not result then fn(nil, "Could not start the PR Lens CLI: " .. tostring(startErr), cx); return end
		if result.timed_out then fn(nil, "The PR Lens CLI took longer than 3 minutes", cx); return end
		fn(result, nil, cx)
	end)
end

local ESCAPES = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }
local function esc(text)
	return (string.gsub(tostring(text or ""), '[&<>"]', ESCAPES))
end

-- One diagram in both themes; the page follows the system's appearance.
local function picture(assets, alt)
	local light, dark
	for _, asset in assets do
		if asset.theme == "dark" then dark = asset else light = asset end
	end
	light = light or dark
	if not light then return "" end
	local html = "<picture>"
	if dark and dark ~= light then
		html ..= '<source media="(prefers-color-scheme: dark)" srcset="' .. esc(dark.path) .. '">'
	end
	return html .. '<img src="' .. esc(light.path) .. '" width="' .. tostring(light.width or "") .. '" alt="' .. esc(alt) .. '"></picture>'
end

local STYLE = [[
:root { color-scheme: light dark; --fg: light-dark(#1f2328, #e6edf3); --muted: light-dark(#59636e, #9198a1);
  --line: light-dark(#d1d9e0, #3d444d); --chip: light-dark(#f6f8fa, #151b23); }
body { margin: 0; padding: 32px 40px 64px; font: 15px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
  color: var(--fg); background: light-dark(#ffffff, #0d1117); }
main { max-width: 1400px; margin: 0 auto; }
h1 { font-size: 24px; margin: 0 0 4px; } h2 { font-size: 18px; margin: 40px 0 4px; } h3 { font-size: 16px; margin: 28px 0 4px; }
a { color: light-dark(#0969da, #4493f8); }
.meta, .summary { color: var(--muted); } .summary { max-width: 80ch; }
.chips { display: flex; flex-wrap: wrap; gap: 8px; margin: 16px 0; padding: 0; list-style: none; }
.chips li { padding: 2px 10px; border: 1px solid var(--line); border-radius: 999px; background: var(--chip); font-size: 13px; }
.chips b { font-weight: 600; }
figure { margin: 12px 0 0; overflow-x: auto; }
img { max-width: 100%; height: auto; border: 1px solid var(--line); border-radius: 10px; }
ol.steps { padding-left: 20px; max-width: 80ch; } ol.steps li { margin: 6px 0; } ol.steps span { color: var(--muted); }
]]

-- The page: the PR's title, summary and numbers, the walkthrough embed with its
-- steps in words, then every view, depth first, under its own heading.
local function page(meta, out, ticketUrl)
	local graph = tern.json.decode(tern.fs.read(out .. "/drawn.graph.json", 4194304))
	local manifest = tern.json.decode(tern.fs.read(out .. "/manifest.json", 1048576))
	local byView = {}
	for _, asset in manifest.assets or {} do
		byView[asset.view] = byView[asset.view] or {}
		table.insert(byView[asset.view], asset)
	end
	local html = {
		"<!doctype html><html><head><meta charset=\"utf-8\"><title>PR #" .. tostring(meta.number) .. " · PR Lens</title>",
		"<style>" .. STYLE .. "</style></head><body><main>",
		"<h1>#" .. tostring(meta.number) .. " · " .. esc(meta.title) .. "</h1>",
		'<p class="meta"><a href="' .. esc(meta.url) .. '">Open on GitHub</a>'
			.. (if ticketUrl then ' · <a href="' .. esc(ticketUrl) .. '">Linear ticket</a>' else "")
			.. " · " .. esc(meta.headRefName) .. " → " .. esc(meta.baseRefName) .. "</p>",
	}
	if graph.summary then table.insert(html, '<p class="summary">' .. esc(graph.summary) .. "</p>") end
	local stats = graph.stats or {}
	local chips = {}
	if stats.filesChanged then table.insert(chips, "<li><b>" .. tostring(stats.filesChanged) .. "</b> files</li>") end
	if stats.additions then table.insert(chips, "<li><b>+" .. tostring(stats.additions) .. "</b></li>") end
	if stats.deletions then table.insert(chips, "<li><b>−" .. tostring(stats.deletions) .. "</b></li>") end
	for _, chip in stats.chips or {} do
		table.insert(chips, "<li>" .. esc(chip.label) .. " <b>" .. esc(chip.value) .. "</b></li>")
	end
	if #chips > 0 then table.insert(html, '<ul class="chips">' .. table.concat(chips) .. "</ul>") end
	local steps = graph.walkthrough and graph.walkthrough.steps
	if manifest.walkthrough and #manifest.walkthrough > 0 then
		table.insert(html, "<h2>Walkthrough</h2><figure>" .. picture(manifest.walkthrough, "Walkthrough of " .. tostring(graph.title)) .. "</figure>")
		local items = {}
		for _, step in steps or {} do
			table.insert(items, "<li><b>" .. esc(step.heading) .. "</b><br><span>" .. esc(step.body) .. "</span></li>")
		end
		if #items > 0 then table.insert(html, '<ol class="steps">' .. table.concat(items) .. "</ol>") end
	end
	local function views(list, depth)
		for _, view in list or {} do
			local tag = if depth == 0 then "h2" else "h3"
			table.insert(html, "<" .. tag .. ">" .. esc(view.title or view.id) .. "</" .. tag .. ">")
			if view.summary then table.insert(html, '<p class="summary">' .. esc(view.summary) .. "</p>") end
			if byView[view.id] then
				table.insert(html, "<figure>" .. picture(byView[view.id], view.title or view.id) .. "</figure>")
			end
			views(view.children, depth + 1)
		end
	end
	if graph.views and #graph.views > 0 then
		views(graph.views, 0)
	else
		-- A document without views renders one diagram per lens.
		for view, assets in byView do
			table.insert(html, "<h2>" .. esc(view) .. "</h2><figure>" .. picture(assets, view) .. "</figure>")
		end
	end
	table.insert(html, "</main></body></html>")
	return table.concat(html, "\n")
end

-- done(pagePath, err, cx, meta); progress(text, cx) says what it's doing.
-- Pages are cached by the PR's head commit, so an unchanged PR opens instantly
-- and a new push gets fresh diagrams.
function M.diagrams(project, worktree, number, ticketUrl, progress, done)
	local meta, out, work
	-- A callback that raises still answers, so the canvas shows the error
	-- instead of waiting forever. `at` is the position of its cx argument.
	local function guarded(at, fn)
		return function(...)
			local ok, err = pcall(fn, ...)
			if ok then return end
			if work then pcall(tern.fs.remove, work) end
			if out then pcall(tern.fs.remove, out) end
			done(nil, "Visualize PR failed: " .. tostring(err), (select(at, ...)), meta)
		end
	end
	wt.pull_request_meta(project, number, guarded(3, function(found, err, cx)
		if not found then done(nil, err, cx); return end
		meta = found
		local root = tern.plugin.data .. "/pr-lens"
		local key = slug(project.name) .. "-" .. tostring(number) .. "-" .. string.sub(meta.headRefOid or "head", 1, 12)
		local index = root .. "/" .. key .. "/index.html"
		if tern.fs.exists(index) then done(index, nil, cx, meta); return end
		local omp = wt.find_executable("omp")
		if not omp then done(nil, "omp was not found", cx, meta); return end
		out, work = root .. "/" .. key, root .. "/" .. key .. ".work"
		tern.fs.mkdir(work)
		local function fail(text, failCx)
			tern.fs.remove(work)
			tern.fs.remove(out)
			done(nil, text, failCx, meta)
		end
		tern.fs.write(work .. "/pr.json", tern.json.encode(meta))

		local function render(renderCx)
			progress("Drawing the diagrams…", renderCx)
			local config = worktree.path .. "/.github/pr-lens.yml"
			local args = { "render", work .. "/graph.json", "--out", out, "--theme", "both" }
			-- The repository's own corrections, read from the checkout, never written.
			if tern.fs.exists(config) then
				table.insert(args, "--config"); table.insert(args, config)
			else
				table.insert(args, "--no-config")
			end
			runCli(omp, args, work, guarded(3, function(result, runErr, nextCx)
				if not result then fail(runErr, nextCx); return end
				if result.status ~= 0 or not tern.fs.exists(out .. "/manifest.json") then
					fail("PR Lens couldn't render the document:\n\n" .. output(result), nextCx)
					return
				end
				local ok, html = pcall(page, meta, out, ticketUrl)
				if not ok then fail("Couldn't build the page: " .. tostring(html), nextCx); return end
				tern.fs.write(index, html)
				tern.fs.remove(work)
				done(index, nil, nextCx, meta)
			end))
		end

		local function draft(attempt, failure, draftCx)
			progress(if attempt == 1 then "Drafting the PR Lens document with omp. This usually takes a few minutes."
				else "The validator found problems; omp is fixing them (attempt " .. tostring(attempt) .. " of " .. tostring(ATTEMPTS) .. ").", draftCx)
			local argv = { omp, "-p" }
			for _, flag in READ_ONLY do table.insert(argv, flag) end
			table.insert(argv, prompt(meta, work, worktree, ticketUrl, failure))
			-- omp may be a Bun script: its directory must be on PATH for `env bun`.
			local path = directory(omp) .. ":" .. (tern.getenv("PATH") or "/usr/bin:/bin")
			wt.spawn(argv, { cwd = worktree.path, timeout_ms = OMP_TIMEOUT_MS, env = { PATH = path } }, guarded(2, function(result, runCx, startErr)
				if not result then fail("Could not start omp: " .. tostring(startErr), runCx); return end
				if result.timed_out then fail("omp took longer than 10 minutes", runCx); return end
				local document = result.status == 0 and documentOf(result.stdout)
				if not document then
					fail("omp exited with status " .. tostring(result.status) .. " without a JSON document\n\n"
						.. tail(if result.stderr ~= "" then result.stderr else result.stdout, 12), runCx)
					return
				end
				local file = work .. "/graph-" .. tostring(attempt) .. ".json"
				tern.fs.write(file, document)
				tern.fs.write(work .. "/graph.json", document)
				progress("Checking the document with the PR Lens validator…", runCx)
				runCli(omp, { "validate", work .. "/graph.json" }, work, guarded(3, function(check, checkErr, checkCx)
					if not check then fail(checkErr, checkCx); return end
					if check.status == 0 then render(checkCx); return end
					if attempt >= ATTEMPTS then
						fail("The PR Lens document still fails validation after " .. tostring(ATTEMPTS) .. " attempts:\n\n" .. output(check), checkCx)
						return
					end
					draft(attempt + 1, { path = file, errors = output(check) }, checkCx)
				end))
			end))
		end

		progress("Fetching the pull request's diff…", cx)
		wt.pull_request_diff(meta.repo, number, work .. "/pr.diff", guarded(3, function(ok, diffErr, diffCx)
			if not ok then fail(diffErr, diffCx); return end
			draft(1, nil, diffCx)
		end))
	end))
end

return M
