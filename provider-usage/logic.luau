--!strict
-- Pure data normalization, tone thresholds, reset formatting and pace math
-- for the Provider Usage panel widget (ported from Comet's Details Sidebar
-- usage widget to Zeron's plugin API).

local M = {}

M.RESET_SOON_HOURS = 48

export type Tone = "neutral" | "warning" | "danger"
export type BarTone = "success" | "warning" | "danger"

export type UsagePace = {
	expected_remaining_fraction: number,
	in_deficit: boolean,
	delta_percent: number,
	eta_kind: "lasts" | "limit" | "runs_out" | "none",
	eta_duration: string?,
}

export type WindowRow = {
	label: string,
	display_label: string,
	used_fraction: number,
	remaining_percent: number,
	bar_tone: BarTone,
	resets_at: number?,
	reset_duration: string?,
	reset_soon: boolean,
	pace: UsagePace?,
}

export type ProviderRow = {
	key: string,
	provider: string,
	label: string,
	mark: string?,
	account_id: string,
	account_label: string?,
	plan: string?,
	active: boolean,
	sign_in_required: boolean,
	error_text: string?,
	fetched_at: number?,
	summary_label: string?,
	summary_percent: number?,
	weekly_tone: Tone,
	reset_badge_duration: string?,
	windows: { WindowRow },
	tooltip: string?,
}

type ProviderMeta = {
	label: string,
	mark: string?,
	order: number,
	setting_id: string?,
}

local PROVIDER_META: { [string]: ProviderMeta } = {
	["claude-code"] = { label = "Claude", mark = "claude", order = 1, setting_id = "show_claude_code" },
	codex = { label = "Codex", mark = "openai", order = 2, setting_id = "show_codex" },
	cursor = { label = "Cursor", mark = "cursor", order = 3, setting_id = "show_cursor" },
	grok = { label = "Grok", mark = "grok", order = 4, setting_id = "show_grok" },
	antigravity = { label = "Antigravity", mark = "antigravity", order = 5, setting_id = "show_antigravity" },
	pi = { label = "Pi", mark = "pi", order = 6, setting_id = "show_pi" },
	opencode = { label = "OpenCode", mark = "opencode", order = 7, setting_id = "show_opencode" },
	qwen = { label = "Qwen", mark = nil, order = 8, setting_id = "show_qwen" },
	hermes = { label = "Hermes", mark = "hermes", order = 9, setting_id = "show_hermes" },
	muse = { label = "Muse", mark = "muse", order = 10, setting_id = "show_muse" },
	devin = { label = "Devin", mark = "devin", order = 11, setting_id = nil },
}

local function title_case(id: string): string
	local clean = string.gsub(id, "^acp%.", "")
	clean = string.gsub(clean, "[-_]+", " ")
	local out = string.gsub(clean, "(%a)([%w']*)", function(first: string, rest: string)
		return string.upper(first) .. rest
	end)
	return out
end

function M.provider_meta(provider: string): ProviderMeta
	local meta = PROVIDER_META[provider]
	if meta then
		return meta
	end
	return {
		label = title_case(provider),
		mark = nil,
		order = 100,
		setting_id = nil,
	}
end

-- Header tone (collapsed row summary + reset badge):
--   0%      -> neutral (exhausted; countdown badge carries the emphasis)
--   1..15%  -> danger
--   16..50% -> warning
--   51..100 -> neutral
function M.weekly_usage_tone(remaining_percent: number?): Tone
	if remaining_percent == nil then
		return "neutral"
	end
	if remaining_percent == 0 then
		return "neutral"
	elseif remaining_percent <= 15 then
		return "danger"
	elseif remaining_percent <= 50 then
		return "warning"
	end
	return "neutral"
end

-- Expanded bar fill tone:
--   <= 10% -> danger
--   <= 25% -> warning
--   > 25%  -> success
function M.bar_tone(remaining_percent: number): BarTone
	if remaining_percent <= 10 then
		return "danger"
	elseif remaining_percent <= 25 then
		return "warning"
	end
	return "success"
end

function M.to_epoch_seconds(ts: any): number?
	if type(ts) ~= "number" or ts ~= ts or ts <= 0 then
		return nil
	end
	if ts > 100000000000 then
		return math.floor(ts / 1000)
	end
	return math.floor(ts)
end

function M.compact_duration(seconds: number): string?
	if seconds <= 0 then
		return nil
	end
	local days = math.floor(seconds / 86400)
	local total_hours = math.floor(seconds / 3600)
	local hours = total_hours % 24
	local minutes = math.floor((seconds % 3600) / 60)
	if days > 0 then
		return `{days}d {hours}h`
	elseif total_hours > 0 then
		return `{total_hours}h {minutes}m`
	elseif minutes > 0 then
		return `{minutes}m`
	else
		return "<1m"
	end
end

local function format_absolute_reset(resets_at: number, now: number): string
	local left = resets_at - now
	if left < 22 * 3600 then
		return tostring(os.date("%H:%M", resets_at))
	elseif left < 7 * 86400 then
		return tostring(os.date("%a %H:%M", resets_at))
	else
		return tostring(os.date("%b %d %H:%M", resets_at))
	end
end

local function window_duration_mins(label: string): number?
	local low = string.lower(label)
	if string.find(low, "week", 1, true) then
		return 10080
	elseif string.find(low, "session", 1, true) or string.find(low, "5h", 1, true) then
		return 300
	elseif string.find(low, "month", 1, true) then
		return 43200
	end
	return nil
end

local function normalize_window_fractions(win: any): (number, number)
	local raw_used = if type(win.used) == "number" then win.used else nil
	local raw_rem = if type(win.remaining) == "number" then win.remaining else nil
	local raw_frac = if type(win.used_fraction) == "number" then win.used_fraction else nil

	if raw_used ~= nil and raw_rem ~= nil then
		-- Zeron's plugin API reports percent (0..100). If both are <= 1 and sum ~1,
		-- treat as 0..1 fractions defensively.
		local sum = raw_used + raw_rem
		if raw_used <= 1 and raw_rem <= 1 and sum > 0.9 and sum <= 1.05 then
			local used_f = math.clamp(raw_used, 0, 1)
			local rem_p = math.clamp(math.floor((1 - used_f) * 100 + 0.5), 0, 100)
			return used_f, rem_p
		end
		local used_f = math.clamp(raw_used / 100, 0, 1)
		local rem_p = math.clamp(math.floor(raw_rem + 0.5), 0, 100)
		return used_f, rem_p
	elseif raw_rem ~= nil then
		local rem_p = if raw_rem <= 1 and raw_rem > 0
			then math.clamp(math.floor(raw_rem * 100 + 0.5), 0, 100)
			else math.clamp(math.floor(raw_rem + 0.5), 0, 100)
		return math.clamp(1 - (rem_p / 100), 0, 1), rem_p
	elseif raw_used ~= nil then
		local used_f = if raw_used <= 1 and raw_used > 0 then math.clamp(raw_used, 0, 1) else math.clamp(raw_used / 100, 0, 1)
		local rem_p = math.clamp(math.floor((1 - used_f) * 100 + 0.5), 0, 100)
		return used_f, rem_p
	elseif raw_frac ~= nil then
		local used_f = math.clamp(raw_frac, 0, 1)
		local rem_p = math.clamp(math.floor((1 - used_f) * 100 + 0.5), 0, 100)
		return used_f, rem_p
	end
	return 0, 100
end

function M.derive_usage_pace(used_fraction: number, resets_at: number?, duration_mins: number?, now: number): UsagePace?
	if resets_at == nil or duration_mins == nil or duration_mins <= 0 or now >= resets_at then
		return nil
	end
	local duration_sec = duration_mins * 60
	local elapsed = now - (resets_at - duration_sec)
	if elapsed <= 0 then
		return nil
	end
	local elapsed_fraction = math.max(elapsed / duration_sec, 0.05)
	local used = math.clamp(used_fraction, 0, 1)
	local expected_used = math.clamp(elapsed_fraction, 0, 1)
	local expected_remaining = 1 - expected_used
	local delta = used - expected_used
	local rounded = math.floor(math.abs(delta) * 100 + 0.5)
	local projected_used = if used == 0 then 0 else (used / elapsed_fraction)
	local behind = used >= 1 or projected_used > 1

	local eta_kind: "lasts" | "limit" | "runs_out" | "none" = "none"
	local eta_duration: string? = nil
	if not behind then
		eta_kind = "lasts"
	elseif used >= 1 then
		eta_kind = "limit"
	else
		local remaining_window = resets_at - now
		local eta_sec = math.floor(((1 - used) / projected_used) * duration_sec)
		if eta_sec > 0 and eta_sec < remaining_window then
			eta_duration = M.compact_duration(eta_sec)
			if eta_duration ~= nil then
				eta_kind = "runs_out"
			end
		end
	end

	return {
		expected_remaining_fraction = expected_remaining,
		in_deficit = delta > 0,
		delta_percent = rounded,
		eta_kind = eta_kind,
		eta_duration = eta_duration,
	}
end

local function is_auth_error(err: string?): boolean
	if type(err) ~= "string" or err == "" then
		return false
	end
	local low = string.lower(err)
	if string.find(low, "sign-in", 1, true)
		or string.find(low, "sign in", 1, true)
		or string.find(low, "signed out", 1, true)
		or string.find(low, "expired", 1, true)
		or string.find(low, "unauth", 1, true)
	then
		return true
	end
	for digits in string.gmatch(low, "%d+") do
		if digits == "401" or digits == "403" then
			return true
		end
	end
	return false
end

local function display_window_label(label: string): string
	if label == "Week" then
		return "Weekly"
	elseif label == "Session" then
		return "5h"
	end
	return label
end

local function is_provider_visible_in_settings(provider: string, settings: { [string]: any }): boolean
	local meta = M.provider_meta(provider)
	if meta.setting_id == nil then
		return true
	end
	local val = settings[meta.setting_id]
	if val == nil then
		return true
	end
	return val == true
end

function M.build_rows(
	usage_list: { any }?,
	accounts_list: { any }?,
	settings: { [string]: any },
	now: number,
	disabled_providers: { [string]: boolean }?
): { ProviderRow }
	local accounts_by_key: { [string]: any } = {}
	if type(accounts_list) == "table" then
		for _, acc in accounts_list do
			if type(acc) == "table" and type(acc.provider) == "string" and type(acc.account) == "string" then
				accounts_by_key[`{acc.provider}|{acc.account}`] = acc
			end
		end
	end

	-- Group usage entries by provider so we pick only the active account per provider.
	local by_provider: { [string]: { any } } = {}
	if type(usage_list) == "table" then
		for _, item in usage_list do
			if type(item) == "table" and type(item.provider) == "string" then
				local list = by_provider[item.provider]
				if not list then
					list = {}
					by_provider[item.provider] = list
				end
				table.insert(list, item)
			end
		end
	end

	local show_without_windows = settings.show_without_windows == true
	local show_reset_badge = settings.show_reset_badge ~= false
	local show_pace = settings.show_pace ~= false

	local rows: { ProviderRow } = {}

	for provider, items in by_provider do
		if disabled_providers ~= nil then
			if disabled_providers[provider] == true then
				continue
			end
			if provider == "qwen" and (disabled_providers["qwen-code"] == true or disabled_providers["acp.qwen-code"] == true) then
				continue
			end
		end
		if not is_provider_visible_in_settings(provider, settings) then
			continue
		end

		-- Choose the active account ("In use"). If a single-account provider
		-- does not set `active = true`, fall back to that single non-signed-out entry.
		local chosen: any = nil
		for _, item in items do
			if item.active == true then
				chosen = item
				break
			end
		end
		if chosen == nil and #items == 1 then
			chosen = items[1]
		end
		if chosen == nil then
			for _, item in items do
				local acc = accounts_by_key[`{provider}|{tostring(item.account or "")}`]
				if not (acc and acc.signed_out == true) then
					chosen = item
					break
				end
			end
		end
		if chosen == nil then
			continue
		end

		local account_id = tostring(chosen.account or "")
		local acc_meta = accounts_by_key[`{provider}|{account_id}`]
		local signed_out = (acc_meta and acc_meta.signed_out == true) or is_auth_error(chosen.error)

		local raw_windows = if type(chosen.windows) == "table" then chosen.windows else {}
		local windows: { WindowRow } = {}
		for _, win in raw_windows do
			if type(win) == "table" and type(win.label) == "string" then
				local used_f, rem_p = normalize_window_fractions(win)
				local resets_at = M.to_epoch_seconds(win.resets_at)
				local left_sec = if resets_at ~= nil then (resets_at - now) else nil
				local reset_soon = left_sec ~= nil and left_sec <= 0
				local reset_duration = if left_sec ~= nil and left_sec > 0 then M.compact_duration(left_sec) else nil
				local pace = if show_pace and not signed_out
					then M.derive_usage_pace(used_f, resets_at, window_duration_mins(win.label), now)
					else nil
				table.insert(windows, {
					label = win.label,
					display_label = display_window_label(win.label),
					used_fraction = used_f,
					remaining_percent = rem_p,
					bar_tone = M.bar_tone(rem_p),
					resets_at = resets_at,
					reset_duration = reset_duration,
					reset_soon = reset_soon,
					pace = pace,
				})
			end
		end

		local has_windows = #windows > 0
		local has_error = type(chosen.error) == "string" and chosen.error ~= ""
		if not has_windows and not has_error and not signed_out and not show_without_windows then
			continue
		end

		-- Primary window: prefer week-labeled, otherwise first window.
		local primary: WindowRow? = nil
		for _, w in windows do
			if string.find(string.lower(w.label), "week", 1, true) then
				primary = w
				break
			end
		end
		if primary == nil and #windows > 0 then
			primary = windows[1]
		end

		local summary_label: string? = nil
		local summary_percent: number? = nil
		local weekly_tone: Tone = "neutral"
		local reset_badge_duration: string? = nil

		if primary ~= nil and not signed_out then
			summary_label = primary.label
			summary_percent = primary.remaining_percent
			weekly_tone = M.weekly_usage_tone(primary.remaining_percent)
			if show_reset_badge and primary.resets_at ~= nil then
				local left_sec = primary.resets_at - now
				if left_sec > 0 and (left_sec <= M.RESET_SOON_HOURS * 3600 or primary.remaining_percent == 0) then
					reset_badge_duration = M.compact_duration(left_sec)
				end
			end
		end

		local meta = M.provider_meta(provider)
		local account_label: string? = nil
		if acc_meta then
			if type(acc_meta.email) == "string" and acc_meta.email ~= "" then
				account_label = acc_meta.email
			elseif type(acc_meta.name) == "string" and acc_meta.name ~= "" then
				account_label = acc_meta.name
			end
		end

		local plan: string? = nil
		if type(chosen.plan) == "string" and chosen.plan ~= "" then
			plan = chosen.plan
		elseif acc_meta and type(acc_meta.plan) == "string" and acc_meta.plan ~= "" then
			plan = acc_meta.plan
		end

		local tip_lines: { string } = {}
		if account_label and plan then
			table.insert(tip_lines, `{account_label} · {plan}`)
		elseif account_label then
			table.insert(tip_lines, account_label)
		elseif plan then
			table.insert(tip_lines, plan)
		end
		for _, w in windows do
			local line = `{w.display_label}: {w.remaining_percent}% left`
			if w.resets_at ~= nil then
				line = `{line} · resets {format_absolute_reset(w.resets_at, now)}`
			end
			table.insert(tip_lines, line)
		end
		if has_error then
			table.insert(tip_lines, tostring(chosen.error))
		end

		local display_label = if provider == "opencode" and plan == "OpenCode Go"
			then "OpenCode Go"
			else meta.label

		table.insert(rows, {
			key = `{provider}|{account_id}`,
			provider = provider,
			label = display_label,
			mark = meta.mark,
			account_id = account_id,
			account_label = account_label,
			plan = plan,
			active = chosen.active == true,
			sign_in_required = signed_out,
			error_text = if has_error then tostring(chosen.error) else nil,
			fetched_at = M.to_epoch_seconds(chosen.fetched_at),
			summary_label = summary_label,
			summary_percent = summary_percent,
			weekly_tone = weekly_tone,
			reset_badge_duration = reset_badge_duration,
			windows = windows,
			tooltip = if #tip_lines > 0 then table.concat(tip_lines, "\n") else nil,
		})
	end

	table.sort(rows, function(a: ProviderRow, b: ProviderRow)
		local ma = M.provider_meta(a.provider)
		local mb = M.provider_meta(b.provider)
		if ma.order ~= mb.order then
			return ma.order < mb.order
		end
		return a.label < b.label
	end)

	return rows
end

return M
