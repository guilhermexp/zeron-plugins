ui.override { module = "@app/screens/chat/lanes", with = "./chat_lanes" }
ui.override { module = "@app/screens/chat/asks", with = "./chat_asks" }

-- The Box tab is a terminal, and plugin tabs draw nodes, so it lives in the
-- panel's tab module. Zeron applies one replacement of that module, and Herdr
-- Workers owns it: this plugin asks for the tab in its own
-- store (`view_request`), and Herdr Workers' module opens it and confirms
-- (`view_shown`). The list and the pill need nothing from Herdr Workers.

ui.override { module = "@app/screens/chat/session", with = "./pi_view_session" }
ui.override { module = "@app/screens/chat/lane_tab", with = "./pi_view_lane_tab" }

local zeron = require("./zeron")("agents-box")

local panel_vis_live = ui.shared("panel_widgets.hidden", {} :: any)
local panel_vis_store = ui.shared("plugin.panel-widgets.store", {} :: any)
local function panel_widget_visible(widget_id: string): boolean
	local live = panel_vis_live:get()
	if type(live) == "table" and live[widget_id] ~= nil then
		return live[widget_id] ~= true
	end
	local st = panel_vis_store:get()
	local hidden = if type(st) == "table" and type(st.hidden) == "table" then st.hidden else nil
	return not (hidden ~= nil and hidden[widget_id] == true)
end
local PiHistory = require("./pi_history")
-- Kept separate from live_tasks: no Pi metadata enters the remote bridge.
local stream = zeron.store("pi_stream", nil)
local piTodos = zeron.store("pi_todos", nil)
local todoChats = zeron.store("todo_chats", nil)
local TODOS_EVERY_MS = 2000
local todoBusy, todoKey, todoIdsKey = false, "", ""
local function activeTodoChats(): { string }
	local out, seen = {}, {}
	local function add(id: any)
		if type(id) == "string" and id ~= "" and not seen[id] then
			seen[id] = true
			table.insert(out, id)
		end
	end
	local page = zeron.read("session")
	if type(page) == "string" then
		add(page)
	elseif type(page) == "table" then
		add(page.id)
	end
	local route = zeron.read("route")
	if type(route) == "table" and route.name == "session" then
		add(route.session)
	end
	local mounted = todoChats:peek()
	if type(mounted) == "table" then
		for _, id in pairs(mounted) do
			add(id)
		end
	end
	table.sort(out)
	return out
end
local function refreshTodos()
	if todoBusy then return end
	local ids = activeTodoChats()
	if #ids == 0 then return end
	todoBusy = true
	zeron.service():call("read_todos", { chats = ids }):after(function(r: any)
		todoBusy = false
		local chats = if type(r) == "table" and type(r.chats) == "table" then r.chats else {}
		local chatKeys = {}
		for cid in pairs(chats) do
			table.insert(chatKeys, cid)
		end
		table.sort(chatKeys)
		local parts = {}
		for _, cid in ipairs(chatKeys) do
			local entry = chats[cid]
			local rowParts = {}
			if type(entry) == "table" and type(entry.items) == "table" then
				for _, item in ipairs(entry.items) do
					table.insert(rowParts, tostring(item.id or "") .. ":" .. tostring(item.state or "") .. ":" .. tostring(item.text or ""))
				end
			end
			table.insert(parts, cid .. "=" .. tostring(type(entry) == "table" and entry.override == true) .. "[" .. table.concat(rowParts, "|") .. "]")
		end
		local key = table.concat(parts, ";")
		if key ~= todoKey then
			todoKey = key
			piTodos:set({ chats = chats })
		end
	end, function(err: any)
		todoBusy = false
		print(`agents-box: read_todos: {zeron.reason(err)}: {err}`)
	end)
end
local historyKey, lastStream = "", 0
local function publishStream(records)
    local now = os.time()
    local keys = {}
    for _, r in ipairs(records or {}) do
        table.insert(keys, table.concat({ r.chat, r.id, r.kind, r.label or "",
            tostring(r.count), tostring(r.active), tostring(r.finished), tostring(r.failed) }, "|"))
    end
    local key = table.concat(keys, ";")
    if key ~= historyKey or now - lastStream >= 20 then
        stream:set({at=now, chats=PiHistory.index(records)})
        historyKey, lastStream = key, now
    end
