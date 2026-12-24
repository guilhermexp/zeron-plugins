--!strict

local original = require("@app-original/screens/chat/completions")
local sessions = require("@app/account/sessions")
local route = require("@app/screens/shell/route")
local Draft = require("@app/ds/draft_text")

local M: any = {}

local cfg_state = ui.shared("plugin.project-mentions.cfg", {
	format = "path_with_device",
	hide_temp = true,
	include_remote = true,
})

local function word(name: string): string
	local w = string.gsub(string.gsub(name, "[^%w%._:%-]+", "-"), "^%-+", "")
	w = string.gsub(w, "%-+$", "")
	return if w ~= "" then w else "project"
end

local function is_temp_path(path: string): boolean
	if string.match(path, "^/private/tmp/") or string.match(path, "^/tmp/") then
		return true
	end
	if string.find(path, "/.tmp/", 1, true) or string.find(path, "/.zeron/worktrees/", 1, true) then
		return true
	end
	return false
end

local function short_path(path: string): string
	local shortened = string.gsub(path, "^/Users/[^/]+/", "~/")
	return shortened
end

local function escape_label(s: string): string
	local clean = string.gsub(s, "[\r\n]+", " ")
	return (string.gsub(clean, "[\\%[%]`]", function(c: string): string
		return "\\" .. c
	end))
end

local function encode_target(s: string): string
	return (string.gsub(s, "[^%w%-%._~/:]", function(c: string): string
		return string.format("%%%02X", string.byte(c))
	end))
end

local function chip_link(name: string, target_path: string): string
	local bare = string.gsub(target_path, "/+$", "")
	local target = if bare == "" then "/" else encode_target(bare) .. "/"
	return `[{escape_label(name)}](zeron-file:{target})`
end

local function format_link(name: string, path: string, device_name: string?, is_here: boolean, fmt: string): string
	if fmt == "path_only" then
		return chip_link(name, path)
	elseif fmt == "name_and_path" then
		return "`" .. name .. "` (`" .. path .. "`)"
	else
		if is_here or not device_name or device_name == "" then
			return chip_link(name, path)
		end
		return chip_link(name, device_name .. ":" .. path)
	end
end

