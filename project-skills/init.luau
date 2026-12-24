--!strict

local zeron = require("./zeron")("project-skills")
local PanelHome = require("@ds/panel_home")
local IconButton = require("@ds/icon_button").IconButton
local Icon = require("@ds/icon")
local TextField = require("@ds/text_field")
local Tooltip = require("@ds/tooltip")
local Markdown = require("@ds/markdown")
local Segmented = require("@ds/segmented")
local CodeEditor = require("@ds/code_editor")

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

local TAB_KIND = "skills"
local TAB_KEY = "project-skills"
local REFRESH_MS = 45000
local MIN_COUNT_REFETCH_S = 10
local MIN_SCAN_REFETCH_S = 3

local MONTHS_PT = {
	"jan",
	"fev",
	"mar",
	"abr",
	"mai",
	"jun",
	"jul",
	"ago",
	"set",
	"out",
	"nov",
	"dez",
}

type Target = {
	key: string,
	device: string?,
	project_path: string?,
	cwd: string?,
	project_name: string?,
}

type ScanError = {
	reason: string,
	message: string,
}

local counts = ui.state("project_skills.counts", {} :: { [string]: any })
local scans = ui.state("project_skills.scans", {} :: { [string]: any })
local errors = ui.state("project_skills.errors", {} :: { [string]: ScanError })
local scanning = ui.state("project_skills.scanning", {} :: { [string]: boolean })
local counting = ui.state("project_skills.counting", {} :: { [string]: boolean })

local docs = ui.state("project_skills.docs", {} :: { [string]: any })
local doc_errors = ui.state("project_skills.doc_errors", {} :: { [string]: ScanError })
local doc_loading = ui.state("project_skills.doc_loading", {} :: { [string]: boolean })

local count_in_flight: { [string]: boolean } = {}
local scan_in_flight: { [string]: boolean } = {}
local doc_in_flight: { [string]: boolean } = {}
local last_count_at: { [string]: number } = {}
local last_scan_at: { [string]: number } = {}
local active_tab_target: Target? = nil

local function copy_map(src: { [string]: any }): { [string]: any }
	local out: { [string]: any } = {}
	for k, v in src do
		out[k] = v
	end
	return out
end

local function set_map_value(state: any, key: string, value: any)
	local next_map = copy_map(state:peek())
	next_map[key] = value
	state:set(next_map)
end

local function target_key(device: string?, project_path: string?, cwd: string?): string
	local dev = device or ""
	local root = project_path or cwd or ""
	return `{dev}|{root}`
end

local function path_basename(p: string?): string?
	if p == nil or p == "" then
		return nil
	end
	local trimmed = string.gsub(p, "/+$", "")
	if trimmed == "" then
		return p
	end
	return string.match(trimmed, "([^/]+)$") or trimmed
end

local function resolve_target(session: any, projects: any): Target?
	if type(session) ~= "table" then
		return nil
	end
	local device = if type(session.device) == "string" and session.device ~= "" then session.device else nil
	local cwd = if type(session.cwd) == "string" and session.cwd ~= "" then session.cwd else nil
	local project_path: string? = nil
	local project_name: string? = nil

	if type(session.project) == "string" and session.project ~= "" and type(projects) == "table" then
		local proj = projects[session.project]
		if type(proj) == "table" then
			if type(proj.path) == "string" and proj.path ~= "" then
				project_path = proj.path
			end
			if type(proj.name) == "string" and proj.name ~= "" then
				project_name = proj.name
			end
		end
	end

	if project_path == nil and cwd == nil then
		return nil
	end
	if project_name == nil then
		project_name = path_basename(project_path or cwd)
	end

	return {
		key = target_key(device, project_path, cwd),
		device = device,
		project_path = project_path,
		cwd = cwd,
		project_name = project_name,
	}
end

local function fetch_count(device: string?, project_path: string?, cwd: string?, force: boolean?)
	if (project_path == nil or project_path == "") and (cwd == nil or cwd == "") then
		return
	end
	local key = target_key(device, project_path, cwd)
	if count_in_flight[key] then
		return
	end
	local now = os.time()
	if not force and now - (last_count_at[key] or 0) < MIN_COUNT_REFETCH_S then
		return
	end

	count_in_flight[key] = true
	last_count_at[key] = now
	set_map_value(counting, key, true)

	local svc_device = if device ~= nil and device ~= "" then device else nil
	local call = zeron.service(svc_device):call("count", {
		project_path = project_path,
		cwd = cwd,
	}, { timeout = 10 })

	call:after(function(reply: any)
		count_in_flight[key] = nil
		set_map_value(counting, key, nil)
		if type(reply) == "table" then
			set_map_value(counts, key, reply)
			set_map_value(errors, key, nil)
		end
	end, function(err: any)
		count_in_flight[key] = nil
		set_map_value(counting, key, nil)
		if counts:peek()[key] == nil and scans:peek()[key] == nil then
			set_map_value(errors, key, {
				reason = tostring(zeron.reason(err) or ""),
				message = tostring(err),
			})
		end
	end)
