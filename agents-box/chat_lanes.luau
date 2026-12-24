-- Adapt the existing chat-input data source. Zeron owns the tray, labels, clock,
-- status icons and all of its own tasks, including input and stop operations.
local original = require("@app-original/screens/chat/lanes")
local store = ui.shared("plugin.agents-box.store", {})
local M = setmetatable({}, { __index = original, __newindex = original })

-- Exchange only IDs, exact Zeron links and states. A host is not a parent:
-- the launcher, not whichever chat happens to be selected, owns a task.
local function send(key, value)
	local nextStore = table.clone(store:peek() or {})
	nextStore[key] = value
	store:set(nextStore)
end

-- Local processes and actual child agents use separate native trays.
local function piAgent(ref)
	return string.match(ref, "^agentsbox:pi%-subagent/") ~= nil
end

local function localPi(ref)
	return piAgent(ref) or string.sub(ref, 1, 13) == "agentsbox:pi/"
end

if ui.effect then
	local sessions = require("@account/sessions")
	local generation, previous = 0, ""
	local last = {}
	ui.effect(function()
		local now = sessions.now:get()
		local batch = (store:get() or {}).live_tasks
		if not batch or type(batch.chats) ~= "table" then return end
		local box, rows, ids, keys, seen = nil, {}, {}, {}, {}
		for _, d in ipairs(now.devices or {}) do
			if d.name == "agents-us/Box-Dev" and d.online then box = d.id end
		end
		local function add(id, state, kind, ref, project, created)
			if seen[ref] then return end
			seen[ref] = true
			ids[id] = true
			table.insert(keys, id .. "|" .. state .. "|" .. ref)
			table.insert(rows, {chat=id, state=state, kind=kind, ref=ref, project=project, created=created})
		end
		local function visit(c)
			if not box or c.device ~= box then return end
			if c.status == "working" or c.status == "input" or c.status == "waiting" then
				last[c.id] = os.time()
				add(c.id, c.status == "input" and "input" or "working", "agent", "agent/" .. c.id)
			elseif last[c.id] and os.time() - last[c.id] < 120 then
				add(c.id, "ended", "agent", "agent/" .. c.id)
			else
				last[c.id] = nil
			end
		end
		for _, c in ipairs(now.chats or {}) do visit(c) end
		for _, children in pairs(now.children or {}) do
			for _, c in ipairs(children) do visit(c) end
		end
		if os.time() - batch.at <= 60 then
			for chat, tasks in pairs(batch.chats) do
				for _, row in ipairs(tasks) do
					-- Local Pi output belongs exclusively to the launcher's composer.
					if row.origin == chat and not localPi(row.id) then
						local ref = string.sub(row.id, 11)
						add(chat, row.waiting and "input" or "working", string.match(ref, "^[^/]+"), ref, row.name, row.created)
					end
				end
			end
		end
		table.sort(keys)
		local key = table.concat(keys, ";") .. ":" .. tostring(batch.at)
		if key == previous then return end
		previous, generation = key, generation + 1
		local mine, pending = generation, 0
		local links = {}
		for _ in pairs(ids) do pending = pending + 1 end
		local function flush()
			if pending ~= 0 or generation ~= mine then return end
			local valid = {}
			for _, row in ipairs(rows) do
				if links[row.chat] then
					row.workspace = links[row.chat]
					table.insert(valid, row)
				end
			end
			send("bridge", {at=os.time(), rows=valid})
		end
		ui.after(0, function()
			if pending == 0 then flush() return end
			for id in pairs(ids) do
				local function done(link)
					if type(link) == "string" then
						local chat, ws = string.match(link, "^zeron://open/chat/([%w%-]+)%?workspace=(%x+)$")
						if chat == id and #ws == 16 then links[id] = ws end
					end
					pending = pending - 1
					flush()
				end
				sessions.link(id):after(done, function() done(nil) end)
			end
		end)
	end)
end

local function current(session)
	local batch = (store:get() or {}).live_tasks
	if not session or type(batch) ~= "table" or type(batch.at) ~= "number"
		or os.time() - batch.at > 60 or type(batch.chats) ~= "table" then
		return {}
	end
	return batch.chats[session] or {}
end

-- The original module owns mutable callbacks (notably opener). Forward those
-- unchanged; do not modify its functions in place on a hot reload.
local function with_box_tasks(session, native)
	local rows = current(session)
	local out = table.clone(native)
	local seen, first = {}, #out + 1
	for i, task in ipairs(out) do
		if task.ended then
			first = i
			break
		end
		seen[task.id] = true
	end
	for _, row in ipairs(rows) do
		local localAgent = piAgent(row.id)
		local belongs = not localPi(row.id) or row.origin == session
		if belongs and not seen[row.id] and not seen["chat:" .. (row.child or row.origin)] then
			local task = {
				id = row.id, kind = (localAgent or row.interactive) and "agent" or "process",
				name = row.name, detail = row.detail,
				since = row.since, stops = false, state = row.waiting and "waiting" or nil,
			}
			if task.kind == "process" then
				-- Zeron 0.3.33 counts and times falsy ended values. Only nil
				-- draws Stop for processes, even when stops is false.
				task.ended = false
			end
			table.insert(out, first, task)
			first = first + 1
			seen[row.id] = true
		end
	end
	return out
end

rawset(M, "with_box_tasks", with_box_tasks)
rawset(M, "tasks", function(session)
	return with_box_tasks(session, original.tasks(session))
end)

rawset(M, "open_task", function(session, ref)
	if string.sub(ref, 1, 10) ~= "agentsbox:" then
		return original.open_task(session, ref)
	end
	for _, row in ipairs(current(session)) do
		if row.id == ref then
			if piAgent(ref) and row.origin == session then
				-- Pi has no Zeron lane ref. Only show verified local metadata.
				local elapsed = require("@ds/status").elapsed(math.max(0, os.time() - row.since))
				require("@ds").toast.show {title = row.name .. " · Pi · " .. elapsed}
			end
			if localPi(ref) then return end
			if row.origin ~= session then
				return original.open_task(session, "chat:" .. (row.child or row.origin))
			end
			if row.interactive then
				require("@app/screens/shell/view").set_files(true)
			else
				send("open_activity", {chat=session, ref=string.sub(ref, 11), at=os.time()})
			end
			return
		end
	end
end)

return M
