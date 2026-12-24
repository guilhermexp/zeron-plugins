--!strict

local zeron = require("./zeron")("panel-widgets")

local hidden_store = zeron.store("hidden", {} :: { [string]: boolean })
local shared_hidden = ui.shared("panel_widgets.hidden", {} :: { [string]: boolean })
local ready_flag = ui.shared("panel_widgets.ready", false)
local save_req = ui.shared("panel_widgets.save_req", nil :: any)

local last_saved_n = 0

local function clone_flags(raw: any): { [string]: boolean }
	local out: { [string]: boolean } = {}
	if type(raw) == "table" then
		for k, v in raw do
			if type(k) == "string" and v == true then
				out[k] = true
			end
		end
	end
	return out
end

-- Hydrate shared state from persisted plugin store on load and external edits.
ui.effect(function()
	local from_store = clone_flags(hidden_store:get())
	if ready_flag:peek() ~= true then
		shared_hidden:set(from_store)
		ready_flag:set(true)
		return
	end
	local req = save_req:peek()
	local pending_n = if type(req) == "table" and type(req.n) == "number" then req.n else 0
	if pending_n <= last_saved_n then
		shared_hidden:set(from_store)
	end
end)

-- Persist toggles triggered inside the overridden panel home module.
ui.effect(function()
	local req = save_req:get()
	if type(req) ~= "table" or type(req.n) ~= "number" or req.n <= last_saved_n then
		return
	end
	last_saved_n = req.n
	hidden_store:set(clone_flags(req.hidden))
end)

ui.override { module = "@app/screens/panel/home", with = "./home" }
