--!strict
local zeron = require("./zeron")("provider-usage")
local logic = require("./logic")
local PanelHome = require("@ds/panel_home")
local Mark = require("@ds/mark")
local AgentMark = require("@ds/agent_mark")
local Icon = require("@ds/icon")
local IconButton = require("@ds/icon_button").IconButton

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

-- Provider Usage: right-panel widget showing active providers' quota usage
-- (color-coded summary and reset badge on the collapsed row; clickable to
-- expand into per-window progress bars with expected pace markers).

local CLOCK_TICK_MS = 30000
local RELOAD_EVERY_SEC = 120

type UsageCache = {
	usage: { any }?,
	accounts: { any }?,
	extra_usage: { any }?,
	extra_accounts: { any }?,
	disabled: { [string]: boolean }?,
	loaded_at: number,
}

local cache = ui.state("provider_usage.cache", {
	usage = nil,
	accounts = nil,
	extra_usage = nil,
	extra_accounts = nil,
	disabled = nil,
	loaded_at = 0,
} :: UsageCache)
local expanded_keys = ui.state("provider_usage.expanded", {} :: { [string]: boolean })
local clock_now = ui.state("provider_usage.clock", os.time())
local refreshing = ui.state("provider_usage.refreshing", false)

local loading_native = false
local loading_extra = false

local function update_cache(patch: {
	usage: { any }?,
	accounts: { any }?,
	extra_usage: { any }?,
	extra_accounts: { any }?,
	disabled: { [string]: boolean }?,
})
	local prev = cache:peek()
	cache:set({
		usage = if patch.usage ~= nil then patch.usage else prev.usage,
		accounts = if patch.accounts ~= nil then patch.accounts else prev.accounts,
		extra_usage = if patch.extra_usage ~= nil then patch.extra_usage else prev.extra_usage,
		extra_accounts = if patch.extra_accounts ~= nil then patch.extra_accounts else prev.extra_accounts,
		disabled = if patch.disabled ~= nil then patch.disabled else prev.disabled,
		loaded_at = os.time(),
	})
end

local function merge_usage(native: { any }?, extra: { any }?): { any }
	local out: { any } = {}
	local has_native_windows: { [string]: boolean } = {}
	if type(native) == "table" then
		for _, item in native do
			table.insert(out, item)
			if
				type(item) == "table"
				and type(item.provider) == "string"
				and type(item.windows) == "table"
				and #item.windows > 0
			then
				has_native_windows[item.provider] = true
			end
		end
	end
	if type(extra) == "table" then
		for _, item in extra do
			if type(item) == "table" and type(item.provider) == "string" and not has_native_windows[item.provider] then
				table.insert(out, item)
			end
		end
	end
	return out
end

local function merge_accounts(native: { any }?, extra: { any }?): { any }
	local out: { any } = {}
	if type(native) == "table" then
		for _, item in native do
			table.insert(out, item)
		end
	end
	if type(extra) == "table" then
		for _, item in extra do
			table.insert(out, item)
		end
	end
	return out
end

local function load_native()
	if loading_native then
		return
	end
	loading_native = true

	local pending = 2
	local got_usage: { any }? = nil
	local got_accounts: { any }? = nil

	local function done()
		pending -= 1
		if pending <= 0 then
			loading_native = false
			update_cache({ usage = got_usage, accounts = got_accounts })
		end
	end

	zeron.usage():after(function(res: any)
		if type(res) == "table" then
			got_usage = res
		end
		done()
	end, function(err: any)
		print(`provider-usage: usage: {zeron.reason(err)}: {err}`)
		done()
	end)

	zeron.accounts():after(function(res: any)
		if type(res) == "table" then
			got_accounts = res
		end
		done()
	end, function(err: any)
		print(`provider-usage: accounts: {zeron.reason(err)}: {err}`)
		done()
	end)
end

