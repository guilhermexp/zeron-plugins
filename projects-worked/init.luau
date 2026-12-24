local zeron = require("./zeron")("projects-worked")
local PanelHome = require("@ds/panel_home")
local TextField = require("@ds/text_field")
local Icon = require("@ds/icon")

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

-- Projects Worked: under the branch row of the panel home, the folders the
-- open chat worked in during its session (its own project is left out),
-- on this device and, through the chats it created there, on others
-- ("Mac-mini-M1 - Hermes-dench"). A row clicked opens a field: its message
-- starts a side chat of the open chat in that project, on that device.

-- How often the list is asked for while the window shows.
local EVERY_MS = 15000
local CARD_LIMIT = 4

-- Each chat's last good list: { { name, label, path, device, remote, project? } … }.
-- It is kept when an ask fails (a list of projects is not live state), and
-- shared by every copy of the section.
local lists = ui.state("projects_worked.lists", {} :: { [string]: { any } })
-- One ask in flight per chat.
local asking: { [string]: boolean } = {}
local requested: { [string]: number } = {}

-- The row whose field is open ("<chat>|<device>|<path>"), what is typed in
-- it, and whether its side chat is being made.
local open = ui.state("projects_worked.open", "")
local draft = ui.state("projects_worked.draft", "")
local sending = ui.state("projects_worked.sending", false)

local function refresh(chat: string, device: string?)
	if asking[chat] then
		return
	end
	asking[chat] = true
	requested[chat] = os.time()
	zeron.service(device):call("projects_worked", { chat = chat }, { timeout = 30 }):after(function(r: any)
		asking[chat] = nil
		local next = {}
		for key, value in lists:peek() do
			next[key] = value
		end
		next[chat] = r.projects or {}
		lists:set(next)
	end, function(err: any)
		asking[chat] = nil
		print(`projects-worked: {zeron.reason(err)}: {err}`)
	end)
end

-- The card provides the hovered session, which can differ from the open panel.
-- Ask only when the native card appears. The panel owns the periodic refresh.
zeron.place { at = ".session-card-end", before = function(): Node
	local session = zeron.context("session")
	if not session or type(session.id) ~= "string" or session.id == "" then
		return ui.div {}
	end
	local chat = session.id
	ui.effect(function()
		if os.time() - (requested[chat] or 0) >= EVERY_MS / 1000 then
			refresh(chat, session.device)
		end
	end)
	local function projects()
		return lists:get()[chat] or {}
	end
	local visible = ui.computed(function()
		local all = projects()
		local rows = {}
		for i = 1, math.min(#all, CARD_LIMIT) do
			rows[i] = all[i]
		end
		return rows
	end)
	return ui.show(function() return #projects() > 0 end, ui.column {
		w_full = true,
		pt = "$space.1",
		gap = "$space.1",
		ui.text { zeron.t("projects.title"), text_size = "$font.size.xs",
			weight = "$font.weight.medium", color = "$text.secondary" },
		ui.each(visible, function(project: any): Node
			return ui.row {
				w_full = true, items = "center", gap = "$space.2",
				ui.div { shrink = 0, color = "$text.tertiary",
					Icon { name = if project.remote then "remote-server" else "folder", size = 12 },
				},
				ui.text { project.label or project.name, literal = true, grow = 1, min_w = 0,
					truncate = true, text_size = "$font.size.xs", color = "$text.secondary" },
			}
		end),
		ui.show(function() return #projects() > CARD_LIMIT end, ui.text {
			function() return `+{#projects() - CARD_LIMIT}` end,
			text_size = "$font.size.xs", color = "$text.tertiary",
		}),
	})
end }

local function close()
	open:set("")
	draft:set("")
end

-- The field's message sent: the side chat made where the row is, then opened.
local function send(chat: string, device: string?, project: any)
	local text = draft:peek()
	if sending:peek() or not string.find(text, "%S") then
		return
	end
	sending:set(true)
	zeron.service(device):call("side_chat", {
		chat = chat,
		prompt = text,
		device = project.device,
		project = project.project,
		path = project.path,
	}, { timeout = 30 }):after(function(r: any)
		sending:set(false)
		close()
		refresh(chat, device)
		if type(r.chat) == "string" then
			zeron.open({ session = r.chat })
		end
	end, function(err: any)
		sending:set(false)
		zeron.toast(zeron.s("projects.failed", { reason = tostring(err) }))
	end)
end

-- The shared details slot orders plugins itself. Place the list immediately
-- before its container, under the branch, using the panel's own session.
zeron.place { at = "#panel-home-details", before = function(): Node
	local session = zeron.context("session")
	if not session or type(session.id) ~= "string" or session.id == "" then
		return ui.div {}
	end
	local chat = session.id
	local device = session.device

	-- Asked when the section is first shown for the chat, then every 15 s
	-- while the window shows.
	ui.effect(function()
		if not zeron.window().shown then
			return
		end
		refresh(chat, device)
		ui.on_cleanup(ui.every(EVERY_MS, function()
			refresh(chat, device)
		end))
	end)

	local projects = ui.computed(function(): { any }
		return lists:get()[chat] or {}
	end)

	return ui.show(function(): boolean
		return panel_widget_visible("projects-worked") and #projects:get() > 0
	end, ui.column {
		id = "projects-worked",
		w_full = true,
		PanelHome.Heading { label = zeron.t("projects.title") },
		ui.each(projects, function(project: any): Node
			local key = `{chat}|{project.device}|{project.path}`
			local label = project.label or project.name
			local where = if project.remote and project.device_name
				then `{project.device_name} · {project.path}`
				else project.path
			return ui.column {
				w_full = true,
				PanelHome.Row {
					id = `projects-worked-{project.device}-{project.path}`,
					icon = if project.remote then "remote-server" else "folder",
					label = label,
					name = zeron.s("projects.open", { label = label }),
					tooltip = zeron.s("projects.tooltip", { where = where }),
					on_click = function()
						if open:peek() == key then
							close()
						else
							draft:set("")
							open:set(key)
						end
					end,
				},
				ui.show(function(): boolean
					return open:get() == key
				end, ui.div {
					w_full = true,
					px = "$space.2",
					pt = "$space.1",
					pb = "$space.2",
					TextField {
						value = draft,
						size = "sm",
						w_full = true,
						autofocus = true,
						name = zeron.s("projects.open", { label = label }),
						placeholder = zeron.t("projects.placeholder", { label = label }),
						disabled = function(): boolean
							return sending:get()
						end,
						on_commit = function()
							send(chat, device, project)
						end,
						on_key = function(e: any): boolean?
							if e.key == "Escape" then
								close()
								return true
							end
							return nil
						end,
					},
				}),
			}
		end),
	})
end }