function M.bind(b: any): { [string]: any }
	local res = original.bind(b)
	local at_typed = ui.computed(function(): boolean
		return Draft.holds(b.text, "@")
	end)

	local function projects(): { any }
		local now = sessions.now:get()
		if type(now) ~= "table" then
			return {}
		end
		local cfg_raw = cfg_state:get()
		local cfg = if type(cfg_raw) == "table" then cfg_raw else {}
		local fmt = if type(cfg.format) == "string" and cfg.format ~= "" then cfg.format else "path_with_device"
		local hide_temp = cfg.hide_temp ~= false
		local include_remote = cfg.include_remote ~= false

		local devices: { [string]: { name: string?, here: boolean, online: boolean } } = {}
		for _, d in if type(now.devices) == "table" then now.devices else {} do
			if type(d) == "table" and type(d.id) == "string" then
				devices[d.id] = {
					name = if type(d.name) == "string" and d.name ~= "" then d.name else nil,
					here = d.here == true,
					online = d.online ~= false,
				}
			end
		end

		local seen: { [string]: boolean } = {}
		local entries: { any } = {}
		for _, p in if type(now.projects) == "table" then now.projects else {} do
			if type(p) == "table" and type(p.name) == "string" and p.name ~= "" and type(p.path) == "string" and p.path ~= "" then
				local dev_id = if type(p.device) == "string" then p.device else ""
				local dev = if dev_id ~= "" then devices[dev_id] else nil
				local is_here = if dev then dev.here else false
				local is_online = if dev then dev.online else false
				local dev_name = if dev then dev.name else nil
				local dedup_key = dev_id .. "|" .. p.path
				local skip_temp = hide_temp and is_temp_path(p.path)
				local skip_remote = not is_here and not include_remote
				if not seen[dedup_key] and not skip_temp and not skip_remote then
					seen[dedup_key] = true
					table.insert(entries, {
						id = if type(p.id) == "string" then p.id else dedup_key,
						name = p.name,
						path = p.path,
						device_id = dev_id,
						device_name = dev_name,
						here = is_here,
						online = is_online,
					})
				end
			end
		end

		table.sort(entries, function(a: any, c: any): boolean
			if a.here ~= c.here then
				return a.here
			end
			if a.online ~= c.online then
				return a.online
			end
			local an, cn = string.lower(a.name), string.lower(c.name)
			if an ~= cn then
				return an < cn
			end
			return string.lower(a.path) < string.lower(c.path)
		end)

		local counts: { [string]: number } = {}
		for _, e in entries do
			local base = word(e.name)
			counts[base] = (counts[base] or 0) + 1
		end

		local used_values: { [string]: number } = {}
		local out: { any } = {}
		for _, e in entries do
			local base = word(e.name)
			local val = base
			if (counts[base] or 0) > 1 and e.device_name then
				val = base .. "-" .. word(e.device_name)
			end
			local seen_n = used_values[val]
			if seen_n then
				used_values[val] = seen_n + 1
				val = val .. "-" .. tostring(seen_n + 1)
			else
				used_values[val] = 1
			end
			local l: any = nil
			local ok_look, found_look = pcall(route.look, e.id)
			if ok_look and type(found_look) == "table" then
				l = found_look
			else
				local ok_hue, found_hue = pcall(route.hue, e.id)
				l = { hue = if ok_hue then found_hue else nil }
			end
			local display_path = short_path(e.path)
			local detail = if e.here
				then display_path
				elseif e.device_name then e.device_name .. " · " .. display_path
				else display_path
			table.insert(out, {
				section = "projects",
				value = val,
				label = e.name,
				detail = detail,
				dir = true,
				file = false,
				tile = {
					label = e.name,
					hue = l.hue,
					src = l.src,
					emoji = l.emoji,
					project = e.id,
				},
				icon = "folder",
				link = format_link(e.name, e.path, e.device_name, e.here, fmt),
			})
		end
		return out
	end

	local orig_lists = res.lists
	local wrapped_lists = ui.computed(function(): any
		local base = if orig_lists and orig_lists.get then orig_lists:get() else orig_lists
		local given = if type(base) == "table" then table.clone(base) else { ["@"] = {}, ["/"] = {}, ["$"] = {} }
		if not at_typed:get() then
			return given
		end
		local orig_at = if type(given["@"]) == "table" then given["@"] else {}
		local proj_items = projects()
		if #proj_items == 0 then
			return given
		end
		local at: { any } = {}
		local inserted = false
		for _, item in orig_at do
			local sec = if type(item) == "table" then item.section else nil
			if not inserted and sec ~= "files" then
				for _, p in proj_items do
					table.insert(at, p)
				end
				inserted = true
			end
			table.insert(at, item)
		end
		if not inserted then
			for _, p in proj_items do
				table.insert(at, p)
			end
		end
		given["@"] = at
		return given
	end)

	local sections = if type(res.sections) == "table" then table.clone(res.sections) else {}
	local at_sections: { any } = {}
	local inserted_section = false
	for _, s in if type(sections["@"]) == "table" then sections["@"] else {} do
		table.insert(at_sections, s)
		if type(s) == "table" and s.id == "files" then
			table.insert(at_sections, { id = "projects", label = "Projects" })
			inserted_section = true
		end
	end
	if not inserted_section then
		table.insert(at_sections, { id = "projects", label = "Projects" })
	end
	sections["@"] = at_sections

	local out = table.clone(res)
	out.lists = wrapped_lists
	out.sections = sections
	return out
end

M.agent_of = original.agent_of
setmetatable(M, { __index = original })

return M
