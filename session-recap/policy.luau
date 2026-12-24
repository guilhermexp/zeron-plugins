--!strict
-- Pure policy helpers for Session Recap (ported from Comet's idle_recap.rs).

local M = {}

M.MIN_DELAY_SECS = 60
M.MAX_DELAY_SECS = 600
M.DEFAULT_DELAY_SECS = 240
M.MAX_ENTRIES = 50

export type RecapEntry = {
	text: string,
	epoch: number,
	generated_at: number,
	provider: string?,
}

export type EvalResult = {
	kind: "clear" | "wait" | "arm",
	target_epoch: number?,
	fire_in_secs: number?,
}

function M.clamp_delay(raw: any): number
	local n = tonumber(raw)
	if n == nil or n ~= n then
		return M.DEFAULT_DELAY_SECS
	end
	n = math.floor(n)
	if n < M.MIN_DELAY_SECS then
		return M.MIN_DELAY_SECS
	end
	if n > M.MAX_DELAY_SECS then
		return M.MAX_DELAY_SECS
	end
	return n
end

function M.trim(s: any): string
	if type(s) ~= "string" then
		return ""
	end
	return (string.match(s, "^%s*(.-)%s*$") or "")
end

function M.is_draft_non_empty(draft: any): boolean
	if type(draft) ~= "table" then
		return false
	end
	if type(draft.text) == "string" and M.trim(draft.text) ~= "" then
		return true
	end
	if type(draft.attachments) == "table" and #draft.attachments > 0 then
		return true
	end
	return false
end

function M.evaluate_idle_recap(params: {
	enabled: boolean,
	can_generate: boolean,
	is_streaming: boolean,
	is_compacting: boolean,
	has_draft: boolean,
	message_count: number,
	entry: RecapEntry?,
	last_message_at: number?,
	delay_secs: number?,
	now: number,
}): EvalResult
	if not params.enabled then
		return { kind = "clear" }
	end
	if not params.can_generate or params.is_streaming then
		return { kind = "clear" }
	end
	local msg_count = math.max(0, math.floor(tonumber(params.message_count) or 0))
	if params.entry ~= nil and params.entry.epoch == msg_count then
		return { kind = "clear" }
	end
	if msg_count == 0 then
		return { kind = "clear" }
	end
	if params.is_compacting then
		return { kind = "wait" }
	end
	if params.has_draft then
		return { kind = "wait" }
	end

	local delay = M.clamp_delay(params.delay_secs)
	local fire_in = delay
	local last_at = tonumber(params.last_message_at)
	if last_at ~= nil and last_at > 0 and last_at <= params.now then
		local elapsed = params.now - last_at
		fire_in = math.max(0, delay - elapsed)
	end
	return {
		kind = "arm",
		target_epoch = msg_count,
		fire_in_secs = fire_in,
	}
end

function M.should_dispatch(params: {
	entry: RecapEntry?,
	in_flight_epoch: number?,
	current_epoch: number,
	is_streaming: boolean,
	is_compacting: boolean,
	has_draft: boolean,
}): boolean
	local epoch = math.max(0, math.floor(tonumber(params.current_epoch) or 0))
	if epoch == 0 then
		return false
	end
	if params.is_streaming or params.is_compacting or params.has_draft then
		return false
	end
	if params.entry ~= nil and params.entry.epoch == epoch then
		return false
	end
	if params.in_flight_epoch == epoch then
		return false
	end
	return true
end

function M.prune_recaps(recaps: any, now: number): { [string]: RecapEntry }
	if type(recaps) ~= "table" then
		return {}
	end
	local kept: { { key: string, entry: RecapEntry } } = {}
	for k, v in recaps do
		if type(k) == "string" and type(v) == "table" then
			local text = M.trim(v.text)
			local epoch = tonumber(v.epoch)
			local gen_at = tonumber(v.generated_at)
			if
				text ~= ""
				and epoch ~= nil
				and epoch > 0
				and gen_at ~= nil
				and gen_at > 0
				and gen_at <= (now + 60)
			then
				table.insert(kept, {
					key = k,
					entry = {
						text = text,
						epoch = math.floor(epoch),
						generated_at = math.floor(gen_at),
						provider = if type(v.provider) == "string" then v.provider else nil,
					},
				})
			end
		end
	end
	table.sort(kept, function(a, b)
		return a.entry.generated_at > b.entry.generated_at
	end)
	local out: { [string]: RecapEntry } = {}
	local limit = math.min(#kept, M.MAX_ENTRIES)
	for i = 1, limit do
		out[kept[i].key] = kept[i].entry
	end
	return out
end

local PROVIDER_LABELS: { [string]: string } = {
	antigravity = "Antigravity",
	["claude-code"] = "Claude",
	codex = "Codex",
	grok = "Grok",
	qwen = "Qwen",
	opencode = "OpenCode",
	pi = "Pi",
	cursor = "Cursor",
}

function M.provider_label(provider: string?): string
	if type(provider) ~= "string" or provider == "" then
		return ""
	end
	return PROVIDER_LABELS[provider] or provider
end

function M.format_timestamp(ts: number, now: number): string
	if ts <= 0 then
		return ""
	end
	local same_day = os.date("%Y-%m-%d", ts) == os.date("%Y-%m-%d", now)
	if same_day then
		return tostring(os.date("%H:%M", ts))
	end
	return tostring(os.date("%b %d, %H:%M", ts))
end

return M