end

local function fetch_scan(device: string?, project_path: string?, cwd: string?, force: boolean?)
	if (project_path == nil or project_path == "") and (cwd == nil or cwd == "") then
		return
	end
	local key = target_key(device, project_path, cwd)
	if scan_in_flight[key] then
		return
	end
	local now = os.time()
	if not force and now - (last_scan_at[key] or 0) < MIN_SCAN_REFETCH_S then
		return
	end

	scan_in_flight[key] = true
	last_scan_at[key] = now
	set_map_value(scanning, key, true)

	local svc_device = if device ~= nil and device ~= "" then device else nil
	local call = zeron.service(svc_device):call("scan", {
		project_path = project_path,
		cwd = cwd,
		force = force == true,
	}, { timeout = 30 })

	call:after(function(reply: any)
		scan_in_flight[key] = nil
		set_map_value(scanning, key, nil)
		if type(reply) == "table" then
			set_map_value(scans, key, reply)
			set_map_value(counts, key, {
				project_root = reply.project_root,
				total_skills = reply.total_skills,
				count_only = true,
				skills = reply.skills,
			})
			set_map_value(errors, key, nil)
		end
	end, function(err: any)
		scan_in_flight[key] = nil
		set_map_value(scanning, key, nil)
		if scans:peek()[key] == nil and counts:peek()[key] == nil then
			set_map_value(errors, key, {
				reason = tostring(zeron.reason(err) or ""),
				message = tostring(err),
			})
		end
	end)
end

local function fetch_doc(device: string?, project_path: string?, cwd: string?, skill_id: string, force: boolean?)
	if ((project_path == nil or project_path == "") and (cwd == nil or cwd == "")) or skill_id == "" then
		return
	end
	local doc_key = `{target_key(device, project_path, cwd)}|{skill_id}`
	if doc_in_flight[doc_key] then
		return
	end
	if not force and docs:peek()[doc_key] ~= nil then
		return
	end

	doc_in_flight[doc_key] = true
	set_map_value(doc_loading, doc_key, true)

	local svc_device = if device ~= nil and device ~= "" then device else nil
	local call = zeron.service(svc_device):call("read", {
		project_path = project_path,
		cwd = cwd,
		skill_id = skill_id,
	}, { timeout = 10 })

	call:after(function(reply: any)
		doc_in_flight[doc_key] = nil
		set_map_value(doc_loading, doc_key, nil)
		if type(reply) == "table" then
			set_map_value(docs, doc_key, reply)
			set_map_value(doc_errors, doc_key, nil)
		end
	end, function(err: any)
		doc_in_flight[doc_key] = nil
		set_map_value(doc_loading, doc_key, nil)
		if docs:peek()[doc_key] == nil then
			set_map_value(doc_errors, doc_key, {
				reason = tostring(zeron.reason(err) or ""),
				message = tostring(err),
			})
		end
	end)
end

local function on_turn_event()
	local tgt = active_tab_target
	if tgt == nil then
		return
	end
	local win = zeron.window(true)
	if type(win) == "table" and not win.shown then
		return
	end
	fetch_scan(tgt.device, tgt.project_path, tgt.cwd, false)
end

zeron.on("turn.finished", on_turn_event)
zeron.on("turn.errored", on_turn_event)

local function plural(n: number, one: string, many: string): string
	return if n == 1 then `{n} {one}` else `{n} {many}`
end

local function format_bytes(n: number): string
	if n < 1024 then
		return `{math.floor(n)} B`
	end
	if n < 1024 * 1024 then
		local kb = n / 1024
		if kb < 10 then
			return string.format("%.1f KB", kb)
		end
		return `{math.floor(kb + 0.5)} KB`
	end
	return string.format("%.1f MB", n / (1024 * 1024))
end

local function format_date(ts: number?): string?
	if ts == nil or ts <= 0 then
		return nil
	end
	local now_t = os.date("*t") :: any
	local ts_t = os.date("*t", ts) :: any
	if type(now_t) ~= "table" or type(ts_t) ~= "table" then
		return nil
	end
	if now_t.year == ts_t.year and now_t.yday == ts_t.yday then
		return "hoje"
	end
	if now_t.year == ts_t.year and now_t.yday - ts_t.yday == 1 then
		return "ontem"
	end
	local month = MONTHS_PT[ts_t.month] or tostring(ts_t.month)
	return `{ts_t.day} {month}`