end
local PanelHome = require("@ds/panel_home")
local SessionRow = require("@ds/session_row")

-- Each agent's mark, as Zeron names harnesses (ds/mark). In a plugin, ds/mark
-- reads `assets/icons/<file>` from this plugin's folder, so the files ship
-- here (copied from Zeron's own). ds/mark has no OMP: its one-ink slot
-- `hermes` is unused by these agents, and this plugin's `hermes-mark.svg` is
-- OMP's own icon, tinted like text.
local MARKS = { claude = "claude", codex = "openai", opencode = "opencode", pi = "pi", omp = "hermes" }
-- The backend's states as the panel draws them; `idle` draws no mark.
local STATES = { working = "working", blocked = "input" }
-- Those counted in a chat's native sidebar indicator.
local RUNNING = { working = true, blocked = true }
-- How often every chat's box sessions are asked for while the window shows
-- (each ask runs the backend once; the backend caches the box for 20 s).
local EVERY_MS = 5000
-- This many failed asks in a row (about 15 s) and the last list is no longer believed.
local FAILURES_TO_STALE = 3

-- Every chat's box sessions (each with its `parent`), for the Box part and the pills.
local sessions = ui.state("agents_box.all", {} :: { any })
-- The list outlived its source: no pills and no state marks, rows still listed to open.
local stale = ui.state("agents_box.stale", false)
local activity = ui.state("agents_box.activity", {} :: { any })
-- A small, expiring snapshot for the native chat task list. Keep credentials,
-- commands, logs, remote IDs and completed work out of the composer's text.
local live = zeron.store("live_tasks", nil)
local previous, written = "", 0
-- A Shipyard tab can cover the Zeron window for the whole duration of a job.
-- Continue the same expiring stream while there is work for that other UI.
local following = false
local function publish(rows, interactive)
	local grouped, keys = {}, {}
	local function add(chat, item)
		if type(chat) ~= "string" or chat == "" then return end
		grouped[chat] = grouped[chat] or {}
		table.insert(grouped[chat], item)
		table.insert(keys, `{chat}|{item.id}|{item.name}|{item.detail}|{item.since}|{item.waiting}`)
	end
	for _, row in rows do
		if row.status == "working" and type(row.origin) == "string" then
			if row.kind == "pi-subagent" or row.kind == "pi" then
				-- A sidechat owns its local work even when the host is visible.
				add(row.origin, { id = "agentsbox:" .. row.id, origin = row.origin,
					name = row.title or "Pi", detail = "Pi", since = row.started })
			else
				local name = string.match(row.project, "[^/]+$") or row.project
				for i, chat in row.chats or {} do
					add(chat, { id = "agentsbox:" .. row.id, origin = row.origin, name = name,
						detail = row.agent, since = row.started, child = row.chats[i-1] })
				end
			end
		end
	end
	for _, s in interactive do
		if RUNNING[s.status] then
			add(s.parent, { id = "agentsbox:session/" .. s.session, origin = s.parent,
				name = s.session, detail = s.agent_label, since = s.at or s.created,
				created=s.created, interactive = true, waiting = s.status == "blocked" })
		end
	end
	following = next(grouped) ~= nil
	local key = "live:" .. table.concat(keys, ";")
	if key ~= previous or os.time() - written >= 20 then
		live:set({ at = os.time(), chats = grouped })
		previous, written = key, os.time()
	end
end

-- The native adapter supplies real chat links. Publishing is independent
-- of the read-only status call and cannot prevent terminal attachment.
local linkedAgents = ui.state("agents_box.linked", {} :: { any })
local bridge = zeron.store("bridge", nil)
local openActivity = zeron.store("open_activity", nil)
local opening = openActivity:peek()
local sentAt, sending, activeBridge = 0, false, false
local function refreshBridge()
	local packet = bridge:peek()
	if sending or not packet or type(packet.rows) ~= "table" then return end
	if os.time() - packet.at > 50 then
		linkedAgents:set({})
		return
	end
	if packet.at <= sentAt then return end
	if #packet.rows == 0 and not activeBridge then return end
	sending = true
	zeron.service():call("sync_links", {rows=packet.rows}):after(function(result)
		sentAt, sending, activeBridge = packet.at, false, result.count > 0
		linkedAgents:set(result.agents or {})
	end, function(err)
		sending = false
		linkedAgents:set({})
		print("agents-box: sync_links: " .. zeron.reason(err))
	end)
end

ui.effect(function()
	local req = openActivity:get()
	if not req or (opening and opening.at == req.at and opening.ref == req.ref) then return end
	opening = req
	if os.time() - req.at > 5 then return end
	zeron.service():call("open_activity", {chat=req.chat,ref=req.ref}):after(function() end, function(err)
		zeron.toast(zeron.s("box.open_failed", { reason = zeron.reason(err) }))
	end)
end)

local busy = false
local failures = 0
local function refresh()
	refreshBridge()
	if busy then return end
	busy = true
	zeron.service():call("list_sessions", {}):after(function(r: any)
		busy = false
		failures = 0
		stale:set(false)
		activity:set(r.activity or {})
		sessions:set(r.sessions or {})
		publish(r.activity or {}, r.sessions or {})
		publishStream(r.pi_stream)
	end, function(err: any)
		busy = false
		failures += 1
		if failures >= FAILURES_TO_STALE then
			stale:set(true)
			publish({}, {})
			publishStream({})
		end
		print(`agents-box: list_sessions: {zeron.reason(err)}: {err}`)
	end)
end
local function refreshIfNeeded()
	if zeron.window(true).shown or following then
		refresh()
	elseif activeBridge then
		-- Carry the final empty batch across after the last task finishes.
		refreshBridge()
	end
end
ui.effect(function()
	local shown = zeron.window().shown
	if shown or written == 0 then refresh() end
	ui.on_cleanup(ui.every(EVERY_MS, refreshIfNeeded))
end)
ui.effect(function()
	local _ = todoChats:get()
	local _page = zeron.read("session")
	local _route = zeron.read("route")
	local key = table.concat(activeTodoChats(), ",")
	if key ~= todoIdsKey then
		todoIdsKey = key
		if zeron.window().shown or todoIdsKey ~= "" then refreshTodos() end
	end
end)
ui.effect(function()
	local shown = zeron.window().shown
	if shown or todoIdsKey == "" then refreshTodos() end
	ui.on_cleanup(ui.every(TODOS_EVERY_MS, function()
		if zeron.window(true).shown then refreshTodos() end
	end))
end)
-- Count agents on the owning conversation, never background processes.
local running = ui.computed(function(): { [string]: number }
	local out = {}
	if stale:get() then
		return out
	end
	local counted = {}
	for _, row in activity:get() do
		if row.kind == "pi-subagent" and row.status == "working" and row.origin and not counted[row.id] then
			out[row.origin] = (out[row.origin] or 0) + 1
			counted[row.id] = true
		end
	end
	for _, s in sessions:get() do
		if RUNNING[s.status] then
			out[s.parent] = (out[s.parent] or 0) + 1
		end
	end
	return out
end)

-- A Box viewer for a chat, asked for in the plugin's store; Herdr Workers'
-- panel module opens it and writes back the request's `seq` as `view_shown`.
-- No confirmation in 3 s: nobody opened it (Herdr Workers off), so say so.
local views = zeron.store("view_request", nil)
local shown = zeron.store("view_shown", nil)
local sent = 0
local function show_viewer(viewer: any)
	if type(viewer) ~= "table" or type(viewer.chat) ~= "string" or type(viewer.command) ~= "string" then
		return
	end
	sent += 1
	local seq = `{os.time()}:{os.clock()}:{sent}`
	views:set({
		seq = seq, chat = viewer.chat, session = viewer.session, command = viewer.command, activate = true,
		-- "herdr": the session is a tab of Herdr's "☁ agents-us" workspace, so the
		-- panel brings its Herdr viewer; "box": no Herdr, the panel's own Box tab.
		kind = viewer.kind,
	})
	ui.after(3000, function()
		if shown:peek() ~= seq then
			zeron.toast(zeron.s("box.needs_herdr"))
		end
	end)
end

-- A chat's sidebar row: active Pi children and Box sessions, beside Zeron's
-- own pills. Only the sidebar's: the panel home's lane rows have a
-- `.session-title` too, but there `session` is the page's chat.
zeron.place { at = "#sidebar >> .session-title", after = function(): Node
	local session = zeron.context("session")
	if not session or type(session.id) ~= "string" then
		return ui.div {}
	end
	local id = session.id
	return SessionRow.subagents(function(): number
		return running:get()[id] or 0
	end)
end }

-- The panel home's Box part, a list of its own: the chat's box sessions, a
-- row each, opening the chat's Box tab on it.
local function boxLanes(childOnly: boolean): Node
	local session = zeron.context("session")
	local hasSession = session and type(session.id) == "string"
	if childOnly and hasSession or not childOnly and not hasSession then return ui.div {} end
	local open = ui.use_state(true)
	local whole = ui.use_state(false)

	local lanes = ui.computed(function(): { any }
		local out = {}
		local unknown = stale:get()
		-- A child opened by deep link has a route ID but no top-level
		-- session in the panel. Never substitute the host or last chat.
		local route = zeron.context("route")
		local chat = if childOnly then route.session else session.id
		if type(chat) ~= "string" then return out end
		-- Native Zeron agents already have their own task and count. Only
		-- expose the return trip in the existing Box list of their own chat.
		for _, row in linkedAgents:get() do
			if row.chat == chat and not unknown then
				local agent = if row.agent == "claude-code" then "claude" else row.agent
				table.insert(out, {
					id = "agent/" .. chat, title = row.project, linked = true, chat = chat,
					status = row.state, agent = MARKS[agent], detail = "agents-us",
				})
			end
		end
		-- Background rows have no opener. Keep the remote link in the
		-- existing Box list, exclusively in the launching chat.
		for _, row in activity:get() do
			if not unknown and row.origin == chat and row.kind ~= "pi" and row.kind ~= "pi-subagent" and row.status == "working" then
				table.insert(out, {
					id = row.id, chat = chat, title = row.project, linked = true,
					status = "working", detail = row.agent, at = row.started,
				})
			end
		end
		for _, s in sessions:get() do
			if s.parent ~= chat then
				continue
			end
			table.insert(out, {
				id = s.session, chat = chat,
				title = s.title or s.session,
				status = if unknown then nil else STATES[s.status],
				agent = MARKS[s.agent],
				at = s.at,
				created = s.created,
				detail = `{s.agent_label} · {s.name}`,
			})
		end
		return out
	end)

	return ui.show(function(): boolean
		return panel_widget_visible("agents-box") and #lanes:get() > 0
	end, PanelHome.Lanes {
		id = "agents-box-lanes",
		list = "agents-box-lane-list",
		label = zeron.t("box.title"),
		-- Non-compact, so each row draws its second line (`<agent> · <location>`).
		view = function() return { compact = false } end,
		open = function(): boolean
			return open:get()
		end,
		on_toggle = function()
			open:set(not open:peek())
		end,
		group_open = function(): boolean
			return true
		end,
		on_group_toggle = function() end,
		expanded = function(): boolean
			return whole:get()
		end,
		on_expand = function(_key: string, all: boolean)
			whole:set(all)
		end,
		flat = true,
		working_first = function(): boolean
			return true
		end,
		items = function(): { any }
			return lanes:get()
		end,
		name = function(l: any): string
			return zeron.s("box.open", { title = l.title })
		end,
		on_open = function(l: any)
			if l.linked then
				zeron.service():call("open_activity", {chat=l.chat,ref=l.id}):after(function() end, function(err)
					zeron.toast(zeron.s("box.open_failed", { reason = zeron.reason(err) }))
				end)
				return
			end
			zeron.service():call("open_session", { chat = l.chat, session = l.id }):after(function(r: any)
				show_viewer(r.viewer)
				refresh()
			end, function(err: any)
				zeron.toast(zeron.s("box.open_failed", { reason = zeron.reason(err) }))
			end)
		end,
	})
end

zeron.place { at = "#panel-home-lanes", after = function(): Node return boxLanes(false) end }
zeron.place { at = "#panel-home-open", after = function(): Node return boxLanes(true) end }
