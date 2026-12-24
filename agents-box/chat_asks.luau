-- Lane composers consume asks.tasks directly; both main and lane composers
-- consume asks.todos. Keep approvals, questions and queued messages native.
local original = require("@app-original/screens/chat/asks")
local store = ui.shared("plugin.agents-box.store", {})
local M = setmetatable({}, { __index = original })
local todo_mounts = {}

local function publish_todo_chats()
	local nextStore = table.clone(store:peek() or {})
	local copy = {}
	for k, id in pairs(todo_mounts) do
		copy[k] = id
	end
	nextStore.todo_chats = copy
	store:set(nextStore)
end

local function active_session_id(options)
	if type(options.session) == "function" then
		local s = options.session()
		if type(s) == "table" and type(s.id) == "string" and s.id ~= "" then
			return s.id
		end
		return nil
	end
	local id = options.id()
	return type(id) == "string" and id ~= "" and id or nil
end

local function merge_todos(session, native)
	local batch = (store:get() or {}).pi_todos
	if not session or type(batch) ~= "table" or type(batch.chats) ~= "table" then
		return native
	end
	local entry = batch.chats[session]
	if type(entry) ~= "table" or entry.override ~= true then
		return native
	end
	return entry.items or {}
end

function M.bind(options)
	local binding = original.bind(options)
	local is_lane = type(options.name) == "string" and string.sub(options.name, 1, 5) == "lane."
	local merge_tasks = nil
	if is_lane then
		merge_tasks = require("@app/screens/chat/lanes").with_box_tasks
	end
	local patch_tasks = is_lane and merge_tasks ~= nil and binding.tasks ~= nil
	local patch_todos = binding.todos ~= nil and type(options.id) == "function"
	if not patch_tasks and not patch_todos then
		return binding
	end
	local adapted = table.clone(binding)
	if patch_tasks then
		adapted.tasks = ui.computed(function()
			return merge_tasks(options.id(), binding.tasks:get())
		end)
	end
	if patch_todos then
		if ui.effect then
			local mount_key = tostring(binding)
			ui.effect(function()
				local valid = active_session_id(options)
				if todo_mounts[mount_key] ~= valid then
					todo_mounts[mount_key] = valid
					publish_todo_chats()
				end
			end)
			if ui.on_cleanup then
				ui.on_cleanup(function()
					if todo_mounts[mount_key] ~= nil then
						todo_mounts[mount_key] = nil
						publish_todo_chats()
					end
				end)
			end
		end
		adapted.todos = ui.computed(function()
			local session = active_session_id(options)
			if not session then
				return {}
			end
			return merge_todos(session, binding.todos:get())
		end)
	end
	return adapted
end

return M