end

local function format_subtitle(skill: any): string
	if skill.preview then
		return "Contando usos…"
	end
	local uses = if type(skill.uses) == "number" then skill.uses else 0
	if uses <= 0 then
		return "Ainda não usada nas sessões deste projeto"
	end
	local sessions = if type(skill.sessions) == "number" then skill.sessions else 0
	local parts: { string } = {
		plural(sessions, "sessão", "sessões"),
	}
	if type(skill.harnesses) == "table" and #skill.harnesses > 0 then
		local hs: { string } = {}
		for _, h in skill.harnesses do
			if type(h) == "string" and h ~= "" then
				table.insert(hs, h)
			end
		end
		if #hs > 0 then
			table.insert(parts, table.concat(hs, ", "))
		end
	end
	local when = format_date(if type(skill.last_ts) == "number" then skill.last_ts else nil)
	if when ~= nil then
		table.insert(parts, when)
	end
	return table.concat(parts, " · ")
end

local function format_detail_stats(skill: any): string
	if skill.preview then
		return "Contando usos…"
	end
	local uses = if type(skill.uses) == "number" then skill.uses else 0
	if uses <= 0 then
		return "Ainda não usada nas sessões deste projeto"
	end
	return `{plural(uses, "uso", "usos")} · {format_subtitle(skill)}`
end

local function friendly_error(err: ScanError): string
	local r = err.reason
	if r == "not_installed" or r == "not_approved" or r == "off" or r == "version_mismatch" or r == "other_author" then
		return "Plugin inativo neste dispositivo"
	end
	if r == "offline" then
		return "Dispositivo offline"
	end
	return "Não foi possível ler as skills"
end

local function friendly_doc_error(err: ScanError): string
	local r = err.reason
	if r == "not_installed" or r == "not_approved" or r == "off" or r == "version_mismatch" or r == "other_author" then
		return "Plugin inativo neste dispositivo"
	end
	if r == "offline" then
		return "Dispositivo offline"
	end
	return "Não foi possível ler SKILL.md"
end

local function prose_measure(): number
	local ok, v = pcall(function()
		return ui.theme.get("zeron.prose.measure")
	end)
	if ok and type(v) == "number" and v > 0 then
		return v
	end
	return 720
end

local function open_skills_tab(panel: any, sid: string)
	local payload = {
		kind = TAB_KIND,
		title = "Skills",
		icon = "magic-stick",
		data = { key = TAB_KEY, session = sid },
	}
	if panel ~= nil and type(panel.open_tab) == "function" then
		panel.open_tab(payload)
	else
		ui.invoke("plugin.project-skills.open_tab", {
			session = sid,
			kind = payload.kind,
			title = payload.title,
			icon = payload.icon,
			data = payload.data,
		})
	end
end

-- Entry in the right panel's "Open" section, showing only the repository skill count.
zeron.place {
	at = "hook:panel.empty",
	after = function(): Node
		local base_session = zeron.context("session")
		if type(base_session) ~= "table" or type(base_session.id) ~= "string" or base_session.id == "" then
			return ui.div {}
		end
		local sid: string = base_session.id
		local panel = zeron.context("panel")

		local target = ui.computed(function(): Target?
			local live = zeron.context_of("session", sid) or base_session
			local projects = zeron.projects()
			return resolve_target(live, projects)
		end)

		ui.effect(function()
			local win = zeron.window()
			local tgt = target:get()
			if type(win) == "table" and not win.shown then
				return
			end
			if tgt == nil then
				return
			end
			fetch_count(tgt.device, tgt.project_path, tgt.cwd, false)
		end)

		local function badge_text(): string
			local tgt = target:get()
			if tgt == nil then
				return ""
			end
			local scan = scans:get()[tgt.key]
			if type(scan) == "table" and type(scan.total_skills) == "number" then
				return tostring(scan.total_skills)
			end
			local cnt = counts:get()[tgt.key]
			if type(cnt) == "table" and type(cnt.total_skills) == "number" then
				return tostring(cnt.total_skills)
			end
			if errors:get()[tgt.key] ~= nil then
				return "–"
			end
			return "…"
		end

		local pill = ui.row {
			h = 20,
			min_w = 20,
			px = "$space.1",
			items = "center",
			justify = "center",
			shrink = 0,
			rounded = "$radius.sm",
			bg = "$zeron.secondary.bg",
			ui.text {
				badge_text,
				literal = true,
				tabular = true,
				text_size = "$font.size.sm",
				weight = "$font.weight.medium",
				color = "$text.tertiary",
			},
		}

		return ui.show(function(): boolean
			return target:get() ~= nil and panel_widget_visible("project-skills")
		end, ui.column {
			w_full = true,
			gap = "$zeron.list.gap",
			PanelHome.Row {
				id = "project-skills-open",
				class = "panel-home-choice",
				icon = "magic-stick",
				label = "Skills",
				tooltip = "Abrir aba de skills deste repositório",
				trail = pill,
				on_click = function()
					open_skills_tab(panel, sid)
				end,
			},
		})
	end,
}