local function load_extra(force: boolean?)
	if loading_extra then
		return
	end
	loading_extra = true

	zeron.service():call("extra_usage", { force = force == true }, { timeout = 25 }):after(function(res: any)
		loading_extra = false
		if type(res) == "table" then
			local disabled_map: { [string]: boolean } = {}
			if type(res.disabled) == "table" then
				for _, id in res.disabled do
					if type(id) == "string" and id ~= "" then
						disabled_map[id] = true
					end
				end
			end
			update_cache({
				extra_usage = if type(res.usage) == "table" then res.usage else {},
				extra_accounts = if type(res.accounts) == "table" then res.accounts else {},
				disabled = disabled_map,
			})
		end
	end, function(err: any)
		loading_extra = false
		print(`provider-usage: extra_usage: {zeron.reason(err)}: {err}`)
	end)
end

local function load_local(force_extra: boolean?)
	load_native()
	load_extra(force_extra)
end

local function refresh_now()
	if refreshing:peek() then
		return
	end
	refreshing:set(true)
	load_extra(true)
	zeron.usage_refresh():after(function()
		refreshing:set(false)
		load_native()
	end, function(err: any)
		refreshing:set(false)
		local why = zeron.reason(err)
		if why == "paced" then
			zeron.toast(zeron.s("usage.refresh_paced"))
			load_native()
		else
			zeron.toast(zeron.s("usage.refresh_failed", { reason = tostring(err) }))
		end
	end)
end

local function toggle_expanded(key: string)
	local prev = expanded_keys:peek()
	local next_map = table.clone(prev)
	next_map[key] = not prev[key]
	expanded_keys:set(next_map)
end

-- Live engine events: reload local cache as soon as Zeron observes a usage
-- or account change, without polling providers.
local function on_local_change(_data: any, _event: string)
	load_native()
end

zeron.on("usage.changed", on_local_change)
zeron.on("usage.reset", on_local_change)
zeron.on("limit.hit", on_local_change)
zeron.on("account.switched", on_local_change)
zeron.on("account.signed_out", on_local_change)
zeron.on("login.expired", on_local_change)

local function tone_colors(tone: logic.Tone): (string, string)
	if tone == "danger" then
		return "$zeron.tone.danger.ink", "$zeron.tone.danger.wash"
	elseif tone == "warning" then
		return "$zeron.tone.warning.ink", "$zeron.tone.warning.wash"
	end
	return "$text.tertiary", "$zeron.secondary.bg"
end

local function bar_ink(tone: logic.BarTone): string
	if tone == "danger" then
		return "$zeron.tone.danger.ink"
	elseif tone == "warning" then
		return "$zeron.tone.warning.ink"
	end
	return "$zeron.tone.success.ink"
end

local function provider_glyph(row: logic.ProviderRow): Node
	if row.provider == "qwen" then
		return ui.svg {
			src = "assets/icons/qwen-mark.svg",
			tint = "currentColor",
			w = 15,
			h = 15,
			shrink = 0,
			aria_hidden = true,
		}
	end
	local mark = row.mark
	if mark ~= nil then
		return Mark { name = mark, size = 15, bare = true }
	end
	return AgentMark { label = row.label, seed = row.provider, size = 15, bare = true }
end

