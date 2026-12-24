--!strict

local zeron = require("./zeron")("project-mentions")

local format_setting = zeron.setting("format")
local hide_temp_setting = zeron.setting("hide_temp")
local include_remote_setting = zeron.setting("include_remote")

local cfg_out = ui.shared("plugin.project-mentions.cfg", {
	format = "path_with_device",
	hide_temp = true,
	include_remote = true,
})

ui.effect(function()
	local raw_fmt = format_setting:get()
	local raw_hide = hide_temp_setting:get()
	local raw_remote = include_remote_setting:get()
	cfg_out:set {
		format = if type(raw_fmt) == "string" and raw_fmt ~= "" then raw_fmt else "path_with_device",
		hide_temp = raw_hide ~= false,
		include_remote = raw_remote ~= false,
	}
end)

ui.override { module = "@app/screens/chat/completions", with = "./completions" }