-- Dedicated tab listing all repository skills and opening SKILL.md in Preview | Source mode.
zeron.tab(TAB_KIND, function(tab: any): Node
	local tab_data = if type(tab) == "table" and type(tab.data) == "table" then tab.data else nil
	local ctx_session = zeron.context("session")
	local sid: string? = nil
	if tab_data ~= nil and type(tab_data.session) == "string" and tab_data.session ~= "" then
		sid = tab_data.session
	elseif type(ctx_session) == "table" and type(ctx_session.id) == "string" and ctx_session.id ~= "" then
		sid = ctx_session.id
	end

	local query = ui.use_state("")
	local selected_skill = ui.use_state(nil :: any)
	local rendered = ui.use_state(true)
	local source_text = ui.use_state("")
	local prev_target_key: string? = nil

	local target = ui.computed(function(): Target?
		local live = if sid ~= nil then (zeron.context_of("session", sid) or ctx_session) else ctx_session
		local projects = zeron.projects()
		return resolve_target(live, projects)
	end)

	ui.effect(function()
		local win = zeron.window()
		local tgt = target:get()
		local cur_key = if tgt ~= nil then tgt.key else nil
		if prev_target_key ~= nil and cur_key ~= prev_target_key then
			selected_skill:set(nil)
			source_text:set("")
		end
		prev_target_key = cur_key

		active_tab_target = tgt
		ui.on_cleanup(function()
			if active_tab_target == tgt then
				active_tab_target = nil
			end
		end)
		if type(win) == "table" and not win.shown then
			return
		end
		if tgt == nil then
			return
		end
		if counts:peek()[tgt.key] == nil and scans:peek()[tgt.key] == nil then
			fetch_count(tgt.device, tgt.project_path, tgt.cwd, false)
		end
		fetch_scan(tgt.device, tgt.project_path, tgt.cwd, false)
		ui.on_cleanup(ui.every(REFRESH_MS, function()
			local current = target:get()
			if current ~= nil then
				fetch_scan(current.device, current.project_path, current.cwd, false)
			end
		end))
	end)

	local function current_doc_key(): string?
		local tgt = target:get()
		local sk = selected_skill:get()
		if tgt == nil or type(sk) ~= "table" or type(sk.id) ~= "string" or sk.id == "" then
			return nil
		end
		return `{tgt.key}|{sk.id}`
	end

	local function current_doc(): any
		local dk = current_doc_key()
		if dk == nil then
			return nil
		end
		return docs:get()[dk]
	end

	local function current_doc_error(): ScanError?
		local dk = current_doc_key()
		if dk == nil then
			return nil
		end
		return doc_errors:get()[dk]
	end

	local function is_doc_loading(): boolean
		local dk = current_doc_key()
		if dk == nil then
			return false
		end
		return doc_loading:get()[dk] == true
	end

	ui.effect(function()
		local tgt = target:get()
		local sk = selected_skill:get()
		if tgt == nil or type(sk) ~= "table" or type(sk.id) ~= "string" or sk.id == "" then
			return
		end
		local dk = `{tgt.key}|{sk.id}`
		local doc = docs:get()[dk]
		if type(doc) == "table" then
			local raw = if type(doc.raw) == "string" then doc.raw else ""
			if source_text:peek() ~= raw then
				source_text:set(raw)
			end
		else
			fetch_doc(tgt.device, tgt.project_path, tgt.cwd, sk.id, false)
		end
	end)

	local function current_scan(): any
		local tgt = target:get()
		if tgt == nil then
			return nil
		end
		return scans:get()[tgt.key]
	end

	local function current_count(): any
		local tgt = target:get()
		if tgt == nil then
			return nil
		end
		return counts:get()[tgt.key]
	end

	local function current_error(): ScanError?
		local tgt = target:get()
		if tgt == nil then
			return nil
		end
		return errors:get()[tgt.key]
	end

	local function is_scanning(): boolean
		local tgt = target:get()
		if tgt == nil then
			return false
		end
		return scanning:get()[tgt.key] == true
	end

	local function total_skills_count(): number?
		local scan = current_scan()
		if type(scan) == "table" and type(scan.total_skills) == "number" then
			return scan.total_skills
		end
		local cnt = current_count()
		if type(cnt) == "table" and type(cnt.total_skills) == "number" then
			return cnt.total_skills
		end
		return nil
	end

	local function has_any_skills(): boolean
		local n = total_skills_count()
		return n ~= nil and n > 0
	end

	local function summary_text(): string
		local scan = current_scan()
		if type(scan) == "table" then
			local total = scan.total_skills or 0
			local used = scan.used_skills or 0
			local uses = scan.total_uses or 0
			if total == 0 then
				return "0 skills neste repositório"
			end
			return `{used}/{total} usadas · {plural(uses, "uso", "usos")}`
		end
		local cnt = current_count()
		if type(cnt) == "table" then
			local total = cnt.total_skills or 0
			if total == 0 then
				return "0 skills neste repositório"
			end
			return `{plural(total, "skill", "skills")} · contando usos…`
		end
		if current_error() ~= nil then
			return "Erro ao ler skills"
		end
		return "Carregando…"
	end

	local filtered_skills = ui.computed(function(): { any }
		local scan = current_scan()
		local cnt = current_count()
		local raw_list: { any } = {}
		local is_preview = false
		if type(scan) == "table" and type(scan.skills) == "table" then
			raw_list = scan.skills
		elseif type(cnt) == "table" and type(cnt.skills) == "table" then
			raw_list = cnt.skills
			is_preview = true
		end

		local q = string.lower(string.gsub(query:get() or "", "^%s*(.-)%s*$", "%1"))
		local out: { any } = {}
		for _, sk in raw_list do
			if type(sk) == "table" then
				local match = true
				if q ~= "" then
					local name = string.lower(if type(sk.name) == "string" then sk.name else "")
					local id = string.lower(if type(sk.id) == "string" then sk.id else "")
					local desc = string.lower(if type(sk.description) == "string" then sk.description else "")
					match = string.find(name, q, 1, true) ~= nil
						or string.find(id, q, 1, true) ~= nil
						or string.find(desc, q, 1, true) ~= nil
				end
				if match then
					table.insert(out, {
						id = sk.id,
						name = sk.name or sk.id,
						description = if type(sk.description) == "string" then sk.description else "",
						rel_path = if type(sk.rel_path) == "string" then sk.rel_path else "",
						uses = if type(sk.uses) == "number" then sk.uses else 0,
						sessions = if type(sk.sessions) == "number" then sk.sessions else 0,
						harnesses = if type(sk.harnesses) == "table" then sk.harnesses else {},
						last_ts = if type(sk.last_ts) == "number" then sk.last_ts else 0,
						preview = is_preview,
					})
				end
			end
		end
		return out
	end)

	local function live_selected_skill(): any
		local sk = selected_skill:get()
		if type(sk) ~= "table" then
			return nil
		end
		local scan = current_scan()
		if type(scan) == "table" and type(scan.skills) == "table" then
			for _, item in scan.skills do
				if type(item) == "table" and item.id == sk.id then
					return item
				end
			end
		end
		return sk
	end

	local function show_loading_empty(): boolean
		return current_scan() == nil and current_count() == nil and current_error() == nil
	end

	local function show_error_empty(): boolean
		return current_scan() == nil and current_count() == nil and current_error() ~= nil
	end

	local function show_repo_empty(): boolean
		local n = total_skills_count()
		return n ~= nil and n == 0
	end

	local function show_filter_empty(): boolean
		return has_any_skills() and #filtered_skills:get() == 0
	end

	local function show_doc_loading(): boolean
		return current_doc() == nil and current_doc_error() == nil
	end

	local function show_doc_error(): boolean
		return current_doc() == nil and current_doc_error() ~= nil
	end

	local function show_doc_preview(): boolean
		return current_doc() ~= nil and rendered:get()
	end

	local function show_doc_source(): boolean
		return current_doc() ~= nil and not rendered:get()
	end

	local list_view = ui.column {
		id = "project-skills-list",
		w_full = true,
		h_full = true,
		min_h = 0,
		ui.row {
			w_full = true,
			shrink = 0,
			min_h = 44,
			px = "$space.3",
			py = "$space.2",
			gap = "$space.2",
			items = "center",
			ui.row {
				w = 18,
				h = 18,
				shrink = 0,
				items = "center",
				justify = "center",
				color = "$text.secondary",
				Icon { name = "magic-stick", size = 15 },
			},
			ui.column {
				grow = 1,
				min_w = 0,
				gap = 2,
				ui.text {
					function(): string
						local tgt = target:get()
						return if tgt ~= nil and tgt.project_name ~= nil and tgt.project_name ~= ""
							then tgt.project_name
							else "Skills"
					end,
					literal = true,
					truncate = true,
					text_size = "$font.size.md",
					weight = "$font.weight.medium",
					color = "$text.primary",
				},
				ui.text {
					summary_text,
					literal = true,
					tabular = true,
					truncate = true,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
			},
			IconButton {
				icon = "refresh",
				label = "Atualizar skills",
				size = "sm",
				tone = "quiet",
				disabled = is_scanning,
				on_click = function()
					local tgt = target:get()
					if tgt ~= nil then
						fetch_scan(tgt.device, tgt.project_path, tgt.cwd, true)
					end
				end,
			},
		},
		ui.div {
			w_full = true,
			h = 1,
			shrink = 0,
			bg = "$border.subtle",
		},
		ui.show(has_any_skills, ui.div {
			w_full = true,
			shrink = 0,
			px = "$space.3",
			pt = "$space.2",
			pb = "$space.1",
			TextField {
				value = query,
				size = "sm",
				w_full = true,
				icon = "search",
				clearable = true,
				escape_clears = true,
				placeholder = "Filtrar skills…",
			},
		}),
		ui.scroll {
			id = "project-skills-tab-scroll",
			w_full = true,
			grow = 1,
			min_h = 0,
			overscroll = "contain",
			fade = { 16, 16 },
			fade_overflow = true,
			ui.column {
				w_full = true,
				px = "$space.2",
				py = "$space.2",
				gap = "$zeron.list.gap",
				ui.show(show_loading_empty, ui.text {
					"Carregando skills…",
					literal = true,
					px = "$space.2",
					py = "$space.2",
					text_size = "$font.size.sm",
					color = "$text.tertiary",
				}),
				ui.show(show_error_empty, ui.text {
					function(): string
						local err = current_error()
						return if err ~= nil then friendly_error(err) else ""
					end,
					literal = true,
					px = "$space.2",
					py = "$space.2",
					text_size = "$font.size.sm",
					color = "$text.tertiary",
					tooltip = Tooltip.of(function(): string
						local err = current_error()
						return if err ~= nil then err.message else ""
					end),
				}),
				ui.show(show_repo_empty, ui.column {
					w_full = true,
					px = "$space.2",
					py = "$space.2",
					gap = 4,
					ui.text {
						"Nenhuma skill neste repositório",
						literal = true,
						text_size = "$font.size.sm",
						color = "$text.secondary",
					},
					ui.text {
						"Pastas verificadas: .agents/skills, .claude/skills, .pi/skills, .codex/skills, skills",
						literal = true,
						text_size = "$font.size.xs",
						color = "$text.tertiary",
					},
				}),
				ui.show(show_filter_empty, ui.text {
					"Nenhuma skill corresponde ao filtro",
					literal = true,
					px = "$space.2",
					py = "$space.2",
					text_size = "$font.size.sm",
					color = "$text.tertiary",
				}),
				ui.each(filtered_skills, function(skill: any): Node
					local is_preview = skill.preview == true
					local uses = if type(skill.uses) == "number" then skill.uses else 0
					local used = uses > 0

					local function open_skill()
						rendered:set(true)
						source_text:set("")
						selected_skill:set(skill)
						local tgt = target:peek()
						if tgt ~= nil and type(skill.id) == "string" then
							fetch_doc(tgt.device, tgt.project_path, tgt.cwd, skill.id, false)
						end
					end

					local trail: Node
					if is_preview then
						trail = ui.text {
							"…",
							literal = true,
							shrink = 0,
							px = "$space.2",
							text_size = "$font.size.xs",
							color = "$text.tertiary",
						}
					elseif used then
						trail = ui.row {
							shrink = 0,
							h = 22,
							min_w = 28,
							px = "$space.2",
							items = "center",
							justify = "center",
							rounded = "$radius.sm",
							bg = "$zeron.secondary.bg",
							ui.text {
								`{uses}×`,
								literal = true,
								tabular = true,
								text_size = "$font.size.xs",
								weight = "$font.weight.medium",
								color = "$text.primary",
							},
						}
					else
						trail = ui.text {
							"0",
							literal = true,
							shrink = 0,
							px = "$space.2",
							tabular = true,
							text_size = "$font.size.xs",
							color = "$text.tertiary",
						}
					end

					return ui.row {
						id = `project-skill-row-{skill.id}`,
						w_full = true,
						px = "$space.2",
						py = "$space.2",
						gap = "$space.3",
						items = "center",
						rounded = "$radius.lg",
						role = "button",
						focusable = true,
						cursor = "pointer",
						hover = { bg = "$hover" },
						on_click = open_skill,
						on_key = function(e: any): boolean?
							if (e.key == "Enter" or e.key == " ") and not (e.cmd or e.ctrl or e.alt) then
								open_skill()
								return true
							end
							return nil
						end,
						ui.row {
							w = 18,
							h = 18,
							shrink = 0,
							items = "center",
							justify = "center",
							color = if used then "$text.secondary" else "$text.tertiary",
							Icon { name = "magic-stick", size = 15 },
						},
						ui.column {
							grow = 1,
							min_w = 0,
							gap = 2,
							ui.text {
								skill.name or skill.id,
								literal = true,
								truncate = true,
								text_size = "$font.size.md",
								weight = "$font.weight.medium",
								color = if used or is_preview then "$text.primary" else "$text.tertiary",
							},
							ui.text {
								format_subtitle(skill),
								literal = true,
								truncate = true,
								text_size = "$font.size.xs",
								color = "$text.tertiary",
							},
						},
						trail,
					}
				end),
			},
		},
	}

	local detail_view = ui.column {
		id = "project-skills-detail",
		w_full = true,
		h_full = true,
		min_h = 0,
		ui.row {
			w_full = true,
			h = 40,
			shrink = 0,
			px = "$space.2",
			gap = "$space.2",
			items = "center",
			IconButton {
				icon = "alt-arrow-left",
				label = "Voltar para skills",
				size = "sm",
				tone = "quiet",
				on_click = function()
					selected_skill:set(nil)
				end,
			},
			ui.text {
				function(): string
					local tgt = target:get()
					local sk = live_selected_skill()
					local doc = current_doc()
					local pname = if tgt ~= nil and tgt.project_name ~= nil and tgt.project_name ~= ""
						then tgt.project_name
						else "Skills"
					local rel = if type(doc) == "table" and type(doc.rel_path) == "string" and doc.rel_path ~= ""
						then doc.rel_path
						elseif type(sk) == "table" and type(sk.rel_path) == "string" and sk.rel_path ~= ""
						then sk.rel_path
						else "SKILL.md"
					local spaced = string.gsub(rel, "/", " / ")
					return `{pname} / {spaced}`
				end,
				literal = true,
				grow = 1,
				min_w = 0,
				truncate = true,
				text_size = "$font.size.xs",
				color = "$text.secondary",
				tooltip = Tooltip.of(function(): string
					local tgt = target:get()
					local sk = live_selected_skill()
					local doc = current_doc()
					local rel = if type(doc) == "table" and type(doc.rel_path) == "string" then doc.rel_path
						elseif type(sk) == "table" and type(sk.rel_path) == "string" then sk.rel_path
						else ""
					local root = if tgt ~= nil then (tgt.project_path or tgt.cwd or "") else ""
					return if root ~= "" and rel ~= "" then `{root}/{rel}` else rel
				end),
			},
			Segmented {
				value = rendered,
				label = "Modo de visualização",
				options = {
					{ value = true, label = "Preview" },
					{ value = false, label = "Source" },
				},
			},
			IconButton {
				icon = "refresh",
				label = "Recarregar SKILL.md",
				size = "sm",
				tone = "quiet",
				disabled = is_doc_loading,
				on_click = function()
					local tgt = target:get()
					local sk = selected_skill:get()
					if tgt ~= nil and type(sk) == "table" and type(sk.id) == "string" then
						fetch_doc(tgt.device, tgt.project_path, tgt.cwd, sk.id, true)
					end
				end,
			},
		},
		ui.div {
			w_full = true,
			h = 1,
			shrink = 0,
			bg = "$border.subtle",
		},
		ui.column {
			w_full = true,
			grow = 1,
			min_h = 0,
			ui.show(show_doc_loading, ui.text {
				"Carregando SKILL.md…",
				literal = true,
				px = "$space.4",
				py = "$space.4",
				text_size = "$font.size.sm",
				color = "$text.tertiary",
			}),
			ui.show(show_doc_error, ui.text {
				function(): string
					local err = current_doc_error()
					return if err ~= nil then friendly_doc_error(err) else ""
				end,
				literal = true,
				px = "$space.4",
				py = "$space.4",
				text_size = "$font.size.sm",
				color = "$text.tertiary",
				tooltip = Tooltip.of(function(): string
					local err = current_doc_error()
					return if err ~= nil then err.message else ""
				end),
			}),
			ui.show(show_doc_preview, ui.scroll {
				id = "project-skills-preview-scroll",
				w_full = true,
				grow = 1,
				min_h = 0,
				scrollbar = true,
				overscroll = "contain",
				items = "center",
				fade = { 16, 16 },
				fade_overflow = true,
				ui.column {
					w_full = true,
					max_w = prose_measure(),
					px = "$space.6",
					py = "$space.5",
					gap = "$space.4",
					ui.column {
						w_full = true,
						gap = "$space.2",
						pb = "$space.3",
						ui.row {
							w_full = true,
							items = "center",
							gap = "$space.2",
							ui.text {
								function(): string
									local doc = current_doc()
									local sk = live_selected_skill()
									if type(doc) == "table" and type(doc.name) == "string" and doc.name ~= "" then
										return doc.name
									end
									if type(sk) == "table" and type(sk.name) == "string" then
										return sk.name
									end
									return ""
								end,
								literal = true,
								grow = 1,
								min_w = 0,
								truncate = true,
								text_size = "$font.size.lg",
								weight = "$font.weight.medium",
								color = "$text.primary",
							},
							ui.row {
								shrink = 0,
								h = 22,
								min_w = 28,
								px = "$space.2",
								items = "center",
								justify = "center",
								rounded = "$radius.sm",
								bg = "$zeron.secondary.bg",
								ui.text {
									function(): string
										local sk = live_selected_skill()
										if type(sk) ~= "table" or sk.preview then
											return "…"
										end
										local uses = if type(sk.uses) == "number" then sk.uses else 0
										return if uses > 0 then `{uses}×` else "0"
									end,
									literal = true,
									tabular = true,
									text_size = "$font.size.xs",
									weight = "$font.weight.medium",
									color = "$text.primary",
								},
							},
						},
						ui.show(function(): boolean
							local doc = current_doc()
							local sk = live_selected_skill()
							local desc = if type(doc) == "table" and type(doc.description) == "string" and doc.description ~= ""
								then doc.description
								elseif type(sk) == "table" and type(sk.description) == "string"
								then sk.description
								else ""
							return desc ~= ""
						end, ui.text {
							function(): string
								local doc = current_doc()
								local sk = live_selected_skill()
								if type(doc) == "table" and type(doc.description) == "string" and doc.description ~= "" then
									return doc.description
								end
								if type(sk) == "table" and type(sk.description) == "string" then
									return sk.description
								end
								return ""
							end,
							literal = true,
							wrap = true,
							text_size = "$font.size.sm",
							line_height = "$font.line.sm",
							color = "$text.secondary",
						}),
						ui.text {
							function(): string
								local sk = live_selected_skill()
								return if type(sk) == "table" then format_detail_stats(sk) else ""
							end,
							literal = true,
							tabular = true,
							text_size = "$font.size.xs",
							color = "$text.tertiary",
						},
					},
					ui.div {
						w_full = true,
						h = 1,
						bg = "$border.subtle",
					},
					ui.show(function(): boolean
						local doc = current_doc()
						return type(doc) == "table" and doc.truncated == true
					end, ui.text {
						"Arquivo muito grande — exibindo os primeiros 512 KB.",
						literal = true,
						text_size = "$font.size.xs",
						color = "$text.tertiary",
					}),
					Markdown {
						text = function(): string
							local doc = current_doc()
							if type(doc) ~= "table" then
								return ""
							end
							if type(doc.body) == "string" and doc.body ~= "" then
								return doc.body
							end
							if type(doc.raw) == "string" then
								return doc.raw
							end
							return ""
						end,
					},
				},
			}),
			ui.show(show_doc_source, CodeEditor {
				value = source_text,
				language = "markdown",
				readonly = true,
				wrap = true,
				status = true,
				label = "SKILL.md",
				w_full = true,
				h_full = true,
			}),
		},
		ui.show(show_doc_preview, ui.column {
			w_full = true,
			shrink = 0,
			ui.div {
				w_full = true,
				h = 1,
				bg = "$border.subtle",
			},
			ui.row {
				w_full = true,
				h = 26,
				px = "$space.3",
				items = "center",
				justify = "between",
				gap = "$space.2",
				ui.text {
					function(): string
						local doc = current_doc()
						if type(doc) ~= "table" then
							return ""
						end
						local lines = if type(doc.lines) == "number" then doc.lines else 0
						local size = if type(doc.size) == "number" then doc.size else 0
						return `Markdown  ·  {plural(lines, "linha", "linhas")}  ·  {format_bytes(size)}`
					end,
					literal = true,
					tabular = true,
					truncate = true,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
				ui.text {
					function(): string
						local sk = live_selected_skill()
						if type(sk) ~= "table" or sk.preview then
							return ""
						end
						local uses = if type(sk.uses) == "number" then sk.uses else 0
						return plural(uses, "uso", "usos")
					end,
					literal = true,
					shrink = 0,
					tabular = true,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
			},
		}),
	}

	return ui.column {
		id = "project-skills-tab",
		w_full = true,
		h_full = true,
		min_h = 0,
		ui.show(function(): boolean
			return selected_skill:get() == nil
		end, list_view),
		ui.show(function(): boolean
			return selected_skill:get() ~= nil
		end, detail_view),
	}
end)