local function render_window_bar(win: logic.WindowRow): Node
	local track = ui.ref()
	local remaining = math.clamp(1 - win.used_fraction, 0, 1)
	local fill_color = bar_ink(win.bar_tone)

	local reset_label: string? = nil
	if win.reset_soon then
		reset_label = zeron.s("usage.resets_soon")
	elseif win.reset_duration ~= nil then
		reset_label = zeron.s("usage.resets_in", { time = win.reset_duration })
	end

	local header_children: { Node } = {
		ui.text {
			zeron.s("usage.left", { label = win.display_label, percent = win.remaining_percent }),
			grow = 1,
			min_w = 0,
			truncate = true,
			tabular = true,
			text_size = "$font.size.xs",
			weight = "$font.weight.medium",
			color = "$text.primary",
		},
	}
	if reset_label ~= nil then
		table.insert(header_children, ui.text {
			reset_label,
			shrink = 0,
			tabular = true,
			text_size = "$font.size.xs",
			color = "$text.tertiary",
		})
	end

	local track_children: { Node } = {}
	if remaining > 0 then
		table.insert(track_children, ui.div {
			absolute = true,
			left = 0,
			top = 0,
			h = 6,
			rounded = "$radius.full",
			bg = fill_color,
			w = function(): number
				return remaining * (track.width or 0)
			end,
		})
	end

	local pace = win.pace
	if pace ~= nil then
		local expected_rem = pace.expected_remaining_fraction
		table.insert(track_children, ui.div {
			absolute = true,
			top = 0,
			bottom = 0,
			w = 2,
			bg = if pace.in_deficit then "$zeron.tone.danger.ink" else "$zeron.tone.success.ink",
			left = function(): number
				local w = track.width or 0
				return math.clamp(expected_rem, 0, 1) * math.max(0, w - 2)
			end,
		})
	end

	local col_children: { Node } = {
		ui.row {
			w_full = true,
			items = "center",
			gap = "$space.2",
			table.unpack(header_children),
		},
		ui.div {
			ref = track,
			relative = true,
			w_full = true,
			h = 6,
			rounded = "$radius.full",
			overflow = "hidden",
			bg = "$zeron.switch.track",
			table.unpack(track_children),
		},
	}

	if pace ~= nil then
		local pace_left_text: string? = nil
		local pace_right_text: string? = nil
		if pace.delta_percent > 0 then
			pace_left_text = if pace.in_deficit
				then zeron.s("usage.in_deficit", { percent = pace.delta_percent })
				else zeron.s("usage.in_reserve", { percent = pace.delta_percent })
		end
		if pace.eta_kind == "lasts" then
			pace_right_text = zeron.s("usage.lasts_until_reset")
		elseif pace.eta_kind == "limit" then
			pace_right_text = zeron.s("usage.limit_reached")
		elseif pace.eta_kind == "runs_out" and pace.eta_duration ~= nil then
			pace_right_text = zeron.s("usage.runs_out_in", { time = pace.eta_duration })
		end

		if pace_left_text ~= nil or pace_right_text ~= nil then
			table.insert(col_children, ui.row {
				w_full = true,
				items = "center",
				gap = "$space.2",
				ui.text {
					pace_left_text or "",
					grow = 1,
					min_w = 0,
					truncate = true,
					tabular = true,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
				ui.text {
					pace_right_text or "",
					shrink = 0,
					tabular = true,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
			})
		end
	end

	return ui.column {
		w_full = true,
		gap = 4,
		pb = 6,
		table.unpack(col_children),
	}
end

local function format_meta_footer(row: logic.ProviderRow, now: number): string?
	local parts: { string } = {}
	if row.plan ~= nil then
		table.insert(parts, row.plan)
	end
	if row.fetched_at ~= nil then
		local age = now - row.fetched_at
		if age < 60 then
			table.insert(parts, zeron.s("usage.updated_just_now"))
		else
			local dur = logic.compact_duration(age)
			if dur ~= nil then
				table.insert(parts, zeron.s("usage.updated_ago", { time = dur }))
			end
		end
	end
	if #parts == 0 then
		return nil
	end
	return table.concat(parts, " · ")
end

local function render_provider_row(row: logic.ProviderRow, now: number): Node
	local key = row.key
	local expandable = #row.windows > 0 or row.error_text ~= nil or row.sign_in_required
	local tone_text, badge_bg = tone_colors(row.weekly_tone)

	local summary: string
	if row.sign_in_required then
		summary = zeron.s("usage.sign_in_required")
	elseif row.summary_label ~= nil and row.summary_percent ~= nil then
		summary = `{row.summary_label} {row.summary_percent}%`
	elseif row.error_text ~= nil then
		summary = row.error_text
	else
		summary = zeron.s("usage.no_usage")
	end

	local badge_text: string? = if row.reset_badge_duration ~= nil
		then zeron.s("usage.reset_badge", { time = row.reset_badge_duration })
		else nil

	local is_expanded = function(): boolean
		return expandable and expanded_keys:get()[key] == true
	end

	local trail_children: { Node } = {}
	if badge_text ~= nil then
		table.insert(trail_children, ui.div {
			shrink = 0,
			rounded = 4,
			px = 5,
			py = 2,
			bg = badge_bg,
			ui.text {
				badge_text,
				tabular = true,
				text_size = 10,
				weight = "$font.weight.medium",
				color = tone_text,
			},
		})
	end
	table.insert(trail_children, ui.text {
		summary,
		shrink = 0,
		tabular = true,
		text_size = "$font.size.xs",
		weight = if row.weekly_tone ~= "neutral" then "$font.weight.medium" else nil,
		color = tone_text,
	})
	if expandable then
		table.insert(trail_children, ui.div {
			shrink = 0,
			color = "$text.tertiary",
			ui.show(is_expanded, Icon { name = "alt-arrow-up", size = 12 }),
			ui.show(function(): boolean
				return not is_expanded()
			end, Icon { name = "alt-arrow-down", size = 12 }),
		})
	end

	local trail = ui.row {
		shrink = 0,
		items = "center",
		gap = 6,
		table.unpack(trail_children),
	}

	local expanded_children: { Node } = {}
	for _, w in row.windows do
		table.insert(expanded_children, render_window_bar(w))
	end
	if row.sign_in_required then
		table.insert(expanded_children, ui.text {
			zeron.s("usage.reconnect_hint"),
			text_size = "$font.size.xs",
			color = "$text.tertiary",
			wrap = true,
		})
	elseif row.error_text ~= nil then
		table.insert(expanded_children, ui.text {
			row.error_text,
			text_size = "$font.size.xs",
			color = "$zeron.tone.danger.ink",
			wrap = true,
		})
	end

	local footer_text = format_meta_footer(row, now)
	if footer_text ~= nil then
		table.insert(expanded_children, ui.text {
			footer_text,
			text_size = "$font.size.xs",
			color = "$text.tertiary",
			truncate = true,
		})
	end

	return ui.column {
		w_full = true,
		PanelHome.Row {
			id = `provider-usage-row-{row.provider}`,
			lead = provider_glyph(row),
			label = row.label,
			name = `{row.label} {summary}`,
			tooltip = row.tooltip,
			on_click = if expandable
				then function()
					toggle_expanded(key)
				end
				else nil,
			trail = trail,
		},
		ui.show(
			is_expanded,
			ui.column {
				w_full = true,
				px = "$space.2",
				pt = 4,
				pb = "$space.2",
				gap = 4,
				table.unpack(expanded_children),
			}
		),
	}
end

zeron.place {
	at = "slot:zeron.panel.details",
	after = function(): Node
		ui.effect(function()
			if not zeron.window().shown then
				return
			end
			load_local(false)
			ui.on_cleanup(ui.every(CLOCK_TICK_MS, function()
				local now = os.time()
				clock_now:set(now)
				local entry = cache:peek()
				if (now - entry.loaded_at) >= RELOAD_EVERY_SEC then
					load_local(false)
				end
			end))
		end)

		local rows = ui.computed(function(): { logic.ProviderRow }
			local entry = cache:get()
			if entry.usage == nil and entry.extra_usage == nil then
				return {}
			end
			local all_settings = zeron.settings()
			local now = clock_now:get()
			return logic.build_rows(
				merge_usage(entry.usage, entry.extra_usage),
				merge_accounts(entry.accounts, entry.extra_accounts),
				all_settings,
				now,
				entry.disabled
			)
		end)

		return ui.show(
			function(): boolean
				return panel_widget_visible("provider-usage") and #rows:get() > 0
			end,
			ui.column {
				id = "provider-usage",
				w_full = true,
				pt = "$space.2",
				PanelHome.Heading {
					label = zeron.t("usage.title"),
					trail = IconButton {
						icon = "refresh",
						label = zeron.s("usage.refresh"),
						size = "sm",
						tone = "quiet",
						disabled = function(): boolean
							return refreshing:get()
						end,
						on_click = function()
							refresh_now()
						end,
					},
				},
				ui.each(rows, function(row: logic.ProviderRow): Node
					return render_provider_row(row, clock_now:peek())
				end, { w_full = true }),
			}
		)
	end,
}
