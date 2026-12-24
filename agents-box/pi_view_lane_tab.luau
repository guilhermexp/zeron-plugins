-- Generated locally by build_pi_views.py for Zeron 0.3.33.
local version = (ui.shared("about", {}):peek() or {}).app_version
if version and version ~= "" and version ~= "0.3.33" then
    return require("@app-original/screens/chat/lane_tab")
end
local piHistory = (function()
-- Presentation only. A tool receipt belongs to one conversation and one
-- complete call id. Never derive identity or success from output text.
local H = {}
local TTL = 60

function H.index(rows)
    local chats = {}
    for _, r in ipairs(rows or {}) do
        if type(r) == "table" and type(r.chat) == "string" and type(r.id) == "string"
            and r.id ~= "" and type(r.kind) == "string" then
            local map = chats[r.chat] or {}
            chats[r.chat] = map
            if map[r.id] ~= nil then
                map[r.id] = false
            else
                map[r.id] = r
            end
        end
    end
    return chats
end

local function nameOf(info, fallback)
    if type(info.label) == "string" and info.label ~= "" then return info.label end
    return fallback
end

local function describe(row, info)
    if not info or row.subagent or row.kind == "thought" then return row end
    local t = row
    local kind = info.kind
    if row.kind == "exec" and row.verb == "Used" then
        local function as(icon, verb, label)
            t = table.clone(row)
            t.kind, t.verb, t.target = icon, verb, label
            -- ds/activity captures the icon and verb when it mounts the row.
            t._list_key = "pi:" .. row.id .. ":" .. icon .. ":" .. verb .. ":" .. (label or "")
        end
        if kind == "subagent" and row.target == "subagent" then
            local name = nameOf(info, "Pi")
            if type(info.count) == "number" and info.count > 1 then
                name = name .. " × " .. tostring(info.count)
            end
            as("agent", "Ran a subagent", name)
        elseif kind == "subagent_launch" and row.target == kind then
            as("exec", "Checked launch", nameOf(info, "Pi"))
        elseif kind == "bg_run" and row.target == kind then
            as("exec", "Ran", nameOf(info, "Background"))
        elseif kind == "todo" and row.target == kind then
            local view = info.label == "list" or info.label == "get" or info.label == "read"
            as("todo", view and "Read the plan" or "Updated the plan", nil)
        elseif kind == "codemode" and row.target == kind then
            as("exec", "Ran", "Codemode")
        end
    end
    if info.failed == true and not t.failed then
        if t == row then t = table.clone(row) end
        t.failed = true
    end
    return t
end

-- A native Activity only spins its final tool. Separate work that outlives
-- the turn, and keep prose/reasoning out of command counts.
local function partition(t, r)
    if t.kind == "thought" then return "thought" end
    if r and (r.kind == "subagent" or r.kind == "bg_run") then return "task/" .. t.id end
    if t.kind == "agent" then return "agents" end
    return "tools"
end

local function groups(block, byId, result)
    local tools = block.tools
    local first = #result + 1
    local bucket, current, changed
    for i, original in ipairs(tools) do
        local info = byId[original.id]
        local t = describe(original, info)
        local part = partition(t, info)
        if bucket ~= part then
            current = {kind="tools", id=block.id, tools={}}
            result[#result+1] = current
            bucket = part
        end
        current.tools[#current.tools+1] = t
        local live = i == #tools and block.live == true
        if info and not t.subagent then
            if info.finished or info.failed then live = false end
            if info.active and (info.kind == "subagent" or info.kind == "bg_run") then live = true end
        end
        current.live = live
        if t ~= original then changed = true end
    end
    if first > #result then result[first] = block; return end
    if first == #result and not changed and current.live == (block.live == true) then
        result[first] = block
        return
    end
    for i=first,#result do
        local piece = result[i]
        local copy = table.clone(block)
        -- Retain the native disclosure key on the original group. Only
        -- additional pieces created by a split need independent keys.
        if i ~= first then copy.id = block.id .. ":pi:" .. piece.tools[1].id end
        copy.tools, copy.live, copy.summary = piece.tools, piece.live, nil
        result[i] = copy
    end
end

local function linked(tools, byId)
    for _, t in ipairs(tools) do
        if byId[t.id] then return true end
    end
    return false
end

local function blocks(list, byId, streaming)
    local out = {}
    local changed = false
    for _, block in ipairs(list) do
        local start = #out
        if block.kind == "tools" and type(block.tools) == "table"
            and (streaming or linked(block.tools, byId)) then
            groups(block, byId, out)
        elseif block.kind == "work" and type(block.blocks) == "table" then
            local nested = blocks(block.blocks, byId, streaming)
            if nested ~= block.blocks then
                local updated = table.clone(block)
                updated.blocks = nested
                local children = {}
                for _, inner in ipairs(nested) do
                    if inner.live then updated.live = true end
                    for _, child in ipairs(inner.tools or {}) do children[#children+1] = child end
                end
                updated.tools = children
                if updated.live then updated.summary = nil end
                out[#out+1] = updated
            else
                out[#out+1] = block
            end
        else
            out[#out+1] = block
        end
        if #out ~= start + 1 or out[#out] ~= block then changed = true end
    end
    return changed and out or list
end

function H.project(messages, session, chat, batch, now, hydrate)
    if type(session) ~= "table" or session.harness ~= "pi" or session.id ~= chat
        or type(chat) ~= "string" then return messages end
    local byId = {}
    if type(batch) == "table" and type(batch.at) == "number" and batch.at <= now
        and now - batch.at <= TTL and type(batch.chats) == "table" then
        byId = batch.chats[chat] or {}
    end
    local out = messages
    -- Avoid rebuilding the full history on every streamed token.
    local from = math.max(#messages-31,1)
    for i = #messages,from,-1 do
        local m = messages[i]
        if m.role == "assistant" and (m.streaming or next(byId)) then
            local full = m.blocks
            if not full and m.runs and hydrate and i >= #messages-5 and next(byId) then
                full = hydrate(m)
            end
            local expanded = full and blocks(full,byId,m.streaming)
            local compact = m.compact and blocks(m.compact,byId,m.streaming)
            if m.streaming == true or expanded ~= full or compact ~= m.compact then
                local copy = table.clone(m)
                -- Disclosure lasts for the reply. The spinner belongs to a tool.
                if m.streaming == true then copy.pi_streaming = true end
                if expanded ~= full then copy.blocks, copy.runs = expanded, nil end
                copy.compact = compact
                if out == messages then out = table.clone(messages) end
                out[i] = copy
            end
        end
    end
    return out
end
-- Only Transcript consumes this computed list. Composer, find, pending
-- messages and the turn clock retain their original writable shared state.
function H.bind(native, session, which)
    local store = ui.shared("plugin.agents-box.store", {})
    local tick = ui.use_state(os.time())
    local cache = {}
    ui.effect(function()
        ui.on_cleanup(ui.every(10000, function() tick:set(os.time()) end))
    end)
    local function hydrate(m)
        local held = cache[m.id]
        if held and held.runs == m.runs then return held.blocks end
        local ok, list = pcall(ui.call_sync, "chat.reply_blocks", m.id)
        if not ok or type(list) ~= "table" or #list == 0 then return nil end
        cache[m.id] = {runs=m.runs, blocks=list}
        return list
    end
    local previous
    return ui.computed(function()
        local s, list = session:get(), native:get()
        if not s or s.harness ~= "pi" or s.id ~= which() then
            if previous then cache, previous = {}, nil end
            return list
        end
        if previous ~= s.id then cache = {}; previous = s.id end
        -- Hold only the six most recent messages eligible for hydration.
        if next(cache) then
            local kept = {}
            for i = #list, math.max(1, #list-5), -1 do
                local m = list[i]
                if m.id and m.runs and not m.blocks then kept[m.id] = cache[m.id] end
            end
            cache = kept
        end
        local batch = (store:get() or {}).pi_stream
        local now = math.max(tick:get(),os.time())
        local ok, value = pcall(H.project,list,s,s.id,batch,now,hydrate)
        if not ok then return list end
        return value
    end)
end

return H

end)()
-- Begin native view with local Transcript and Activity.
--!strict

local ds = require("@ds")
local Dictation = require("@app/screens/chat/dictation")
local T = (function()
local opened_at = 0
local Icon = require("@ds/icon")
local Markdown = require("@ds/markdown")
local UserMessage = require("@ds/user_message")
local Lightbox = require("@ds/lightbox")
local ReplyPicture = require("@ds/reply_picture")
local Visual = require("@ds/visual")
local Activity = (function()
local tree_line = require("@ds/tree_line")
local control = require("@ds/control")
local Icon = require("@ds/icon")
local FadeText = require("@ds/fade_text")
local status = require("@ds/status")
local ToolDetail = require("@ds/tool_detail")
local Markdown = require("@ds/markdown")
local locale = require("@ds/locale")
local ReplyPicture = require("@ds/reply_picture")
local FoldButton = require("@ds/fold_button")
local Tooltip = require("@ds/tooltip")
local motion = require("@ds/motion")

type Kind = "exec" | "read" | "edit" | "write" | "search" | "glob" | "web" | "todo" | "agent" | "thought" | "cloud" | "git"
type Tool = {
	id: string,
	kind: Kind,
	verb: string,
	subagent: { ref: string, title: string?, status: string? }?,
	target: string?,
	call: string?,
	call_raw: string?,
	copy_command: string?,
	prose: boolean?,
	live: boolean?,
	added: number?,
	removed: number?,
	failed: boolean?,
	review: { status: string, risk: string?, reason: string? }?,
	output: string?,
	exit_code: number?,
	output_ref: string?,
	output_bytes: number?,
	diff_ref: string?,
	stats: { ToolDetail.Stat }?,
	diff: ToolDetail.Diff?,
	pictures: { { path: string, name: string? } }?,
}

type Writing = { words: (id: string) -> string?, seeded: () -> boolean }

type Props = {
	tools: () -> { Tool },
	live: (() -> boolean)?,
	pi_streaming: (() -> boolean)?,
	worked: (() -> number?)?,
	summary: (() -> string?)?,
	key: string?,
	body: (() -> Node)?,
	open_subagent: ((sub: any) -> ())?,
	pictures: ReplyPicture.Pictures?,
	thought: Writing?,
	window: Window?,
}

type Window = { key: string, view: Ref, offset: State<number>, at_end: State<boolean>?, row: Ref? }

local GLYPH: { [Kind]: Icon.Name } = {
	exec = "terminal",
	read = "document",
	edit = "pen",
	write = "document-add",
	search = "search",
	glob = "folder-with-files",
	web = "global",
	todo = "checklist",
	agent = "side-chat",
	thought = "chat-round-line",
	cloud = "cloud",
	git = "git-branch",
}

local TREE = tree_line.TREE
local LOADER = TREE.loader
local TRUNK, BEND, BRANCH_END = TREE.trunk, TREE.bend, TREE.tip
local GLYPH_LEFT, GLYPH_SIZE = TREE.glyph_left, TREE.glyph
local GUTTER = TREE.gutter
local ROW, HEADER = TREE.row, TREE.header
local FOLD = 200
local ENTER: any = { opacity = { 0, 1 }, y = { -6, 0 }, duration = 360, ease = "outExpo" }

local KEPT_MOST = 8192
local MEASURED: { [string]: number } = {}
local kept_count: { [any]: number } = {}
local function kept_set(t: { [string]: any }, k: string, value: any)
	if t[k] == nil then
		local n = (kept_count[t] or 0) + 1
		if n > KEPT_MOST then
			table.clear(t)
			n = 1
		end
		kept_count[t] = n
	end
	t[k] = value
end

local PHRASES: { { kind: Kind, key: string } } = {
	{ kind = "thought", key = "ds.activity.phrase.thought" },
	{ kind = "search", key = "ds.activity.phrase.search" },
	{ kind = "glob", key = "ds.activity.phrase.glob" },
	{ kind = "read", key = "ds.activity.phrase.read" },
	{ kind = "exec", key = "ds.activity.phrase.exec" },
	{ kind = "edit", key = "ds.activity.phrase.edit" },
	{ kind = "write", key = "ds.activity.phrase.write" },
	{ kind = "web", key = "ds.activity.phrase.web" },
	{ kind = "todo", key = "ds.activity.phrase.todo" },
	{ kind = "agent", key = "ds.activity.phrase.agent" },
}

local function summary(tools: { Tool }): string
	local counts: { [string]: number } = {}
	local failed = 0
	for _, t in tools do
		counts[t.kind] = (counts[t.kind] or 0) + 1
		if t.failed then
			failed += 1
		end
	end
	local parts: { string } = {}
	for _, p in PHRASES do
		local n = counts[p.kind]
		if n then
			table.insert(parts, locale.s(p.key, { n = n }))
		end
	end
	if failed > 0 then
		table.insert(parts, locale.s("ds.activity.failed", { n = tostring(failed) }))
	end
	local s = table.concat(parts, " · ")
	return string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
end

local function line_of(t: Tool): string
	return (string.gsub(t.target or "", "%s+", " "))
end

local function tool_pictures(now: () -> Tool, shown: ReplyPicture.Pictures): Node
	local function entries(): { ReplyPicture.Entry }
		local out = {}
		for _, it in now().pictures or {} do
			table.insert(out, { src = it.path, alt = it.name or "" })
		end
		return out
	end
	local t = now()
	local group_id = (t :: any)._list_key or t.id or ""
	return ReplyPicture.Thumbs { pictures = shown, items = entries, group = `tool:{group_id}`, set = entries }
end

local Opened = ui.component(function(props: { now: () -> Tool, pictures: ReplyPicture.Pictures? }): Node
	local now = props.now
	local pictures = props.pictures
	return ui.column {
		w_full = true,
		min_w = 0,
		if pictures
			then ui.show(
				function(): boolean
					local list = now().pictures
					return list ~= nil and #list > 0
				end,
				function(): Node
					return ui.div {
						px = "$space.3",
						py = "$space.2",
						tool_pictures(now, pictures),
					}
				end
			)
			else nil,
		ui.show(
			function(): boolean
				return ToolDetail.has(now() :: any)
			end,
			function(): Node
				return ToolDetail.ToolDetail { tool = now :: any, embedded = true }
			end
		),
	}
end)

local function single_line_command(t: Tool): string
	local raw = if type(t.call_raw) == "string" and t.call_raw ~= ""
		then t.call_raw
		elseif type(t.call) == "string" and t.call ~= "" then t.call
		else (t.target or "")
	local nl = string.find(raw, "\n", 1, true)
	local first = if nl then string.sub(raw, 1, nl - 1) else raw
	return (string.gsub(first, "%s+$", ""))
end

local function copy_command_text(t: Tool): string
	if type(t.copy_command) == "string" and t.copy_command ~= "" then
		return t.copy_command
	end
	return ""
end

local function target_line(now: () -> Tool): Node
	return ui.row {
		shrink = 1,
		min_w = 0,
		overflow = "hidden",
		items = "center",
		fade_x = { 0, 24 },
		fade_overflow = true,
		ui.text {
			function(): string
				return line_of(now())
			end,
			shrink = 0,
			literal = true,
			font = "$font.mono",
			text_size = "$font.size.sm",
			color = "$text.primary",
		},
	}
end

local BRANCHES: { [string]: any } = {}
local function branch_of(h: number, on: boolean): any
	local k = `{h}:{on}`
	local path = BRANCHES[k]
	if path == nil then
		path = tree_line.branch { x = TRUNK, mid = ROW / 2, tip = BRANCH_END, h = h, bend = BEND, on = on }
		kept_set(BRANCHES, k, path)
	end
	return path
end

local CALLS_OPEN = ui.state("activity_calls_open", {} :: { [string]: boolean })
local GROUPS_CHOSEN = ui.state("activity_groups_chosen", {} :: { [string]: boolean })
local anon_gen = 0

local THOUGHT_LINES = 4
local THOUGHT_FADE = 1.5
local THOUGHT_BUTTON = FoldButton.HEIGHT
local THOUGHT_ROOM = THOUGHT_BUTTON + 6
local THOUGHT_GAP = 12

local GAP = "\n%s*\n"
local EDGE = 64
local function gap_counter(): (text: string) -> number
	local seen, seen_len = "", 0
	local settled, from = 0, 1
	local head, tail = "", ""
	local counted = 0
	return function(text: string): number
		if text == seen then
			return counted
		end
		if not (seen_len > 0
			and #text > seen_len
			and string.sub(text, 1, #head) == head
			and string.sub(text, seen_len - #tail + 1, seen_len) == tail)
		then
			settled, from = 0, 1
		end
		local n = settled
		local at = from
		while true do
			local s, e = string.find(text, GAP, at)
			if not s or not e then
				break
			end
			n += 1
			if e < #text then
				settled, from = n, e + 1
			end
			at = e + 1
		end
		local q = #text
		while q >= from do
			local b = string.byte(text, q)
			if b ~= 32 and b ~= 9 and b ~= 10 and b ~= 13 and b ~= 11 and b ~= 12 then
				break
			end
			q -= 1
		end
		from = math.max(from, q + 1)
		seen, seen_len, counted = text, #text, n
		head = string.sub(text, 1, EDGE)
		tail = string.sub(text, math.max(1, #text - EDGE + 1))
		return n
	end
end

local function fallback_identity(t: any): string?
	if type(t.execution_key) == "string" and t.execution_key ~= "" then
		return `exec:{#t.execution_key}:{t.execution_key}`
	end
	if type(t.output_ref) == "string" and t.output_ref ~= "" then
		return `out:{#t.output_ref}:{t.output_ref}`
	end
	if type(t.diff_ref) == "string" and t.diff_ref ~= "" then
		return `diff:{#t.diff_ref}:{t.diff_ref}`
	end
	if type(t.subagent) == "table" and type(t.subagent.ref) == "string" and t.subagent.ref ~= "" then
		return `sub:{#t.subagent.ref}:{t.subagent.ref}`
	end
	return nil
end

type DirtyEntry = {
	ref: any,
	id: any,
	kind: any,
	verb: any,
	target: any,
	call: any,
	out: any,
	diff: any,
	stats: any,
	pictures: any,
	key: string,
}

local function same_row_snapshot(e: DirtyEntry, t: any): boolean
	return e.id == t.id
		and e.kind == t.kind
		and e.verb == t.verb
		and e.target == t.target
		and e.call == t.call
		and e.out == t.output
		and e.diff == t.diff
		and e.stats == t.stats
		and e.pictures == t.pictures
end

local function key_of(t: any): string
	if type(t) ~= "table" then
		return ""
	end
	return (t._list_key or t.id or "") :: string
end

local function thought_row(
	now: () -> Tool,
	below: () -> boolean,
	writing: Writing?,
	group: string?,
	resized: ((size: { w: number, h: number }) -> ())?
): Node
	local id = key_of(now())
	local line = ui.theme.get("zeron.prose.small.line") :: number
	local folded_h = THOUGHT_LINES * line
	local body = ui.ref()
	local function is_open(): boolean
		return CALLS_OPEN:get()[id] == true
	end
	local function set_open(on: boolean)
		CALLS_OPEN:set_key(id, if on then true else nil)
	end
	local function live(): boolean
		return now().live == true
	end
	local function words(): string
		local arriving = if writing then writing.words(id) else nil
		return arriving or now().call or now().verb
	end
	local long = ui.computed(function(): boolean
		return (body.height or 0) > folded_h + 0.5
	end)
	local function folded(): boolean
		return long:get() and not is_open()
	end
	local gaps = gap_counter()
	local function lines(): number
		return math.max(1, math.floor(((body.height or 0) - gaps(words()) * THOUGHT_GAP) / line + 0.5))
	end
	local function window(): number
		if (body.height or 0) <= 0 and not is_open() then
			return folded_h
		end
		return if folded() then folded_h else 1e6
	end
	local function rise(): number
		return 0
	end
	local function fade(): { number }
		if not folded() then
			return { 0, 0 }
		end
		local px = line * THOUGHT_FADE
		return { 0, px }
	end
	local function label(): string
		return if is_open() then locale.s("ds.activity.show_fewer_lines") else locale.s("ds.activity.show_all_lines", { n = tostring(lines()) })
	end
	return ui.column {
		w_full = true,
		relative = true,
		class = "thought",
		on_resize = resized,
		ui.canvas {
			absolute = true,
			left = 0,
			top = 0,
			bottom = 0,
			w = TRUNK + 1,
			pointer_events = "none",
			draw = function(c, _, h)
				if below() then
					c:rect(TRUNK - 0.5, 0, 1, h, "$zeron.tree")
				end
			end,
		},
		ui.div {
			w_full = true,
			min_w = 0,
			pl = ui.raw(GUTTER, "where a tool's words start, past the tree's gutter"),
			py = ui.raw((ROW - line) / 2, "the first line's middle on the branch, as a tool's line is"),
			ui.column {
				relative = true,
				w_full = true,
				min_w = 0,
				ui.column {
					class = "thought-words",
					w_full = true,
					min_w = 0,
					overflow = "hidden",
					max_h = window,
					layout = "height",
					layout_clip = true,
					layout_duration = 260,
					layout_ease = "outQuart",
					fade = fade,
					ui.column {
						ref = body,
						class = "thought-body",
						w_full = true,
						min_w = 0,
						shrink = 0,
						y = rise,
						Markdown {
							text = words,
							key = if now().live then `thought:{group or ""}:{id}` else nil,
							veil = now().live == true,
							veil_seed = if writing then writing.seeded() else nil,
							small = true,
							ink = "$text.secondary",
						},
					},
				},
				ui.div {
					w_full = true,
					shrink = 0,
					h = function(): number
						return if long:get() then THOUGHT_ROOM else 0
					end,
				},
				ui.show(
					long,
					FoldButton.FoldButton {
						label = label,
						open = is_open,
						on_click = function()
							set_open(not is_open())
						end,
						place = { absolute = true, left = 0, bottom = 0 },
					}
				),
			},
		},
	}
end

local OPENS: { [string]: boolean } = { exec = true, read = true, edit = true, write = true, search = true, glob = true, web = true }
local COUNTS: { [string]: boolean } = { edit = true, write = true }

local REVIEW_TONE: { [string]: string } = {
	reviewing = "$text.tertiary",
	approved = "$text.secondary",
	denied = "$danger",
	["timed-out"] = "$warning",
}
local function reviewed(now: () -> Tool): () -> boolean
	return function(): boolean
		return now().review ~= nil
	end
end
local function review_glyph(now: () -> Tool, size: number): Node
	local function review(): any
		return now().review
	end
	return ui.div {
		color = function(): string
			local r = review()
			return if r then REVIEW_TONE[r.status] or "$text.secondary" else "$text.secondary"
		end,
		tooltip = Tooltip {
			function(): string
				local r = review()
				if not r then
					return ""
				end
				local lines = { locale.s(`ds.activity.review.{r.status}`), locale.s(`ds.activity.review.{r.status}_hint`) }
				if r.risk then
					table.insert(lines, locale.s("ds.activity.review.risk", { risk = r.risk }))
				end
				if r.reason then
					table.insert(lines, r.reason)
				end
				return table.concat(lines, "\n")
			end,
		},
		Icon { name = "shield-check", size = size },
	}
end

local function row(
	now: () -> Tool,
	below: () -> boolean,
	running: () -> boolean,
	open_subagent: ((sub: any) -> ())?,
	writing: Writing?,
	group: string?,
	resized: ((size: { w: number, h: number }) -> ())?,
	settled: boolean?,
	pictures: ReplyPicture.Pictures?
): Node
	local t = now()
	if t.kind == "thought" then
		return thought_row(now, below, writing, group, resized)
	end
	local function tint(): string
		return if now().failed then "$danger" else "$text.secondary"
	end
	local id = key_of(t)
	local function has_call(): boolean
		return now().call ~= nil
	end
	local function has_detail(): boolean
		return ToolDetail.has(now() :: any)
	end
	local function has_pictures(): boolean
		local list = now().pictures
		return pictures ~= nil and list ~= nil and #list > 0
	end
	local function has_expandable(): boolean
		return has_call() or has_detail() or has_pictures()
	end
	local function showing(): boolean
		if not has_expandable() then
			return false
		end
		return CALLS_OPEN:get()[id] == true
	end
	local function lane(): any
		return if open_subagent then (now() :: any).subagent else nil
	end
	local opens = t.call ~= nil or lane() ~= nil or OPENS[t.kind] == true or has_pictures()
	local verb_text = t.verb or ""
	local label: string | () -> string = if t.target then `{verb_text} {line_of(t)}` else verb_text
	local verb: string | () -> string = verb_text
	if t.kind == "cloud" or t.kind == "git" then
		verb = function(): string
			return now().verb or ""
		end
		label = verb
	end
	if open_subagent and t.kind == "agent" then
		label = function(): string
			local sub = lane()
			if sub then
				return locale.s("ds.activity.open_subagent", { title = sub.title or locale.s("ds.activity.subagent") })
			end
			local n = now()
			local v = n.verb or ""
			return if n.target then `{v} {line_of(n)}` else v
		end
	end
	local function toggle()
		local sub = lane()
		if sub and open_subagent then
			open_subagent(sub)
			return
		end
		if has_expandable() then
			CALLS_OPEN:set_key(id, if showing() then nil else true)
		end
	end
	local function glyph_node(): Node
		return ui.div {
			w = GLYPH_SIZE,
			h = GLYPH_SIZE,
			shrink = 0,
			items = "center",
			justify = "center",
			ui.show(
				reviewed(now),
				function(): Node
					return review_glyph(now, GLYPH_SIZE)
				end,
				function(): Node
					return ui.div {
						color = tint,
						if settled
							then Icon { name = GLYPH[t.kind], size = GLYPH_SIZE }
							else ui.show(
								running,
								function(): Node
									return status.StatusIcon { kind = "working", size = GLYPH_SIZE }
								end,
								function(): Node
									return Icon {
										name = GLYPH[t.kind],
										size = GLYPH_SIZE,
									}
								end
							),
					}
				end
			),
		}
	end
	local function standard_header(): Node
		return ui.button {
			w_full = true,
			min_w = 0,
			h = ROW - 2,
			pl = "$zeron.space.snug",
			pr = "$space.2",
			gap = "$space.2",
			items = "center",
			overflow = "hidden",
			bg = function(): string
				return if showing() then "$surface.base" else "#00000000"
			end,
			hover = if opens then { bg = "$hover" } else { bg = "#00000000" },
			active = if opens then { bg = "$pressed" } else { bg = "#00000000" },
			focusable = opens,
			focus = if opens then control.ring else { border = 0 },
			selectable = false,
			label = label,
			expanded = if opens then showing else nil,
			cursor = if opens then "pointer" else nil,
			on_click = toggle,
			glyph_node(),
			ui.row {
				grow = 1,
				min_w = 0,
				gap = "$space.1",
				items = "center",
				ui.text {
					verb,
					literal = true,
					shrink = 0,
					text_size = "$font.size.sm",
					color = "$text.secondary",
				},
				if t.target
					then target_line(now)
					else ui.show(
					function(): boolean
						return now().target ~= nil
					end,
					function(): Node
						return FadeText {
							function(): string
								return line_of(now())
							end,
							literal = true,
							shrink = 1,
							font = "$font.mono",
							text_size = "$font.size.sm",
							color = "$text.primary",
						}
					end
				),
				if COUNTS[t.kind] or t.added ~= nil
					then ui.show(
					function(): boolean
						return now().added ~= nil
					end,
					function(): Node
						return ui.text {
							function(): string
								return `+{now().added or 0}`
							end,
							shrink = 0,
							tabular = true,
							font = "$font.mono",
							text_size = "$font.size.xs",
							color = "$success",
						}
					end
				)
					else nil,
				if COUNTS[t.kind] or t.removed ~= nil
					then ui.show(
					function(): boolean
						local r = now().removed
						return r ~= nil and r > 0
					end,
					function(): Node
						return ui.text {
							function(): string
								return `−{now().removed or 0}`
							end,
							shrink = 0,
							tabular = true,
							font = "$font.mono",
							text_size = "$font.size.xs",
							color = "$danger",
						}
					end
				)
					else nil,
			},
			ui.show(
				function(): boolean
					return lane() == nil and has_expandable()
				end,
				function(): Node
					return ui.div {
						w = 14,
						h = 14,
						shrink = 0,
						items = "center",
						justify = "center",
						color = function(): string
							return if showing() then "$text.secondary" else "$text.tertiary"
						end,
						Icon {
							name = function()
								return if showing() then "alt-arrow-down" else "alt-arrow-right"
							end,
							size = 12,
						},
					}
				end
			),
			ui.show(
				function(): boolean
					return lane() ~= nil
				end,
				function(): Node
					return ui.div {
						w = 14,
						h = 14,
						shrink = 0,
						items = "center",
						justify = "center",
						color = "$text.tertiary",
						Icon { name = "arrow-up-right", size = 12 },
					}
				end
			),
		}
	end
	local function expanded_exec_header(): Node
		return ui.row {
			w_full = true,
			min_w = 0,
			h = ROW - 2,
			pl = "$zeron.space.snug",
			pr = "$space.1",
			gap = "$space.2",
			items = "center",
			bg = "$surface.base",
			ui.row {
				grow = 1,
				min_w = 0,
				gap = "$space.1",
				items = "center",
				ui.button {
					h = 24,
					p = 0,
					gap = "$space.2",
					shrink = 0,
					items = "center",
					rounded = "$radius.sm",
					bg = "#00000000",
					color = "$text.secondary",
					hover = { bg = "#00000000", color = "$text.primary" },
					active = { bg = "#00000000", color = "$text.primary" },
					focus = control.ring,
					selectable = false,
					label = label,
					expanded = true,
					cursor = "pointer",
					on_click = toggle,
					glyph_node(),
					ui.text {
						verb,
						literal = true,
						shrink = 0,
						text_size = "$font.size.sm",
					},
				},
				ui.scroll_x {
					grow = 1,
					min_w = 0,
					fade_x = { 12, 24 },
					fade_overflow = true,
					class = "tool-command-scroll",
					ui.presence(function(): string
						return single_line_command(now())
					end, function(cmd: string): Node
						return ToolDetail.highlighted_node(cmd, "shell", {
							shrink = 0,
							pr = "$space.2",
							color = "$text.primary",
						})
					end),
				},
			},
			ui.row {
				shrink = 0,
				gap = ui.raw(2, "tight icon pair"),
				items = "center",
				selectable = false,
				ui.show(
					function(): boolean
						local c = now().copy_command
						return type(c) == "string" and c ~= ""
					end,
					function(): Node
						return ToolDetail.CopyButton {
							text = function(): string
								return copy_command_text(now())
							end,
							compact = true,
						}
					end
				),
				ui.button {
					label = locale.t("common.close"),
					w = 22,
					h = 22,
					p = 0,
					shrink = 0,
					items = "center",
					justify = "center",
					rounded = "$radius.sm",
					bg = "#00000000",
					color = "$text.tertiary",
					hover = { bg = "$hover", color = "$text.primary" },
					active = { bg = "$pressed" },
					focus = control.ring,
					cursor = "pointer",
					selectable = false,
					on_click = toggle,
					Icon { name = "alt-arrow-down", size = 12 },
				},
			},
		}
	end
	return ui.column {
		w_full = true,
		relative = true,
		on_resize = resized,
		ui.canvas {
			absolute = true,
			left = 0,
			top = 0,
			bottom = 0,
			w = BRANCH_END + 1,
			pointer_events = "none",
			draw = function(c, _, h)
				c:fill(branch_of(h, below()), "$zeron.tree")
			end,
		},
		ui.column {
			w_full = true,
			pl = ui.raw(BRANCH_END, "past the tree's branch"),
			pb = function(): string | number
				return if showing() then "$zeron.space.tight" else 0
			end,
			ui.column {
				w_full = true,
				min_w = 0,
				rounded = "$radius.lg",
				overflow = "hidden",
				border = 1,
				border_color = function(): string
					return if showing() then "$zeron.prose.code.edge" else "#00000000"
				end,
				bg = function(): string
					return if showing() then "$zeron.prose.code.bg" else "#00000000"
				end,
				if t.kind == "exec"
					then ui.show(showing, expanded_exec_header, standard_header)
					else standard_header(),
				ui.show(showing, function(): Node
					return Opened { now = now, pictures = pictures }
				end),
			},
		},
	}
end



return ui.component(function(props: Props): Node
	local live = props.live or function()
		return false
	end
	local own = ui.use_state(nil :: boolean?)
	local key = props.key
	local function choice(): boolean?
		return if key then GROUPS_CHOSEN:get()[key] else own:get()
	end
	local function choose(on: boolean)
		if key then
			GROUPS_CHOSEN:set_key(key, on)
		else
			own:set(on)
		end
	end
	local function open(): boolean
		local c = choice()
		if c ~= nil then
			return c
		end
		return live() or (props.pi_streaming ~= nil and props.pi_streaming())
	end
	local opened = ui.computed(open)
	local group_key = key or tostring(own)
	local prev_dirty: { DirtyEntry }? = nil
	local tools = ui.computed(function(): { Tool }
		local raw = props.tools()
		if type(raw) ~= "table" then
			prev_dirty = nil
			return {}
		end
		local n_raw = #raw
		if n_raw == 0 then
			prev_dirty = nil
			return raw
		end
		if n_raw == 1 then
			local first = raw[1]
			if type(first) == "table" and type(first.id) == "string" and first.id ~= "" then
				prev_dirty = nil
				return raw
			end
		end
		local id_counts: { [string]: number } = {}
		local dirty = false
		for i = 1, n_raw do
			local t = raw[i]
			if type(t) ~= "table" or type(t.id) ~= "string" or t.id == "" or id_counts[t.id] ~= nil then
				dirty = true
				break
			end
			id_counts[t.id] = 1
		end
		if not dirty then
			prev_dirty = nil
			return raw
		end
		table.clear(id_counts)
		local fb_counts: { [string]: number } = {}
		local rows: { any } = {}
		for i = 1, n_raw do
			local t = raw[i]
			if type(t) == "table" then
				table.insert(rows, t)
				if type(t.id) == "string" and t.id ~= "" then
					id_counts[t.id] = (id_counts[t.id] or 0) + 1
				end
				local fb = fallback_identity(t)
				if fb then
					fb_counts[fb] = (fb_counts[fb] or 0) + 1
				end
			end
		end
		local used_keys: { [string]: boolean } = {}
		local assigned: { [number]: string } = {}
		local pending: { number } = {}
		for i = 1, #rows do
			local t = rows[i]
			if type(t.id) == "string" and t.id ~= "" and id_counts[t.id] == 1 then
				used_keys[t.id] = true
			end
		end
		for i = 1, #rows do
			local t = rows[i]
			if type(t.id) == "string" and t.id ~= "" and id_counts[t.id] == 1 then
				continue
			end
			local fb = fallback_identity(t)
			if fb and fb_counts[fb] == 1 then
				local k = `{group_key}\0fb\0{fb}`
				if not used_keys[k] then
					used_keys[k] = true
					assigned[i] = k
					continue
				end
			end
			table.insert(pending, i)
		end
		local next_dirty: { DirtyEntry } = {}
		if #pending > 0 then
			local prev = prev_dirty
			local prev_used: { [number]: boolean } = {}
			if prev and #prev > 0 then
				local by_ref: { [any]: { number } } = {}
				for pi = 1, #prev do
					local r = prev[pi].ref
					local list = by_ref[r]
					if not list then
						list = {}
						by_ref[r] = list
					end
					table.insert(list, pi)
				end
				local cur_ref_count: { [any]: number } = {}
				for _, idx in pending do
					local r = rows[idx]
					cur_ref_count[r] = (cur_ref_count[r] or 0) + 1
				end
				for _, idx in pending do
					local r = rows[idx]
					local list = by_ref[r]
					if list and #list == 1 and cur_ref_count[r] == 1 then
						local pi = list[1]
						local cand = prev[pi].key
						if not prev_used[pi] and not used_keys[cand] and same_row_snapshot(prev[pi], r) then
							prev_used[pi] = true
							used_keys[cand] = true
							assigned[idx] = cand
						end
					end
				end
			end
			for _, idx in pending do
				local r = rows[idx]
				local k = assigned[idx]
				if not k then
					repeat
						anon_gen += 1
						k = `{group_key}\0__anon:{anon_gen}`
					until not used_keys[k]
					used_keys[k] = true
					assigned[idx] = k
				end
				table.insert(next_dirty, {
					ref = r,
					id = r.id,
					kind = r.kind,
					verb = r.verb,
					target = r.target,
					call = r.call,
					out = r.output,
					diff = r.diff,
					stats = r.stats,
					pictures = r.pictures,
					key = k,
				})
			end
		end
		prev_dirty = if #next_dirty > 0 then next_dirty else nil
		local out: { Tool } = {}
		for i = 1, #rows do
			local t = rows[i]
			local k = assigned[i]
			if k then
				local copy: any = table.clone(t)
				copy._list_key = k
				table.insert(out, copy)
			else
				table.insert(out, t)
			end
		end
		return out
	end)
	local count = ui.computed(function(): number
		return #tools:get()
	end)
	local last_branch = ui.computed(function(): number
		local list = tools:get()
		for i = #list, 1, -1 do
			if list[i].kind ~= "thought" then
				return i
			end
		end
		return 0
	end)
	local title = ui.computed(function(): string
		local given = if props.summary then props.summary() else nil
		local s = given or summary(tools:get())
		local secs = if props.worked then props.worked() else nil
		if secs and not live() then
			return locale.s("ds.activity.worked_for", { secs = tostring(secs), summary = s })
		end
		return s
	end)
	local mounted = ui.use_state(opened:peek())
	local chevron_open = ui.use_state(opened:peek())
	local tree_made = ui.use_state(opened:peek())
	local unfolded = ui.use_state(opened:peek())
	local folding: (() -> ())? = nil
	ui.effect(function()
		local on = opened:get()
		chevron_open:set(on)
		if folding then
			folding()
			folding = nil
		end
		if on then
			ui.batch(function()
				tree_made:set(true)
				mounted:set(true)
			end)
		elseif mounted:peek() then
			folding = ui.after(FOLD, function()
				folding = nil
				mounted:set(false)
			end)
		end
	end)
	local Tree = ui.component(function(_: {}): Node
		local own_key = group_key
		local heights = ui.use_state({} :: { number })
		local listed: { string } = {}
		local arriving: { [string]: boolean } = {}
		local was_mounted = false
		local line = ui.theme.get("zeron.prose.small.line") :: number
		local first_folded = THOUGHT_LINES * line + (ROW - line)
		local function height_of(t: Tool): number
			local h = MEASURED[`{own_key}:{key_of(t)}`]
			local open = CALLS_OPEN:peek()[key_of(t)] == true
			if t.kind ~= "thought" then
				if not open then
					return ROW
				end
				if h then
					return h
				end
				-- Reasonable initial height estimate for unmeasured expanded tool cards so
				-- first-scroll virtualization doesn't resize every row from 26 px to 340 px.
				if type(t.diff) == "table" and type((t.diff :: any).lines) == "table" then
					local n = #((t.diff :: any).lines)
					return ROW + math.min(340, math.max(60, n * 21 + 48))
				end
				if type(t.stats) == "table" and #(t.stats :: any) > 0 then
					return ROW + math.min(260, #(t.stats :: any) * 24 + 32)
				end
				if type(t.output) == "string" and t.output ~= "" then
					local _, nl = string.gsub(t.output, "\n", "")
					return ROW + math.min(286, math.max(52, (nl + 1) * 19 + 46))
				end
				return ROW + 84
			end
			if h and (open or h <= first_folded) then
				return h
			end
			return first_folded
		end
		ui.effect(function()
			local list = tools:get()
			local m = mounted:get()
			local n = #list
			local same = #listed <= n
				and (#listed == 0 or (key_of(list[1]) == listed[1] and key_of(list[#listed]) == listed[#listed]))
			ui.batch(function()
				if not same then
					heights:set({})
					table.clear(listed)
				end
				for i = #listed + 1, n do
					local t = list[i]
					local tk = key_of(t)
					listed[i] = tk
					if m and was_mounted then
						arriving[tk] = true
					end
					heights:push(height_of(t))
				end
			end)
			was_mounted = m
		end)
		local function row_view(t: Tool?, index: State<number>, item: State<Tool>): Node
			if type(t) ~= "table" then
				return ui.div {}
			end
			local id = key_of(t)
			local function place(): number
				return index:get()
			end
			local function resized(size: { w: number, h: number })
				local k = `{own_key}:{id}`
				local prev = MEASURED[k]
				if prev == nil or math.abs(prev - size.h) >= 0.5 then
					kept_set(MEASURED, k, size.h)
				end
				local i = index:peek()
				local held = heights:peek()[i]
				if held ~= nil and math.abs(held - size.h) >= 0.5 then
					heights:set_key(i, size.h)
				end
			end
			local last: Tool = t
			local function made(): Node
				return row(function(): Tool
					local cur = item:get()
					if type(cur) == "table" then
						last = cur
					end
					return last
				end, function(): boolean
					return place() < last_branch:get()
				end, function(): boolean
					return live() and place() == count:get()
				end, props.open_subagent, props.thought, props.key, resized, place() < count:peek(), props.pictures)
			end
			if arriving[id] then
				arriving[id] = nil
				return ui.presence(function(): string
					return "row"
				end, made, { enter = ENTER, initial = true, w_full = true })
			end
			return made()
		end

		return ui.column {
			w_full = true,
			overflow = "hidden",
			layout = "height",
			layout_clip = true,
			layout_duration = FOLD,
			layout_ease = "outQuart",
			max_h = function(): number
				return if opened:get() and unfolded:get() then 1e6 else 0
			end,
			on_mount = function()
				if not unfolded:peek() then
					ui.after(0, function()
						unfolded:set(true)
					end)
				end
			end,
			if props.body
				then ui.presence(function(): string?
					return if mounted:get() then "body" else nil
				end, function(): Node
					return (props.body :: () -> Node)()
				end, { w_full = true })
				else ui.show(
				mounted,
				ui.list {
					w_full = true,
					virtualize = "ancestor",
					data = tools,
					key = key_of,
					heights = heights,
					row = row_view,
				}
			),
		}
	end)

	local working = live()
	return ui.column {
		w_full = true,
		ui.show(
			function()
				return count:get() > 0
			end,
			ui.button {
				label = title,
				expanded = opened,
				selectable = false,
				h = HEADER,
				p = 0,
				bg = "#00000000",
				active = { bg = "#00000000" },
				w_full = true,
				items = "center",
				gap = "$space.2",
				cursor = "pointer",
				color = "$text.secondary",
				hover = { color = "$text.primary", bg = "#00000000" },
				focus = { border = 0 },
				on_click = function()
					choose(not open())
				end,
				on_press = function() end,
				on_release = function() end,
				ui.div {
					w = LOADER,
					h = LOADER,
					shrink = 0,
					items = "center",
					justify = "center",
					if working
						then ui.show(
							live,
							status.StatusIcon { kind = "working", size = LOADER },
							ui.div {
								w = 12,
								h = 12,
								items = "center",
								justify = "center",
								color = "$text.tertiary",
								rotate = motion.spring(chevron_open, { from = 0, to = 90, stiffness = 380, damping = 30 }),
								Icon { name = "alt-arrow-right", size = 12 },
							}
						)
						else ui.div {
							w = 12,
							h = 12,
							items = "center",
							justify = "center",
							color = "$text.tertiary",
							rotate = motion.spring(chevron_open, { from = 0, to = 90, stiffness = 380, damping = 30 }),
							Icon { name = "alt-arrow-right", size = 12 },
						},
				},
				FadeText { title, roll = working, glide = false, grow = 1, text_size = "$font.size.sm" },
			}
		),
		ui.show(tree_made, Tree {}),
	}
end)

end)()
local Delegation = require("@ds/delegation")
local tree_line = require("@ds/tree_line")
local status = require("@ds/status")
local Working = require("@ds/working")
local Mark = require("@ds/mark")
local glass = require("@ds/glass")
local control = require("@ds/control")
local Quote = require("@ds/quote")
local SelectionMenu = require("@ds/selection_menu")
local Rail = require("@ds/rail")
local motion = require("@ds/motion")
local locale = require("@ds/locale")

type Tool = Activity.Tool
type Message = {
	id: string,
	role: "user" | "assistant" | "switch" | "wake",
	text: string,
	attachments: { UserMessage.Attachment }?,
	at: string?,
	copy: string?,
	model: string?,
	tools: { Tool }?,
	blocks: { Block }?,
	runs: { { key: string, n: number, guess: number, sum: string } }?,
	streaming: boolean?,
	pi_streaming: boolean?,
	started: number?,
	worked: number?,
	turn_from: number?,
	waiting: ("sending" | "working" | "failed")?,
	since: number?,
	compact: { Block }?,
	from: string?,
	to: string?,
	from_mark: Mark.Name?,
	to_mark: Mark.Name?,
	sender: { chat: string, title: string }?,
}

type Props = {
	messages: State<{ Message }>,
	offset: State<number>?,
	name: string?,
	ref: Ref?,
	draft: State<Draft>?,
	on_mention: ((q: Quote.Quote) -> ())?,
	on_attach: ((q: Quote.Quote) -> ())?,
	on_retry: ((id: string) -> ())?,
	turn_state: ((m: Message, sending: boolean) -> TurnLine?)?,
	on_jump: (() -> ())?,
	on_jump_width: ((w: number?) -> ())?,
	beside: (() -> number?)?,
	keep: State<Anchor?>?,
	compact: (() -> boolean)?,
	measure: (number | () -> number)?,
	side: number?,
	fade_lead: number?,
	foot: (() -> number)?,
	foot_target: (() -> number)?,
	was_at_end: (boolean | (id: string) -> boolean?)?,
	session: State<string?>?,
	pictures: ReplyPicture.Pictures?,
	sent_pictures: ReplyPicture.Pictures?,
	open_link: ((target: string) -> ())?,
	chat_of: ((id: string) -> { title: string, mark: Mark.Name?, status: string?, detail: string? }?)?,
	open_sender: ((chat: string, title: string) -> ())?,
	link_menu: ((target: string) -> { Markdown.LinkEntry }?)?,
	link_chip: ((target: string) -> { file: boolean?, skill: string? }?)?,
	find: TranscriptFind?,
	on_open_subagent: ((sub: { ref: string, title: string?, status: string? }) -> ())?,
}
type Anchor = { id: string, dy: number }
type TranscriptFind = {
	query: () -> string,
	current: () -> { key: string, block: number, k: number, row: number }?,
}
type Draft = { id: string, text: string, part: string?, part_text: string?, thought: string?, thought_text: string? }
type Block = {
	id: string,
	kind: "text" | "tools" | "work" | "visual" | "display_failed" | "images" | "delegated",
	text: string?,
	images: { { id: string, path: string, name: string? } }?,
	path: string?,
	source: string?,
	title: string?,
	device: string?,
	tools: { Tool }?,
	summary: string?,
	live: boolean?,
	blocks: { Block }?,
	what: ("subagents" | "chats" | "message")?,
	tasks: { Handed }?,
}
type Handed = { title: string?, chat: string?, agent: Mark.Name?, pending: boolean?, failed: boolean? }

local ESTIMATE = 96
local PROSE: any = {
	field = "text",
	size = 15,
	line = 24,
	most = 684,
	markdown = { paragraph = 16, heading = 12, item = 4, code = 20, table = 37 },
}
local ROW_ESTIMATE: any = {
	by = "role",
	cases = {
		user = { height = 64, text = { field = "text", size = 15, line = 24, most = 520 } },
		wake = { height = 0 },
		assistant = {
			height = 40,
			has = {
				blocks = {
					each = "blocks",
					item = {
						by = "kind",
						cases = {
							text = { height = 12, text = PROSE },
							tools = { height = 38 },
							work = { height = 38 },
							display_failed = { height = 36 },
							delegated = { height = 82 },
						},
						default = { height = 320 },
					},
				},
				runs = { each = "runs", item = { height = 3600 } },
			},
		},
	},
	default = { height = ESTIMATE },
}
local WORD, ACTION, CLEAR, MARGIN, FOOT = 26, 32, 6, 8, 46
local WATCH = 200

local TAIL = 32
local TURN_GAP = 16
local SEAM_GAP = 6

local TRACING = ui.shared("trace.transcript", false):peek() == true
local function trace(what: string, ...: any)
	if TRACING then
		print(`zeron-zgx: transcript {math.floor(ui.now())} {what}`, ...)
	end
end

local LANE = 32
local LANE_TOP = 8

local COPIED = ui.state("transcript_copied", {} :: { [string]: boolean })

local function strip(m: Message, row: State<Message>, hovered: () -> boolean): Node
	local mine = m.role == "user"
	local function set_copied(on: boolean)
		local all = table.clone(COPIED:peek())
		all[m.id] = if on then true else nil
		COPIED:set(all)
	end
	local function is_copied(): boolean
		return COPIED:get()[m.id] == true
	end
	local stop: (() -> ())? = nil
	local function copy()
		local words = row:peek().copy
		if not words then
			return
		end
		ui.clipboard.write(words)
		set_copied(true)
		if stop then
			stop()
		end
		stop = ui.after(1200, function()
			stop = nil
			set_copied(false)
		end)
	end
	return ui.row {
		w_full = true,
		h = LANE,
		pt = ui.raw(LANE_TOP, "Zeron's 8 over the lane's 24-point line"),
		items = "center",
		justify = if mine then "end" else "start",
		selectable = false,
		ui.presence(function(): string?
			local now = row:get()
			return if hovered() and (now.at or now.copy) and not now.streaming then "shown" else nil
		end, function(): Node
			return ui.row {
				class = "message-actions",
				gap = "$space.2",
				items = "center",
				ui.text {
					function(): string
						return row:get().at or ""
					end,
					text_size = "$font.size.sm",
					color = "$text.secondary",
					opacity = ui.raw(0.55, "Zeron's timestamp: the muted ink at 55%"),
				},
				ui.show(
					function(): boolean
						return row:get().copy ~= nil
					end,
					ui.button {
						label = locale.t("ds.transcript.copy_message"),
						tooltip = locale.s("ds.transcript.copy_message"),
						w = 24,
						h = 24,
						p = 0,
						items = "center",
						justify = "center",
						rounded = "$radius.md",
						bg = "#00000000",
						color = "$text.secondary",
						hover = { bg = "$zeron.secondary.bg" },
						active = { bg = "$zeron.secondary.hover" },
						focus = control.ring,
						cursor = "pointer",
						on_click = copy,
						Icon {
							name = function()
								return if is_copied() then "check" else "copy"
							end,
							size = 14,
						},
					}
				),
				ui.row { hook = "chat.message.actions", gap = "$space.2", items = "center" },
			}
		end, { enter = { opacity = { 0, 1 }, duration = 150 } }),
	}
end

local function switch_side(name: string?, mark: Mark.Name?): Node
	return ui.row {
		gap = ui.raw(5, "Zeron's caption mark-to-name gap"),
		items = "center",
		min_w = 0,
		if mark then ui.div { aria_hidden = true, Mark { name = mark, size = 14, bare = true } } else nil,
		ui.text { name or "", literal = true, truncate = true, weight = "$font.weight.medium" },
	}
end

local function seam(m: Message): Node
	return ui.row {
		role = "group",
		label = locale.t("ds.transcript.switched", { from = m.from or "?", to = m.to or "?" }),
		w_full = true,
		justify = "end",
		ui.row {
			gap = ui.raw(6, "Zeron's caption gap"),
			items = "center",
			min_w = 0,
			text_size = "$font.size.md",
			color = "$text.secondary",
			selectable = false,
			switch_side(m.from, m.from_mark),
			ui.div {
				aria_hidden = true,
				opacity = ui.raw(0.7, "Zeron's caption arrow, fainter than its names"),
				Icon { name = "arrow-right", size = 12 },
			},
			switch_side(m.to, m.to_mark),
		},
	}
end

type Listed = { title: string, mark: Mark.Name?, status: string?, detail: string? }
type ChatOf = ((id: string) -> Listed?)?
type OpenChat = ((chat: string, title: string) -> ())?

local function standing_note(rows: { Delegation.Row }): string?
	local running, asks = 0, 0
	for _, r in rows do
		if r.state == "input" or r.state == "approval" then
			asks += 1
		elseif r.state == "working" or r.state == "waiting" or r.state == "connecting" then
			running += 1
		end
	end
	if asks > 0 then
		return locale.s("ds.transcript.delegated.need_you", { n = asks })
	elseif running > 0 then
		return locale.s("ds.transcript.delegated.running", { n = running })
	end
	return nil
end

local DELEGATED: { [string]: { string } } = {
	subagents = { "ds.transcript.delegated.delegating", "ds.transcript.delegated.delegated" },
	chats = { "ds.transcript.delegated.starting", "ds.transcript.delegated.started" },
	message = { "ds.transcript.delegated.messaging", "ds.transcript.delegated.messaged" },
}
local function handed_state(t: Handed, live: Listed?): Delegation.Standing
	if t.failed then
		return "failed"
	elseif not live then
		return if t.pending then "connecting" else "gone"
	end
	local st = live.status
	if st == nil or st == "done" then
		return "done"
	elseif st == "limited" or st == "plan" or st == "woke" then
		return "working"
	end
	return st :: any
end
local function delegated_row(now: () -> Block, chat_of: ChatOf, open: OpenChat): Node
	local rows = ui.computed(function(): { Delegation.Row }
		local out: { Delegation.Row } = {}
		for i, t in now().tasks or {} do
			local live = if chat_of and t.chat then chat_of(t.chat) else nil
			table.insert(out, {
				id = tostring(i),
				title = (live and live.title) or t.title or locale.s("ds.transcript.delegated.untitled"),
				agent = (live and live.mark) or t.agent,
				state = handed_state(t, live),
				detail = live and live.detail,
				chat = if live then t.chat else nil,
			})
		end
		return out
	end)
	return Delegation.Delegation {
		key = now().id,
		hook = "chat.message.delegated",
		class = "delegated",
		said = function(): string
			local b = now()
			local words = DELEGATED[b.what or "subagents"] or DELEGATED.subagents
			return locale.s(words[if b.live then 1 else 2], { n = #(b.tasks or {}) })
		end,
		note = function(): string?
			local b = now()
			return if b.live or b.what == "message" then nil else standing_note(rows:get())
		end,
		rows = function(): { Delegation.Row }
			return rows:get()
		end,
		on_open = open,
	}
end

local function sender_line(m: Message, props: Props): Node
	local from = m.sender :: { chat: string, title: string }
	local function now(): { title: string, mark: Mark.Name? }?
		return if props.chat_of then props.chat_of(from.chat) else nil
	end
	return ui.presence(function(): string
		local c = now()
		return if c then `known:{c.mark or ""}` else "unknown"
	end, function(kind: string): Node
		local known = kind ~= "unknown"
		local c = now()
		local mark = if c then c.mark else nil
		local line: { [any]: any } = {
			gap = ui.raw(6, "Zeron's caption gap"),
			items = "center",
			min_w = 0,
			max_w = "80%",
			text_size = "$font.size.md",
			color = "$text.secondary",
			selectable = false,
			ui.text { locale.t("ds.transcript.message_from"), shrink = 0 },
			ui.row {
				gap = ui.raw(5, "Zeron's caption mark-to-name gap"),
				items = "center",
				min_w = 0,
				ui.div {
					aria_hidden = true,
					if mark then Mark { name = mark, size = 14, bare = true } else Icon { name = "chat-round-line", size = 14 },
				},
				ui.text {
					function(): string
						local live = now()
						return if live then live.title else from.title
					end,
					literal = true,
					truncate = true,
					weight = "$font.weight.medium",
				},
			},
		}
		if known then
			line.label = function(): string
				local live = now()
				return `{locale.s("ds.transcript.message_from")} {if live then live.title else from.title}`
			end
			line.cursor = "pointer"
			line.h, line.px, line.py, line.bg = "auto" :: any, 0, 0, "#00000000"
			line.hover = { color = "$text.primary" }
			line.active = { color = "$text.primary" }
			line.on_click = function()
				if props.open_sender then
					local live = now()
					props.open_sender(from.chat, if live then live.title else from.title)
				elseif props.open_link then
					props.open_link(`zeron-chat:{from.chat}`)
				end
			end
			return ui.row { w_full = true, justify = "end", ui.button(line) }
		end
		return ui.row { w_full = true, justify = "end", ui.row(line) }
	end, { w_full = true, pb = ui.raw(6, "Zeron's USER_CAPTION_GAP") })
end

local function seed_of(id: string): number
	local n = 0
	for i = 1, #id do
		n = (n * 31 + string.byte(id, i)) % 9973
	end
	return n
end

-- (`step`: said as a setup step's tool row, `summary` its group's line.)
type TurnLine = { text: string, spinner: boolean?, step: string?, summary: string? }

-- The line said in a working word's place: a ring while it's still on its
-- way, then its words, in the working word's quiet ink.
local function turn_line(line: () -> TurnLine?): Node
	return ui.row {
		gap = "$space.2",
		items = "center",
		role = "status",
		ui.show(function(): boolean
			local l = line()
			return l ~= nil and l.spinner == true
		end, status.StatusIcon { kind = "working", size = 14 }),
		ui.text {
			function(): string
				local l = line()
				return if l then l.text else ""
			end,
			text_size = "$font.size.sm",
			line_height = "$font.line.sm",
			color = "$text.tertiary",
		},
	}
end

-- Under a person's newest prompt while its reply hasn't begun, in that
-- reply's place: "Sending…" while it is on its way, then the turn's working
-- word and clock, as Zeron's working trailer (transcript.rs); not
-- delivered, a line to send it again. The reply's own row takes over once
-- it comes.
local function waiting_line(row: State<Message>, on_retry: ((id: string) -> ())?, turn_state: ((m: Message, sending: boolean) -> TurnLine?)?): Node
	local function said(): TurnLine?
		local m = row:get()
		return if turn_state and m.waiting and m.waiting ~= "failed" then turn_state(m, m.waiting == "sending") else nil
	end
	return ui.presence(function(): string?
		local w = row:get().waiting
		if w == "failed" then
			return "failed"
		end
		local s = if w then said() else nil
		return if s and s.step then "step" elseif s then "said" elseif w then "waiting" else nil
	end, function(kind: string): Node
		if kind == "said" then
			return ui.row { w_full = true, mt = "$space.4", turn_line(said) }
		end
		if kind == "step" then
			local id = row:peek().id
			return ui.column {
				w_full = true,
				mt = "$space.4",
				Activity {
					key = `{id}.cloud-setup:g:{id}.cloud-machine`,
					live = function(): boolean
						return true
					end,
					tools = function(): { Tool }
						local s = said()
						return {
							{
								id = `{id}.cloud-machine`,
								kind = "cloud",
								verb = if s then s.text else "",
							} :: Tool,
						}
					end,
					summary = function(): string?
						local s = said()
						return s and s.summary
					end,
				},
			}
		end
		if kind == "failed" then
			return ui.button {
				label = locale.t("ds.transcript.not_delivered"),
				self = "start",
				mt = "$space.4",
				p = 0,
				bg = "#00000000",
				active = { bg = "#00000000" },
				hover = { bg = "#00000000", underline = true },
				cursor = "pointer",
				selectable = false,
				text_size = "$font.size.sm",
				color = "$danger",
				on_click = function()
					if on_retry then
						on_retry(row:peek().id)
					end
				end,
				on_press = function() end,
				on_release = function() end,
				locale.t("ds.transcript.not_delivered"),
			}
		end
		return ui.row {
			w_full = true,
			mt = "$space.4",
			Working {
				since = function(): number
					return row:get().since or ui.now() / 1000
				end,
				sending = function(): boolean
					return row:get().waiting == "sending"
				end,
				seed = seed_of(row:peek().id),
			},
		}
	end, { w_full = true, exit = { opacity = 0, duration = 120 } })
end

local BLOCKS: { [string]: { [Ref]: boolean } } = {}
local function track(id: string): (block: Ref) -> () -> ()
	return function(block: Ref): () -> ()
		local set = BLOCKS[id]
		if not set then
			set = {}
			BLOCKS[id] = set
		end
		set[block] = true
		return function()
			local now = BLOCKS[id]
			if now then
				now[block] = nil
				if next(now) == nil then
					BLOCKS[id] = nil
				end
			end
		end
	end
end

-- Where a reply's words are windowed: the transcript's list and its scroll
-- (Markdown's `window`), so a long reply builds only what's near the view.
-- (And the pictures its replies show: Props' `pictures`.)
-- (`at_end`: whether the list rests at its end, the end then what it holds.)
type View = {
	turn_state: ((m: Message, sending: boolean) -> TurnLine?)?,
	view: Ref,
	offset: State<number>,
	at_end: State<boolean>?,
	row: Ref?,
	pictures: ReplyPicture.Pictures?,
	shown_pictures: ReplyPicture.Pictures?,
	open: ((target: string) -> ())?,
	link_menu: ((target: string) -> { Markdown.LinkEntry }?)?,
	open_subagent: ((sub: any) -> ())?,
	chat_of: ((id: string) -> { title: string, mark: Mark.Name?, status: string?, detail: string? }?)?,
	open_chat: ((chat: string, title: string) -> ())?,
	find: ((key: string) -> any)?,
}

local function thought_of(m: Message, now: () -> Message, draft: State<Draft>?): Activity.Writing
	return {
		words = function(id: string): string?
			if not (draft and now().streaming) then
				return nil
			end
			local d = draft:get()
			return if d.id == m.id and d.thought == id then d.thought_text else nil
		end,
		seeded = function(): boolean
			return ui.now() - opened_at < 300
		end,
	}
end

local RUN = 8
local RUN_MOST = 8
local RUN_OVERSCAN = 800
local LONG_REPLY = 12
local OPENING_VIEW = 1000
local KEPT_RUNS = 8192
local function kept_runs<T>(): { get: (string) -> T?, set: (string, T) -> () }
	local now: { [string]: T }, older: { [string]: T }, count = {}, {}, 0
	local function set(k: string, value: T)
		if now[k] == nil then
			if count >= KEPT_RUNS then
				now, older, count = {}, now, 0
			end
			count += 1
		end
		now[k] = value
	end
	return {
		get = function(k: string): T?
			local value = now[k]
			if value == nil then
				value = older[k]
				if value ~= nil then
					set(k, value)
				end
			end
			return value
		end,
		set = set,
	}
end
local RUN_HEIGHTS = kept_runs() :: { get: (string) -> number?, set: (string, number) -> () }
local RUN_NEAR = kept_runs() :: { get: (string) -> boolean?, set: (string, boolean) -> () }

local function guess_block(b: Block): number
	if b.kind == "text" then
		local h, chars, code, fenced = 0, 0, 0, false
		local function paragraph()
			if chars > 0 then
				h += math.ceil(chars / 85) * 24 + 16
				chars = 0
			end
		end
		for line in string.gmatch((b.text or "") .. "\n", "(.-)\n") do
			if string.match(line, "^%s*```") then
				if fenced then
					h += code * 19 + 56 + 16
					code = 0
				else
					paragraph()
				end
				fenced = not fenced
			elseif fenced then
				code += 1
			elseif string.match(line, "^%s*$") then
				paragraph()
			else
				chars += #line + 1
			end
		end
		paragraph()
		return math.max(24, h - 16)
	elseif b.kind == "tools" or b.kind == "work" then
		return if b.live then 26 * math.max(1, #(b.tools or {})) else 26
	elseif b.kind == "delegated" then
		return tree_line.TREE.header + tree_line.TREE.row * #(b.tasks or {})
	end
	return 240
end
local function guess_run(blocks: { Block }): number
	local h = 0
	for _, b in blocks do
		h += guess_block(b) + 12
	end
	return math.max(0, h - 12)
end

local function run_blocks(id: string, key: string): { Block }
	local ok, list = pcall(ui.call_sync, "chat.reply_run", { id = id, key = key })
	return if ok and type(list) == "table" then list else {}
end
local function aside_blocks(id: string): { Block }
	local ok, list = pcall(ui.call_sync, "chat.reply_blocks", id)
	return if ok and type(list) == "table" then list else {}
end

local function blocks_of(list: () -> { Block }, m: Message, now: () -> Message, draft: State<Draft>?, view: View?, aside: boolean?, sub_key: string?): Node
	local function block(b: Block, brow: State<Block>): Node
		if b.kind == "tools" or b.kind == "work" then
			return Activity {
				key = `{m.id}:{b.id}`,
				pi_streaming = function(): boolean return now().pi_streaming == true end,
				open_subagent = if view then view.open_subagent else nil,
				pictures = if view then view.shown_pictures else nil,
				window = if view
					then { key = `{m.id}:{b.id}`, view = view.view, offset = view.offset, at_end = view.at_end, row = view.row }
					else nil,
				thought = thought_of(m, now, draft),
				tools = function()
					return brow:get().tools or {}
				end,
				live = function()
					return brow:get().live == true
				end,
				summary = function()
					return brow:get().summary
				end,
				body = if b.kind == "work"
					then function(): Node
						return ui.column {
							w_full = true,
							pt = "$space.2",
							blocks_of(function(): { Block }
								return brow:get().blocks or {}
							end, m, now, draft, view),
						}
					end
					else nil,
			}
		end
		if b.kind == "delegated" then
			return delegated_row(function(): Block
				return brow:get()
			end, if view then view.chat_of else nil, if view then view.open_chat else nil)
		end
		if b.kind == "visual" then
			return Visual { id = b.id, path = b.path, source = b.source, title = b.title, device = b.device }
		end
		if b.kind == "images" and view and view.shown_pictures then
			local shown = view.shown_pictures :: ReplyPicture.Pictures
			local group = `reply:{m.id}`
			local function entries(): { ReplyPicture.Entry }
				local out = {}
				for _, it in brow:get().images or {} do
					table.insert(out, { src = it.path, alt = it.name or "" })
				end
				return out
			end
			return ui.presence(function(): string
				return if #(brow:get().images or {}) > 1 then "run" else "one"
			end, function(kind: string): Node
				if kind == "run" then
					return ReplyPicture.Run { pictures = shown, items = entries, group = group, set = entries }
				end
				local first = entries()[1] or { src = "", alt = "" }
				return ReplyPicture.Single { pictures = shown, src = first.src, alt = first.alt, group = group, set = entries }
			end, { w_full = true, min_w = 0 })
		end
		if b.kind == "display_failed" then
			local tool = (b :: any).tool
			return ReplyPicture.Line {
				icon = if tool == "visual" then "widget" else "gallery",
				words = locale.s(if tool == "visual"
					then "ds.transcript.visual_failed"
					elseif tool == "image" then "ds.transcript.image_failed"
					else "ds.transcript.display_failed"),
				reason = ReplyPicture.plain(b.text),
			}
		end
		local function words(): string
			local n = now()
			if n.streaming and draft then
				local d = draft:get()
				if d.id == m.id and d.part == b.id and d.part_text then
					return d.part_text
				end
			end
			return brow:get().text or ""
		end
		local streaming = now().streaming == true
		return Markdown {
			text = words,
			key = if streaming then `reply:{m.id}:{b.id}` else nil,
			veil = streaming,
			veil_seed = ui.now() - opened_at < 300,
			track = track(m.id),
			window = if view
				then {
					key = `{m.id}:{b.id}`,
					view = view.view,
					offset = view.offset,
					live = function(): boolean
						return now().streaming == true
					end,
					at_end = view.at_end,
					row = view.row,
				}
				else nil,
			pictures = if view then view.pictures else nil,
			open = if view then view.open else nil,
			link_menu = if view then view.link_menu else nil,
			link_chip = if view then view.link_chip else nil,
			find = if view and view.find then view.find(`{m.id}:{b.id}`) else nil,
			group = `reply:{m.id}`,
		}
	end
	local function key(b: Block): string
		return b.id
	end
	if aside and not view then
		list = function(): { Block }
			local _ = now().runs
			return aside_blocks(m.id)
		end
	end
	if not view or (not aside and not sub_key and #(m.blocks or {}) <= LONG_REPLY and not m.streaming) then
		return ui.each(ui.computed(list), function(b: Block, _i: number, brow: State<Block>): Node
			return block(b, brow)
		end, { key = key, w_full = true, gap = "$space.3" })
	end
	local w = view :: View
	local starts: { [string]: boolean } = {}
	local function starts_run(id: string): boolean
		local yes = starts[id]
		if yes == nil then
			local h = 0
			for i = 1, #id do
				h = (h * 31 + string.byte(id, i)) % 1000003
			end
			yes = h % RUN == 0
			starts[id] = yes
		end
		return yes
	end
	type Run = { key: string, blocks: { Block }?, guess: number?, sum: string?, n: number? }
	local made: { [string]: Run } = {}
	local fetched: { [string]: { sum: string?, blocks: { Block } } } = {}
	local function blocks_in(run: Run): { Block }
		if run.blocks ~= nil then
			return run.blocks :: { Block }
		end
		local got = fetched[run.key]
		if got == nil or got.sum ~= run.sum then
			got = { sum = run.sum, blocks = run_blocks(m.id, run.key) }
			fetched[run.key] = got
		end
		return got.blocks
	end
	local function guess_of(run: Run): number
		return run.guess or guess_run(run.blocks or {})
	end
	local reach: { [string]: boolean } = {}
	local runs = ui.computed(function(): { Run }
		local out: { Run } = {}
		local now_made: { [string]: Run } = {}
		if aside then
			for _, r in now().runs or {} do
				local was = made[r.key]
				local run = if was and was.sum == r.sum and was.n == r.n
					then was
					else { key = r.key, guess = r.guess, sum = r.sum, n = r.n }
				table.insert(out, run)
				now_made[r.key] = run
			end
		end
		local all = if aside then {} else list()
		local function take(from: number, to: number)
			local first = all[from].id
			local was = made[first]
			local same = was ~= nil and #was.blocks == to - from + 1
			if same then
				for i = from, to do
					if (was :: Run).blocks[i - from + 1] ~= all[i] then
						same = false
						break
					end
				end
			end
			local run = if same then was :: Run else { key = first, blocks = table.move(all, from, to, 1, {}) }
			table.insert(out, run)
			now_made[first] = run
		end
		local from = 1
		for i = 2, if aside then 0 else #all do
			if i - from >= RUN_MOST or starts_run(all[i].id) then
				take(from, i - 1)
				from = i
			end
		end
		if not aside and #all >= from then
			take(from, #all)
		end
		made = now_made
		reach = {}
		local fill_end = not sub_key or (w.at_end ~= nil and w.at_end:peek() == true)
		if fill_end then
			local list_el = w.view:peek()
			local opening = (if list_el and list_el.height and list_el.height > 0 then list_el.height else OPENING_VIEW) + RUN_OVERSCAN
			local h = 0
			for i = #out, 1, -1 do
				if h > opening then
					break
				end
				reach[out[i].key] = true
				local rk = if sub_key then `{m.id}:sub:{out[i].key}` else `{m.id}:{out[i].key}`
				h += RUN_HEIGHTS.get(rk) or guess_of(out[i])
			end
		end
		return out
	end)
	local found = if w.find then w.find("") else nil
	local function current_key(): string?
		local c = if found then found.current() else nil
		return if c then c.key else nil
	end
	local judges: { [string]: () -> () } = {}
	ui.effect(function()
		current_key()
		local _ = now().streaming
		for _, judge in judges do
			judge()
		end
	end)
	return ui.each(runs, function(run: Run, _i: number, row: State<any>): Node
		local k = if sub_key then `{m.id}:sub:{run.key}` else `{m.id}:{run.key}`
		local was_near = RUN_NEAR.get(k)
		local near = ui.use_state(was_near == true or reach[run.key] == true)
		local held = ui.use_state(RUN_HEIGHTS.get(k) or guess_of(run))
		local r = ui.ref()
		local returning = false
		local seen: boolean? = nil
		local flips = 0
		local flip_reset = false
		local latched = ui.use_state(false)
		local latched_off, latched_vw, latched_vh = 0, 0, 0
		local viewport_moved = false
		local function judge()
			if seen == nil then
				return
			end
			local all = runs:peek()
			local live = now().streaming == true and #all > 0 and all[#all].key == run.key
			local c = current_key()
			local holds = false
			if c and aside and string.sub(c, 1, #m.id + 1) == `{m.id}:` then
				local ok, at = pcall(ui.call_sync, "chat.reply_run_of", { id = m.id, block = string.sub(c, #m.id + 2) })
				holds = ok and at == run.key
			elseif c and not aside then
				for _, b in row:peek().blocks do
					if c == `{m.id}:{b.id}` then
						holds = true
						break
					end
				end
			end
			local raw_shows = live or holds or seen :: boolean
			local shows = raw_shows
			if near:peek() ~= shows then
				flips += 1
				if not flip_reset then
					flip_reset = true
					ui.after(0, function()
						flips = 0
						flip_reset = false
						if latched:peek() then
							local recheck = viewport_moved
							viewport_moved = false
							latched_off = w.offset:peek()
							latched_vw = w.view.width or 0
							latched_vh = w.view.height or 0
							if recheck and seen == false then
								latched:set(false)
								judge()
							end
						else
							viewport_moved = false
						end
					end)
				end
				if flips >= 6 then
					shows = true
					if not raw_shows then
						latched_off = w.offset:peek()
						latched_vw = w.view.width or 0
						latched_vh = w.view.height or 0
						viewport_moved = false
						if not latched:peek() then
							latched:set(true)
						end
					end
				end
			end
			if raw_shows and latched:peek() then
				viewport_moved = false
				latched:set(false)
			end
			if RUN_NEAR.get(k) ~= shows then
				RUN_NEAR.set(k, shows)
			end
			if near:peek() ~= shows then
				returning = shows
				near:set(shows)
			end
		end
		ui.effect(function()
			if not latched:get() then
				return
			end
			local off = w.offset:get()
			local vw, vh = w.view.width or 0, w.view.height or 0
			local resized = math.abs(vw - latched_vw) >= 0.5 or math.abs(vh - latched_vh) >= 0.5
			local scrolled = math.abs(off - latched_off) >= 0.5
			if resized or scrolled then
				if flips == 0 then
					viewport_moved = false
					latched:set(false)
					judge()
				elseif resized then
					viewport_moved = true
				end
			end
		end)
		local Blocks = ui.component(function(_: {}): Node
			if aside then
				return blocks_of(function(): { Block }
					return blocks_in(row:get())
				end, m, now, draft, view, false, run.key)
			end
			return ui.each(ui.computed(function(): { Block }
				return row:get().blocks
			end), function(b: Block, _j: number, brow: State<Block>): Node
				return block(b, brow)
			end, { key = key, w_full = true, gap = "$space.3" })
		end)
		judges[run.key] = judge
		ui.on_cleanup(function()
			if judges[run.key] == judge then
				judges[run.key] = nil
			end
		end)
		return ui.div {
			ref = r,
			w_full = true,
			min_w = 0,
			visible_margin = RUN_OVERSCAN,
			on_visible = function(visible: boolean)
				if seen == nil and not visible and near:peek() then
					seen = false
					return
				end
				seen = visible
				judge()
			end,
			on_resize = function(size: { w: number, h: number })
				local before = held:peek()
				local back = returning
				returning = false
				local last_height = RUN_HEIGHTS.get(k)
				if last_height == nil or math.abs(size.h - last_height) >= 0.5 then
					RUN_HEIGHTS.set(k, size.h)
				end
				if math.abs(size.h - before) < 0.5 then
					return
				end
				held:set(size.h)
				if aside or not back or (w.at_end and w.at_end:peek()) then
					return
				end
				local el, list_el = r:peek(), w.view:peek()
				local outer = if w.row then w.row:peek() else nil
				local row_above = outer ~= nil
					and list_el ~= nil
					and outer.y ~= nil
					and outer.height ~= nil
					and list_el.y ~= nil
					and (outer.y :: number) + (outer.height :: number) <= (list_el.y :: number)
				if el and list_el and el.y and list_el.y and (el.y :: number) < (list_el.y :: number) and not row_above then
					w.offset:set(math.max(0, w.offset:peek() + size.h - before))
				end
			end,
			min_h = function(): number
				return if near:get() then 0 else held:get()
			end,
			ui.show(near, Blocks {}),
		}
	end, {
		key = function(run: Run): string
			return run.key
		end,
		w_full = true,
		gap = "$space.3",
	})
end

local function reply(
	m: Message,
	row: State<Message>,
	draft: State<Draft>?,
	hovered: () -> boolean,
	compact: (() -> boolean)?,
	view: View?
): Node
	local function now(): Message
		return row:get()
	end
	local function text(): string
		local n = now()
		if n.streaming and draft then
			local d = draft:get()
			if d.id == m.id then
				return d.text
			end
		end
		return n.text
	end
	return ui.column {
		role = "article",
		label = locale.t("ds.transcript.reply"),
		hook = "chat.message.reply",
		class = "message message-assistant",
		provide = { message = m.id },
		w_full = true,
		gap = "$space.3",
		if m.runs ~= nil or (m.blocks ~= nil and m.streaming)
			then ui.presence(function(): string
				local n = now()
				if compact and compact() and n.compact then
					return "compact"
				end
				return if n.runs ~= nil then "runs" else "blocks"
			end, function(kind: string): Node
				return blocks_of(function(): { Block }
					local n = now()
					if kind == "compact" then
						return n.compact or {}
					end
					return n.blocks or {}
				end, m, now, draft, view, kind == "runs")
			end, { w_full = true, min_w = 0 })
			elseif m.blocks ~= nil
			then blocks_of(function(): { Block }
				local n = now()
				if compact and compact() and n.compact then
					return n.compact
				end
				return n.blocks or {}
			end, m, now, draft, view)
			else ui.show(
			function()
				local tools = now().tools
				return tools ~= nil and #tools > 0
			end,
			Activity {
				key = m.id,
				pi_streaming = function(): boolean return now().pi_streaming == true end,
				open_subagent = if view then view.open_subagent else nil,
				pictures = if view then view.shown_pictures else nil,
				thought = thought_of(m, now, draft),
				tools = function()
					return now().tools or {}
				end,
				live = function()
					return now().streaming == true and text() == ""
				end,
				worked = function()
					return now().worked
				end,
			}
		),
		if m.blocks ~= nil or m.runs ~= nil then nil else Markdown {
			text = text,
			key = if row:peek().streaming == true then `reply:{m.id}` else nil,
			veil = row:peek().streaming == true,
			veil_seed = ui.now() - opened_at < 300,
			pictures = if view then view.pictures else nil,
			open = if view then view.open else nil,
			link_menu = if view then view.link_menu else nil,
			link_chip = if view then view.link_chip else nil,
			find = if view and view.find then view.find(`{m.id}:r`) else nil,
			group = `reply:{m.id}`,
			track = track(m.id),
		},
		ui.overlay {
			w_full = true,
			h = LANE,
			mt = ui.raw(-12, "the lane sits under the text, not a block gap below it"),
			ui.presence(function()
				if not now().streaming then
					return nil
				end
				local said = view and view.turn_state and view.turn_state(now(), false)
				return if said then "said" else "working"
			end, function(kind: string)
				if kind == "said" then
					return ui.column {
						mt = ui.raw(8, "the block gap less the indicator's own line spacing"),
						turn_line(function(): TurnLine?
							return view and view.turn_state and view.turn_state(now(), false)
						end),
					}
				end
				return ui.column {
					mt = ui.raw(8, "the block gap less the indicator's own line spacing"),
					Working {
						since = function(): number
							local m = now()
							return m.turn_from or m.started or ui.now() / 1000
						end,
						seed = seed_of(m.id),
					},
				}
			end, { exit = { opacity = 0, duration = 160 } }),
			strip(m, row, hovered),
		},
	}
end

local PAST_END = 1e9
local GLIDE_MS = 380
local GLIDE_CLEAR = 1
local LANDING_MS = 2000
local function to_end(list: Ref, offset: State<number>, rows: number)
	local el = list:peek()
	if el and rows > 0 then
		el:scroll_to_row(rows, { align = "end" })
	end
	offset:set(PAST_END)
end
local SENT = ui.state("transcript_sent_here", {} :: { [string]: boolean })
local function sent_here(id: string): boolean
	return SENT:get()[id] == true
end
local function mark_sent(id: string)
	if SENT:peek()[id] then
		return
	end
	local all = table.clone(SENT:peek())
	all[id] = true
	SENT:set(all)
end
local shown: (() -> ())? = nil
local sending: ((push: () -> (), landing: string?) -> ())? = nil
local named_shown: { [string]: () -> () } = {}
local named_sending: { [string]: (push: () -> (), landing: string?) -> () } = {}

local function Transcript(props: Props): Node
	opened_at = ui.now()
	local messages = props.messages
	local kept = if props.name then `.{props.name}` else ""
	local function foot(): number
		return if props.foot then props.foot() else 0
	end
	local function foot_target(): number
		return if props.foot_target then props.foot_target() else foot()
	end
	local offset = props.offset or ui.state(`transcript_offset{kept}`, 0)
	local list = props.ref or ui.ref()
	local at_end = ui.state(`transcript_at_end{kept}`, true)
	local find_for: ((key: string) -> any)? = nil
	local find = props.find
	if find then
		local f = find :: TranscriptFind
		local function reveal(block: Ref)
			local el, view = block:peek(), list:peek()
			if not el or not view or el.y == nil or view.y == nil or el.height == nil or view.height == nil then
				return
			end
			local top, h = view.y :: number, view.height :: number
			local y, bh = el.y :: number, el.height :: number
			local foot = if props.foot then props.foot() else 0
			if y >= top + 8 and y + math.min(bh, 120) <= top + h - foot - 8 then
				return
			end
			offset:set(math.max(0, offset:peek() + (y - top) - h / 3))
		end
		find_for = function(key: string): any
			return { key = key, query = f.query, current = f.current, reveal = reveal }
		end
	end
	local showing: string? = if props.session then props.session:peek() else nil
	local function was_at_end_of(id: string?): boolean
		local given: any = props.was_at_end
		if type(given) == "function" then
			local said = if id ~= nil then given(id) else nil
			return if said ~= nil then said else at_end:peek()
		end
		return if given ~= nil then given else at_end:peek()
	end
	local was_at_end = was_at_end_of(showing)
	local restoring = props.keep ~= nil and props.keep:peek() ~= nil and not was_at_end
	at_end:set(not restoring)
	local placing = ui.use_state(restoring)
	local here: { id: string, dy: number, index: number }? = nil
	local waiting: Anchor? = nil
	local writing = ui.computed(function(): boolean
		local n = messages:len()
		local last = if n > 0 then messages:at(n) else nil
		return last ~= nil and last.streaming == true
	end)
	local count = ui.computed(function(): number
		return messages:len()
	end)

	local sizes: { [string]: number } = {}
	local known, seen_n = 0, 0
	local sized = ui.state(`transcript_sized{kept}`, 0)
	local function size_row(id: string, h: number)
		local was = sizes[id]
		if was ~= nil and math.abs(was - h) < 0.5 then
			return
		end
		if was then
			known += h - was
		else
			known += h
			seen_n += 1
		end
		sizes[id] = h
		sized:set(sized:peek() + 1)
	end
	local function extent(): number
		sized:get()
		return known + math.max(0, count:get() - seen_n) * ESTIMATE
	end

	local pin = ui.state(`transcript_pin{kept}`, { id = "", h = 0 })
	local runways: { [string]: { need: () -> number, own: () -> number, outer_h: () -> number } } = {}
	local tops: { [string]: Ref } = {}
	local rows: { [string]: { outer: Ref, inner: Ref, index: State<number>, m: Message, state: State<Message> } } = {}

	local function switch_above_index(prompt_idx: number): Message?
		if prompt_idx <= 1 then
			return nil
		end
		local prev = messages:at(prompt_idx - 1)
		if prev and prev.role == "switch" then
			return prev
		end
		return nil
	end
	local function switch_height_above(prompt_idx: number): number
		sized:get()
		local sw = switch_above_index(prompt_idx)
		if not sw then
			return 0
		end
		local mounted = rows[sw.id]
		if mounted and mounted.outer.height and mounted.outer.height > 0 then
			return mounted.outer.height
		end
		return sizes[sw.id] or 0
	end
	local function anchor_id_for(prompt_id: string): string
		local idx = messages:index_of("id", prompt_id)
		if idx then
			local sw = switch_above_index(idx)
			if sw then
				return sw.id
			end
		end
		return prompt_id
	end

	local function show_end()
		waiting = nil
		to_end(list, offset, count:peek())
	end
	if props.name then
		named_shown[props.name] = show_end
	else
		shown = show_end
	end
	local held = ui.state(`transcript_held{kept}`, { id = "", h = 0 })
	local gliding = ui.state(`transcript_gliding{kept}`, false)
	local glide: any = nil
	local freeze_at: number? = nil
	local freeze_budget = 0
	ui.effect(function()
		if not gliding:get() then
			return
		end
		local pin_off = freeze_at
		if pin_off == nil or freeze_budget <= 0 then
			return
		end
		local cur = offset:get()
		if cur > pin_off + 0.5 then
			freeze_budget -= 1
			offset:set(pin_off)
		end
	end)
	local glides = 0
	local shown_turn = 0
	local wheeled_at = -math.huge
	local glide_from: (push: () -> (), from: number, last: Message, r: any, landing: string?) -> ()
	local function send_here(push: () -> (), landing: string?)
		waiting = nil
		local n = count:peek()
		local from = offset:peek()
		local last = if n > 0 then messages:at(n) else nil
		local r = last and runways[last.id]
		if not at_end:peek() or not r or not last then
			push()
			to_end(list, offset, count:peek())
			return
		end
		if from < PAST_END / 2 then
			glide_from(push, from, last, r, landing)
			return
		end
		if glide then
			glide:pause()
			glide = nil
		end
		glides += 1
		local turn = glides
		local view = shown_turn
		gliding:set(true)
		local el = list:peek()
		if el then
			el:scroll_to_row(n, { align = "end" })
		end
		local tries = 0
		local function resolve_offset()
			if shown_turn ~= view then
				push()
				return
			end
			if glides ~= turn then
				return
			end
			local real = offset:peek()
			if real < PAST_END / 2 then
				glide_from(push, real, last :: Message, r, landing)
				return
			end
			tries += 1
			if tries >= 2 then
				local list_el = list:peek()
				local last_row = rows[(last :: Message).id]
				local last_el = last_row and last_row.outer:peek()
				if list_el and last_el and list_el.y ~= nil and list_el.height ~= nil and last_el.y ~= nil and last_el.height ~= nil then
					if (last_el.y :: number) + (last_el.height :: number) <= (list_el.y :: number) + (list_el.height :: number) + 1 then
						glide_from(push, 0, last :: Message, r, landing)
						return
					end
				end
			end
			if tries >= 6 then
				gliding:set(false)
				push()
				to_end(list, offset, count:peek())
				return
			end
			local list_now = list:peek()
			if list_now then
				list_now:scroll_to_row(count:peek(), { align = "end" })
			end
			ui.after(16, resolve_offset)
		end
		ui.after(16, resolve_offset)
	end
	if props.name then
		named_sending[props.name] = send_here
	else
		sending = send_here
	end
	glide_from = function(push: () -> (), from: number, last: Message, r: any, landing: string?)
		if glide then
			glide:pause()
			glide = nil
		end
		glides += 1
		local turn = glides
		local view = shown_turn
		local base_h = math.max(r.need(), r.outer_h())
		local start = math.max(0, from - GLIDE_CLEAR)
		freeze_at = start
		freeze_budget = 3
		ui.batch(function()
			gliding:set(true)
			held:set { id = last.id, h = base_h }
			offset:set(start)
		end)
		local function let_go()
			if shown_turn ~= view or glides ~= turn then
				return
			end
			freeze_at = nil
			freeze_budget = 0
			ui.batch(function()
				held:set { id = "", h = 0 }
				gliding:set(false)
			end)
			to_end(list, offset, count:peek())
		end
		local function rise(prompt: Message?)
			if not prompt then
				let_go()
				return
			end
			local prompt_id = prompt.id
			local rise_tries = 0
			local function start_rise()
				if shown_turn ~= view or glides ~= turn then
					return
				end
				local anchor_id = anchor_id_for(prompt_id)
				local row_el = tops[anchor_id] and tops[anchor_id]:peek()
				local list_el = list:peek()
				if not row_el or not list_el or row_el.y == nil or list_el.y == nil then
					rise_tries += 1
					if rise_tries >= 15 then
						let_go()
					else
						ui.after(16, start_rise)
					end
					return
				end
				freeze_at = nil
				freeze_budget = 0
				local cur_off = offset:peek()
				local target = cur_off + (row_el.y :: number) - (list_el.y :: number)
				local glide_start = math.min(cur_off, start)
				if target <= glide_start + 0.5 then
					local h = held:peek()
					local old = runways[h.id]
					local excess = if old then math.max(0, h.h - old.own()) else 0
					local landed_at = ui.now()
					ui.batch(function()
						held:set { id = "", h = 0 }
						gliding:set(false)
						offset:set(if old then math.max(0, target - excess) else PAST_END)
					end)
					local function verify_short()
						if shown_turn ~= view or glides ~= turn or wheeled_at >= landed_at then
							return
						end
						local a_id = anchor_id_for(prompt_id)
						local a_el = tops[a_id] and tops[a_id]:peek()
						local l_now = list:peek()
						if not a_el or not l_now or a_el.y == nil or l_now.y == nil then
							return
						end
						local delta = (a_el.y :: number) - (l_now.y :: number)
						if at_end:peek() and delta < 0 then
							return
						end
						if math.abs(delta) >= 0.5 then
							offset:set(math.max(0, offset:peek() + delta))
						end
					end
					ui.after(0, verify_short)
					ui.after(16, verify_short)
					return
				end
				glide = anime.animate(offset, {
					value = { glide_start, target },
					duration = motion.ms(GLIDE_MS),
					ease = "outQuad",
					onComplete = function()
						if shown_turn ~= view or glides ~= turn then
							return
						end
						local h = held:peek()
						local old = runways[h.id]
						local excess = if old then math.max(0, h.h - old.own()) else 0
						local live_target = offset:peek()
						local a_id = anchor_id_for(prompt_id)
						local a_el = tops[a_id] and tops[a_id]:peek()
						local l_el = list:peek()
						if a_el and l_el and a_el.y ~= nil and l_el.y ~= nil then
							local d = (a_el.y :: number) - (l_el.y :: number)
							if not (at_end:peek() and d < 0) then
								live_target = offset:peek() + d
							end
						end
						local landed_at = ui.now()
						ui.batch(function()
							held:set { id = "", h = 0 }
							gliding:set(false)
							if math.abs(offset:peek() - target) < 2 then
								offset:set(if old then math.max(0, live_target - excess) else PAST_END)
							end
						end)
						local function verify_landing()
							if shown_turn ~= view or glides ~= turn or wheeled_at >= landed_at then
								return
							end
							local cur_id = anchor_id_for(prompt_id)
							local cur_el = tops[cur_id] and tops[cur_id]:peek()
							local list_now = list:peek()
							if not cur_el or not list_now or cur_el.y == nil or list_now.y == nil then
								return
							end
							local delta = (cur_el.y :: number) - (list_now.y :: number)
							if at_end:peek() and delta < 0 then
								return
							end
							if math.abs(delta) >= 0.5 then
								offset:set(math.max(0, offset:peek() + delta))
							end
						end
						ui.after(0, verify_landing)
						ui.after(16, verify_landing)
						ui.after(48, verify_landing)
					end,
				})
			end
			ui.after(16, start_rise)
		end
		ui.after(16, function()
			if shown_turn ~= view or glides ~= turn then
				return
			end
			ui.batch(function()
				push()
				if not landing then
					local cur = offset:peek()
					offset:set(if cur >= 0.02 then cur - 0.01 else 0.01)
				end
			end)
			if landing then
				local waited = 0
				local function look()
					if shown_turn ~= view or glides ~= turn then
						return
					end
					local at = messages:index_of("id", landing)
					if at then
						rise(messages:at(at))
					elseif waited >= LANDING_MS then
						let_go()
					else
						waited += 16
						ui.after(16, look)
					end
				end
				look()
				return
			end
			local prompt: Message? = nil
			for i = count:peek(), 1, -1 do
				local m = messages:at(i)
				if m and m.role == "user" then
					prompt = m
					break
				end
			end
			rise(prompt)
		end)
	end
	local away = ui.state(`transcript_away{kept}`, false)
	local jump_w: number? = nil
	ui.effect(function()
		local shown = away:get()
		if props.on_jump_width then
			props.on_jump_width(if shown then jump_w else nil)
		end
	end)
	if props.on_jump_width then
		local say = props.on_jump_width
		ui.on_cleanup(function()
			say(nil)
		end)
	end
	if find then
		local f = find :: TranscriptFind
		ui.effect(function()
			local c = f.current()
			if not c then
				return
			end
			local m = messages:at(c.row)
			local row = if m then rows[m.id] else nil
			if row and row.outer:peek() then
				return
			end
			ui.after(0, function()
				local el = list:peek()
				if el then
					el:scroll_to_row(c.row, { align = "center" })
				end
			end)
		end)
	end
	local returning: { id: string, dy: number }? = nil
	local function hold_on(at: { id: string, dy: number }): boolean
		local r = rows[at.id]
		local row_el = r and r.outer:peek()
		local list_el = list:peek()
		if not row_el or not list_el or row_el.y == nil or list_el.y == nil then
			return false
		end
		local off = ((row_el.y :: number) - (list_el.y :: number)) - at.dy
		if math.abs(off) >= 0.5 then
			offset:set(math.max(0, offset:peek() + off))
		end
		return true
	end
	local function put_back(id: string): boolean
		local back = returning
		if not back or back.id ~= id then
			return false
		end
		return hold_on(back)
	end
	local function go_back(at: Anchor): boolean
		local index = messages:index_of("id", at.id)
		local el = list:peek()
		if not index or not el then
			return false
		end
		if not el.height or el.height <= 0 then
			waiting = { id = at.id, dy = at.dy }
			return true
		end
		here = { id = at.id, dy = at.dy, index = index }
		el:scroll_to_row(index, { align = "start" })
		local back = { id = at.id, dy = at.dy }
		returning = back
		local function correct()
			if returning ~= back then
				return
			end
			put_back(at.id)
		end
		ui.after(16, correct)
		ui.after(48, correct)
		ui.after(80, function()
			if returning == back then
				placing:set(false)
				returning = nil
			end
		end)
		return true
	end
	ui.effect(function()
		local target: any = waiting or here
		if not target then
			count:get()
			return
		end
		local index = messages:index_of("id", target.id)
		if not index then
			return
		end
		if waiting then
			local w = waiting :: Anchor
			waiting = nil
			go_back(w)
		elseif index ~= target.index and not at_end:peek() and not gliding:peek() then
			local at = { id = target.id, dy = target.dy }
			here = { id = target.id, dy = target.dy, index = index }
			ui.after(0, function()
				if here == nil or here.id ~= at.id or at_end:peek() or gliding:peek() then
					return
				end
				if not hold_on(at) then
					go_back(at)
				end
			end)
		end
	end)
	local hover = ui.state(`transcript_hover{kept}`, "")
	local function set_hover(id: string)
		if hover:peek() ~= id then
			trace("hover", id)
			hover:set(id)
		end
	end
	local keep = props.keep
	local function measure(): number
		local given: any = props.measure
		if type(given) == "function" then
			local follow: () -> number = given
			return follow()
		elseif type(given) == "number" then
			return given
		end
		return ui.theme.get("zeron.prose.measure") :: number
	end
	local function remember()
		if waiting then
			return
		end
		local el = list:peek()
		if not el or not el.y or not el.height or el.height <= 0 then
			return
		end
		local best: any = nil
		if not at_end:peek() then
			for id, r in rows do
				local row = r.outer:peek()
				if row and row.y and row.height and row.y + row.height > el.y and (not best or row.y < best.y) then
					best = { id = id, y = row.y, index = r.index:peek() }
				end
			end
		end
		here = if best then { id = best.id, dy = best.y - el.y, index = best.index } else nil
		if keep then
			keep:set(if best then { id = best.id, dy = best.y - el.y } else nil)
		end
	end
	local reading: { row: string, block: Ref, within: number, view: number? }? = nil
	local last_w: number? = nil
	local last_h: number? = nil
	local end_held = at_end:peek()
	ui.effect(function()
		if at_end:get() and not placing:get() then
			end_held = true
		end
	end)
	local function wheeled(): boolean?
		wheeled_at = ui.now()
		waiting = nil
		if gliding:peek() then
			glides += 1
			freeze_at = nil
			freeze_budget = 0
			if glide then
				glide:pause()
				glide = nil
			end
			gliding:set(false)
		end
		return nil
	end
	local focused_at = -math.huge
	local resizing_until = 0
	local resized_at = -math.huge
	local function find_reading()
		reading = nil
		local el = list:peek()
		if not el or not el.y or not el.height or el.height <= 0 then
			return
		end
		local top = el.y :: number
		local shown: { { id: string, el: any } } = {}
		for id, r in rows do
			local row = r.outer:peek()
			if row and row.y and row.height and row.y + row.height > top and row.y < top + el.height then
				table.insert(shown, { id = id, el = row })
			end
		end
		table.sort(shown, function(a, b)
			return a.el.y < b.el.y
		end)
		local crossing: { row: string, block: Ref, at: number, row_y: number }? = nil
		for _, r in shown do
			local set = BLOCKS[r.id]
			if not set then
				if r.el.y >= top then
					reading = { row = r.id, block = rows[r.id].outer, within = 0, view = r.el.y - top }
					return
				end
			else
				local pick: Ref? = nil
				local at: number? = nil
				for b in set do
					local be = b:peek()
					if be and be.y and be.height and be.y + be.height > top then
						if be.y >= top and (not at or be.y < at) then
							pick, at = b, be.y
						elseif be.y < top and not crossing then
							crossing = { row = r.id, block = b, at = be.y, row_y = r.el.y }
						end
					end
				end
				if pick and at then
					reading = { row = r.id, block = pick, within = at - r.el.y, view = at - top }
					return
				end
			end
		end
		if crossing then
			reading = { row = crossing.row, block = crossing.block, within = crossing.at - crossing.row_y, view = crossing.at - top }
		end
	end
	local function keep_reading()
		local r = reading
		if not r or at_end:peek() then
			return
		end
		local row = rows[r.row]
		local row_el = row and row.outer:peek()
		local be = r.block:peek()
		if not row_el or not be or row_el.y == nil or be.y == nil then
			return
		end
		local within = (be.y :: number) - (row_el.y :: number)
		local d = within - r.within
		if math.abs(d) >= 0.5 then
			offset:set(math.max(0, offset:peek() + d))
		end
		r.within = within
	end
	local function rested()
		remember()
		find_reading()
		if not at_end:peek() and not gliding:peek() and (ui.now() >= resizing_until or wheeled_at >= resized_at) then
			end_held = false
		end
		local h = held:peek()
		if h.id ~= "" and not gliding:peek() then
			local r = rows[h.id]
			local row_el = r and r.outer:peek()
			local el = list:peek()
			local away_from_view = not row_el
				or not el
				or row_el.y == nil
				or row_el.height == nil
				or el.y == nil
				or el.height == nil
				or (row_el.y :: number) + (row_el.height :: number) <= (el.y :: number)
				or (row_el.y :: number) >= (el.y :: number) + (el.height :: number)
			if away_from_view then
				held:set { id = "", h = 0 }
			end
		end
	end
	local rest = ui.debounced(offset, 150, { every = true })
	ui.after(150, rested)
	local first = true
	ui.effect(function()
		rest:get()
		if first then
			first = false
			return
		end
		rested()
	end)
	local spot = ui.state(`transcript_spot{kept}`, nil :: any)
	local read = SelectionMenu.read
	local function row_at(y: number): any
		for _, r in rows do
			local el = r.outer:peek()
			if el and el.y and el.height and y >= el.y and y < el.y + el.height then
				return r
			end
		end
		return nil
	end
	local function who(s: any): string
		local first = if s.top then row_at(s.top.y + s.top.h / 2) else nil
		local final = if s.bottom then row_at(s.bottom.y + s.bottom.h / 2) else nil
		local function name(r: any): string
			return if r.m.role == "user" then locale.s("ds.transcript.you") else r.m.model or locale.s("ds.transcript.agent")
		end
		if not first or not final then
			return locale.s("ds.transcript.several_messages")
		end
		if first == final then
			return name(first)
		end
		local span = math.abs(final.index:peek() - first.index:peek()) + 1
		if span == 2 and name(first) ~= name(final) then
			return locale.s("ds.transcript.two_names", { first = name(first), final = name(final) })
		end
		return locale.s("ds.transcript.n_messages", { n = tostring(span) })
	end
	local function place(s: any): any
		local el = list:peek()
		if not el or not el.x or not el.y or not el.width or not el.height then
			return nil
		end
		local b, t = s.bottom or s.top, s.top or s.bottom
		if not b or not t then
			return nil
		end
		local floor = el.height - foot() - ACTION - (if away:peek() then FOOT else MARGIN)
		local below = b.y + b.h + CLEAR - el.y
		if below <= floor then
			return { y = below, right = b.x + b.w - el.x }
		end
		local above = t.y - CLEAR - ACTION - el.y
		if above >= MARGIN then
			return { y = above, left = t.x - el.x }
		end
		return { y = floor, right = b.x + b.w - el.x }
	end
	local function quote_of(s: any): Quote.Quote
		local first = if s.top then row_at(s.top.y + s.top.h / 2) else nil
		local said: Message? = if first then first.state:peek() else nil
		local lead = if said then Quote.lead(s.text, said.text) else ""
		local final = if s.bottom then row_at(s.bottom.y + s.bottom.h / 2) else nil
		local from = if said and first == final then said.at else nil
		return { text = lead .. s.text, who = who(s), from = from }
	end
	local function settle()
		local s = read()
		local at = if s then place(s) else nil
		if at then
			local q = quote_of(s)
			at.text, at.who, at.from, at.offset = q.text, q.who, q.from, offset:peek()
		end
		spot:set(at)
	end
	local function take(act: ((q: Quote.Quote) -> ())?, q: Quote.Quote?)
		spot:set(nil)
		SelectionMenu.clear()
		if q and act then
			act(q)
		end
	end
	local function offers(s: any): { any }
		spot:set(nil)
		local q = quote_of(s)
		local out: { any } = {}
		if props.on_mention then
			table.insert(out, {
				label = locale.s("ds.transcript.mention"),
				icon = "chat-round-line",
				on_select = function()
					take(props.on_mention, q)
				end,
			})
		end
		if props.on_attach then
			table.insert(out, {
				label = locale.s("ds.transcript.attach"),
				icon = "paperclip",
				on_select = function()
					take(props.on_attach, q)
				end,
			})
		end
		return out
	end
	ui.effect(function()
		local at = spot:get()
		if at and math.abs(offset:get() - at.offset) > 1 then
			spot:set(nil)
		end
	end)
	local Action = ui.component(function(): Node
		local pill = ui.ref()
		ui.every(WATCH, function()
			if read() == nil then
				spot:set(nil)
				return false
			end
			return true
		end)
		local function word(text: Label, label: Label, act: ((q: Quote.Quote) -> ())?): Node
			return ui.button {
				label = label,
				h = WORD,
				px = "$zeron.space.snug",
				rounded = "$radius.full",
				bg = "#00000000",
				color = "$text.primary",
				text_size = "$font.size.sm",
				weight = "$font.weight.medium",
				cursor = "pointer",
				hover = { bg = "$hover" },
				active = { bg = "$pressed" },
				on_click = function()
					local at = spot:peek()
					take(act, if at then { text = at.text, who = at.who, from = at.from } else nil)
				end,
				text,
			}
		end
		local stood: any = nil
		local function standing(): any
			stood = spot:get() or stood
			return stood
		end
		local bar: ContainerProps = {
			ref = pill,
			absolute = true,
			top = function(): number
				local at = standing()
				return if at then at.y else 0
			end,
			left = function(): number
				local at = standing()
				local el = list:peek()
				if not at or not el then
					return 0
				end
				local w = pill.width or 0
				local x = if at.left then at.left else at.right - w
				return math.clamp(x, MARGIN, math.max(MARGIN, (list.width or 0) - w - MARGIN))
			end,
			gap = "$zeron.space.hair",
			items = "center",
			shadow = "$shadow.md",
			selectable = false,
			word(locale.t("ds.transcript.mention"), locale.t("ds.transcript.mention_hint"), props.on_mention),
			word(locale.t("ds.transcript.attach"), locale.t("ds.transcript.attach_hint"), props.on_attach),
		}
		control.contain(glass.style(bar, "menu"), { radius = "$radius.full", inset = "$zeron.space.hair", border = 1 })
		return ui.row(bar)
	end)
	local pending: (() -> ())? = nil
	ui.effect(function()
		local here = (at_end:get() and not placing:get()) or gliding:get()
		if pending then
			pending()
			pending = nil
		end
		if here then
			away:set(false)
		else
			pending = ui.after(150, function()
				pending = nil
				away:set(true)
			end)
		end
	end)

	local function row(m: Message, index: State<number>, state: State<Message>): Node
		local mine = m.role == "user"
		local function need(): number
			local h = held:get()
			if h.id == m.id then
				return h.h
			end
			local i = index:get()
			if i ~= count:get() then
				return 0
			end
			if mine then
				if not sent_here(m.id) then
					return 0
				end
				return math.max(0, (list.height or 0) - switch_height_above(i))
			end
			if i < 2 then
				return 0
			end
			local p = pin:get()
			local prompt = messages:at(i - 1)
			if not prompt or prompt.id ~= p.id or not sent_here(prompt.id) then
				return 0
			end
			local sw_h = switch_height_above(i - 1)
			local prompt_pt = if switch_above_index(i - 1) then SEAM_GAP else TURN_GAP
			return math.max(0, (list.height or 0) - (p.h + prompt_pt) - sw_h)
		end
		local function last(): boolean
			return index:get() == count:get()
		end
		local inner = ui.ref()
		local outer = ui.ref()
		local row_w: number? = nil
		rows[m.id] = { outer = outer, inner = inner, index = index, m = m, state = state }
		ui.on_cleanup(function()
			rows[m.id] = nil
		end)
		local function pt(): number
			if m.role == "wake" then
				return 0
			end
			if mine and index:get() > 1 then
				local prev = messages:at(index:get() - 1)
				if prev and prev.role == "switch" then
					return SEAM_GAP
				end
			end
			return TURN_GAP
		end
		local function hovered(): boolean
			return hover:get() == m.id
		end
		if mine or m.role == "switch" then
			tops[m.id] = outer
			ui.on_cleanup(function()
				tops[m.id] = nil
			end)
		end
		runways[m.id] = {
			need = need,
			own = function(): number
				return (inner.height or 0) + pt()
			end,
			outer_h = function(): number
				return outer.height or sizes[m.id] or 0
			end,
		}
		ui.on_cleanup(function()
			runways[m.id] = nil
		end)
		return ui.row {
			ref = outer,
			on_wheel = wheeled,
			on_resize = function(size: { w: number, h: number })
				if TRACING then
					trace("row", m.id, size.h, need())
				end
				size_row(m.id, size.h)
				put_back(m.id)
				local width_changed = row_w ~= nil and math.abs(size.w - (row_w :: number)) >= 0.5
				row_w = size.w
				if not end_held and reading and reading.row == m.id and (width_changed or ui.now() < resizing_until) then
					keep_reading()
				end
			end,
			w_full = true,
			justify = "center",
			items = "start",
			px = if props.side then ui.raw(props.side, "a little wider than the composer") else "$space.5",
			pt = function(): number
				return ui.raw(pt(), "Zeron's gaps over a message (transcript.rs top_gap_for)")
			end,
			pb = function(): number
				return if last() then ui.raw(TAIL + foot_target(), "the air at its end, and the room held for what floats over its foot") else 0
			end,
			relative = true,
			min_h = need,
			ui.column {
				ref = inner,
				on_resize = if mine
					then function(size: { w: number, h: number })
						if index:peek() >= count:peek() - 1 then
							local prev = pin:peek()
							if prev.id ~= m.id or math.abs(prev.h - size.h) >= 0.5 then
								pin:set { id = m.id, h = size.h }
							end
						end
					end
					else nil,
				w_full = true,
				max_w = measure,
				min_w = 0,
				on_hover = if m.role == "switch"
					then nil
					else function(inside: boolean)
						if inside then
							set_hover(m.id)
						elseif hover:peek() == m.id then
							set_hover("")
						end
					end,
				if m.role == "switch" then seam(m)
					elseif m.role == "wake" then ui.column {
						w_full = true,
						provide = { message = m.id },
						waiting_line(state, nil, props.turn_state),
					}
					elseif mine then ui.column {
						hook = "chat.message.prompt",
						class = "message message-user",
						provide = { message = m.id },
						w_full = true,
						if m.sender then sender_line(m, props) else nil,
						UserMessage {
							id = m.id,
							text = m.text,
							attachments = m.attachments,
							now = function(): any
								return state:get()
							end,
							open = props.open_link,
							link_menu = props.link_menu,
							pictures = props.sent_pictures,
							find = if find_for then find_for(`{m.id}:u`) else nil,
						},
						strip(m, state, hovered),
						waiting_line(state, props.on_retry, props.turn_state),
					}
					else reply(m, state, props.draft, hovered, props.compact, { turn_state = props.turn_state, view = list, offset = offset, at_end = at_end, row = outer, pictures = props.pictures, shown_pictures = props.sent_pictures, open = props.open_link, link_menu = props.link_menu, link_chip = props.link_chip, open_subagent = props.on_open_subagent, chat_of = props.chat_of, open_chat = props.open_sender, find = find_for }),
			},
		}
	end

	local function List(): Node
		return ui.list {
			id = "transcript",
			ref = list,
			label = locale.t("ds.transcript.conversation"),
			data = messages,
			key = "id",
			row = row,
			row_text = function(i: number): string
				local m = messages:at(i)
				return if m then m.text else ""
			end,
			offset = offset,
			on_mount = function(_el)
				local at = if keep and not was_at_end then keep:peek() else nil
				if at and go_back(at) then
					return
				end
				if at then
					waiting = { id = at.id, dy = at.dy }
				end
				placing:set(false)
				to_end(list, offset, count:peek())
			end,
			measured = true,
			on_resize = function(size: { w: number, h: number })
				local held = waiting
				if held and size.h > 0 and messages:index_of("id", held.id) then
					waiting = nil
					go_back(held)
				end
				local widened = last_w ~= nil and math.abs(size.w - last_w) >= 0.5
				local changed = widened or (last_h ~= nil and math.abs(size.h - last_h) >= 0.5)
				last_w, last_h = size.w, size.h
				local r = reading
				if widened and r and not end_held and r.view ~= nil then
					local function settle()
						if end_held or reading ~= r then
							return
						end
						local be, list_el = r.block:peek(), list:peek()
						if not be or not list_el or be.y == nil or list_el.y == nil then
							return
						end
						local off = ((be.y :: number) - (list_el.y :: number)) - r.view
						if math.abs(off) >= 0.5 then
							offset:set(math.max(0, offset:peek() + off))
						end
					end
					ui.after(0, settle)
					ui.after(16, settle)
					ui.after(48, settle)
				end
				if changed then
					resized_at = ui.now()
					resizing_until = resized_at + 300
					if end_held and not gliding:peek() then
						local el = list:peek()
						if el then
							el:scroll_to_row(count:peek(), { align = "end" })
						end
						local armed = ui.now()
						ui.after(0, function()
							if not end_held or gliding:peek() then
								return
							end
							if wheeled_at >= armed and not at_end:peek() then
								trace("scrolled away mid-resize: the end let go", offset:peek())
								end_held = false
								return
							end
							if focused_at >= armed then
								trace("focus came in mid-resize: the end let go", offset:peek())
								end_held = false
								return
							end
							to_end(list, offset, count:peek())
						end)
						return
					end
				end
				if reading == nil then
					find_reading()
				end
			end,
			on_focus = function()
				focused_at = ui.now()
			end,
			follow = true,
			at_end = at_end,
			height = ESTIMATE,
			estimate = ROW_ESTIMATE,
			overscan = 3,
			w_full = true,
			h_full = true,
			fade = function(): { number }
				return { 24, math.max(24, foot_target()) + (props.fade_lead or 0) }
			end,
			scroll_padding = function(): { top: number, bottom: number }
				return { top = 24 + 8, bottom = math.max(24, foot_target()) + 8 }
			end,
			snap = true,
		}
	end
	local placed = ui.use_state(0)
	local function fresh(id: string?)
		if id == showing then
			return
		end
		showing = id
		shown_turn += 1
		opened_at = ui.now()
		if not props.ref then
			list = ui.ref()
		end
		was_at_end = was_at_end_of(id)
		restoring = props.keep ~= nil and props.keep:peek() ~= nil and not was_at_end
		if glide then
			glide:pause()
			glide = nil
		end
		here, waiting, returning, reading = nil, nil, nil, nil
		sizes, known, seen_n = {}, 0, 0
		last_w, last_h = nil, nil
		end_held = not restoring
		wheeled_at, focused_at, resizing_until, resized_at = -math.huge, -math.huge, 0, -math.huge
		freeze_at = nil
		freeze_budget = 0
		ui.batch(function()
			at_end:set(not restoring)
			placing:set(restoring)
			held:set { id = "", h = 0 }
			gliding:set(false)
			pin:set { id = "", h = 0 }
			hover:set("")
			spot:set(nil)
			sized:set(sized:peek() + 1)
		end)
		ui.after(150, rested)
		placed:set(placed:peek() + 1)
	end

	return ui.overlay {
		w_full = true,
		h_full = true,
		Lightbox.Host(),
		on_hover = function(inside: boolean)
			if not inside then
				hover:set("")
			end
		end,
		ui.div {
			absolute = true,
			left = 0,
			right = 0,
			top = 0,
			bottom = 0,
			SelectionMenu {
				w_full = true,
				h_full = true,
				more = offers,
				on_release = if props.on_mention or props.on_attach
					then function()
						ui.after(0, settle)
					end
					else nil,
				if props.session
					then ui.presence(function(): string
						return (props.session :: State<string?>):get() or ""
					end, function(id: string): Node
						fresh(if id == "" then nil else id)
						return List()
					end, { w_full = true, h_full = true })
					else List(),
			},
		},
		Rail {
			id = "transcript-rail",
			offset = offset,
			settle = function(): number
				return placed:get()
			end,
			extent = extent,
			view = function(): number
				return list.height or 0
			end,
			track = function(): number
				return list.height or 0
			end,
		},
		ui.presence(function()
			return if spot:get() then "shown" else nil
		end, function()
			return Action {}
		end, {
			absolute = true,
			left = 0,
			right = 0,
			top = 0,
			bottom = 0,
			pointer_events = "none",
			enter = { opacity = { 0, 1 }, y = { 4, 0 }, duration = 140, ease = "outQuad" },
			exit = { opacity = 0, duration = 90 },
		}),
		ui.row {
			absolute = true,
			left = 0,
			right = 0,
			bottom = function(): number
				local f = foot()
				return if f > 0 then f + 2 else 0
			end,
			pt = ui.raw(36, "room above the floating pill for its drop shadow when clipped above the composer"),
			pb = function(): number
				return ui.raw(if foot() > 0 then 4 else 6, "Zeron's: the pill floats six above the composer")
			end,
			overflow = "hidden",
			justify = "center",
			pointer_events = "none",
			x = motion.spring(ui.computed(function(): number
				local other = if props.beside then props.beside() else nil
				return if other and other > 0 then -(other + 8) / 2 else 0
			end), { stiffness = 380, damping = 30 }),
			ui.presence(function()
				return if away:get() then "away" else nil
			end, function()
				local pill = glass.style({
					label = locale.t("ds.transcript.jump_to_latest"),
					h = 30,
					px = "$space.3",
					gap = "$space.2",
					items = "center",
					rounded = "$zeron.prose.bubble.radius",
					cursor = "pointer",
					color = "$text.primary",
					text_size = "$font.size.sm",
					weight = "$font.weight.medium",
					hover = { bg = "$zeron.menu.solid" },
					active = { bg = "$zeron.menu.solid" },
				}, "menu")
				pill.shadow = "$shadow.md"
				local pill_ref = ui.ref()
				pill.ref = pill_ref
				pill.on_resize = function(size: { w: number, h: number })
					jump_w = size.w
					if props.on_jump_width and away:peek() then
						props.on_jump_width(size.w)
					end
				end
				pill.on_click = function()
					if props.on_jump then
						local el = pill_ref:peek()
						if el then
							el:blur()
						end
						props.on_jump()
					end
					show_end()
				end
				pill[1] = ui.show(writing, status.StatusDot { kind = "working" })
				pill[2] = ui.text(function()
					return if writing:get() then locale.s("ds.transcript.new_reply") else locale.s("ds.transcript.jump_to_latest")
				end)
				pill[3] = Icon { name = "arrow-down", size = 14 }
				return ui.button(pill)
			end, {
				enter = { opacity = { 0, 1 }, y = { 8, 0 }, duration = 180, ease = "outQuad" },
				exit = { opacity = 0, y = 8, duration = 120 },
			}),
		},
	}
end

local KNOWN_HARNESSES: { [string]: { label: string, mark: Mark.Name } } = {
	["claude-code"] = { label = "Claude Code", mark = "claude" },
	["codex"] = { label = "Codex", mark = "openai" },
	["cursor"] = { label = "Cursor", mark = "cursor" },
	["grok"] = { label = "Grok", mark = "grok" },
	["devin"] = { label = "Devin", mark = "devin" },
	["opencode"] = { label = "OpenCode", mark = "opencode" },
	["pi"] = { label = "Pi", mark = "pi" },
	["omp"] = { label = "Oh My Pi", mark = "omp" },
	["hermes"] = { label = "Hermes", mark = "hermes" },
	["antigravity"] = { label = "Antigravity", mark = "antigravity" },
	["muse"] = { label = "Muse", mark = "muse" },
	["mock"] = { label = "Mock", mark = "claude" },
}

local function harness_side(catalog: any, id: string): (string, Mark.Name?)
	if catalog and catalog.harnesses then
		for _, h in catalog.harnesses do
			if h.id == id then
				return h.label or id, h.mark
			end
		end
	end
	local known = KNOWN_HARNESSES[id]
	if known then
		return known.label, known.mark
	end
	if string.sub(id, 1, 4) == "acp." then
		return id, id :: any
	end
	return id, nil
end

local function session_harness(catalog: any, sess: any): string?
	if not sess then
		return nil
	end
	if type(sess.agent) == "string" and sess.agent ~= "" then
		return sess.agent
	end
	if type(sess.harness) == "string" and sess.harness ~= "" then
		return sess.harness
	end
	if type(sess.model) == "string" and sess.model ~= "" then
		if catalog and catalog.models then
			for _, m in catalog.models do
				if m.value == sess.model and type(m.harness) == "string" and m.harness ~= "" then
					return m.harness
				end
			end
		end
		return string.match(sess.model, "^([^/]+)/")
	end
	return nil
end

local function switch_row(catalog: any, from_harness: string?, to_harness: string?, mid: string): Message?
	if not from_harness or not to_harness or from_harness == "" or to_harness == "" or from_harness == to_harness then
		return nil
	end
	local from_label, from_mark = harness_side(catalog, from_harness)
	local to_label, to_mark = harness_side(catalog, to_harness)
	return {
		id = `switch:{mid}`,
		role = "switch",
		text = "",
		from = from_label,
		to = to_label,
		from_mark = from_mark,
		to_mark = to_mark,
	}
end

return {
	Transcript = Transcript,
	PAST_END = PAST_END,
	sent_here = mark_sent,
	session_harness = session_harness,
	switch_row = switch_row,
	latest = function(name: string?)
		local go = if name then named_shown[name] else shown
		if go then
			go()
		end
	end,
	send = function(push: () -> (), id: string?, name: string?)
		if id then
			mark_sent(id)
		end
		local go = if name then named_sending[name] else sending
		if go then
			go(push)
		else
			push()
		end
	end,
	steer = function(deliver: () -> (), id: string, name: string?)
		mark_sent(id)
		local go = if name then named_sending[name] else sending
		if go then
			go(deliver, id)
		else
			deliver()
		end
	end,
}

end)()
local lanes = require("@app/screens/chat/lanes")
local TurnGlue = require("@app/screens/chat/turn_glue")
local store = require("@app/screens/chat/store")
local prefs = require("@app/screens/settings/prefs")
local locale = require("@ds/locale")
local sessions = require("@account/sessions")
local route = require("@app/screens/shell/route")
local Where = require("@app/screens/chat/where")
local Dock = require("@app/screens/chat/dock")
local CloudTray = require("@app/screens/chat/cloud_tray")
local LinkNotice = require("@app/screens/chat/link_notice")
local ReplyImages = require("@app/screens/chat/reply_images")
local FileLinks = require("@app/screens/chat/file_links")
local LinkChips = require("@app/screens/chat/link_chips")
local LinkMenu = require("@app/screens/chat/link_menu")
local boundary = require("@app/screens/shell/boundary")
local Quote = require("@ds/quote")
local Draft = require("@ds/draft_text")
local ComposerAtoms = require("@ds/composer_atoms")
local Shared = require("@app/screens/chat/shared")
local Asks = require("@app/screens/chat/asks")
local Carried = require("@app/screens/chat/carried")
local Completions = require("@app/screens/chat/completions")
local Find = require("@app/screens/chat/find")
local Invocations = require("@app/screens/chat/invocations")
local ZeronCommands = require("@app/screens/chat/zeron_commands")
local look = require("@app/screens/shell/project_look")
local Appshots = require("@app/screens/chat/appshots")
local DropOverlay = require("@ds/drop_overlay")

local function same(a: any, b: any): boolean
	if a == b then
		return true
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

local M = {}

local function row_of(chat: string?): any
	if not chat then
		return nil
	end
	for _, list in sessions.now:get().children or {} do
		for _, c in list do
			if c.id == chat then
				return c
			end
		end
	end
	return nil
end

function M.title(tab: any): string
	local row = if tab.kind == "side_chat" then row_of(tab.chat) else nil
	if row and row.title and row.title ~= "" then
		return row.title
	end
	if tab.title and tab.title ~= "" then
		return tab.title
	end
	return locale.s(if tab.kind == "subagent" then "chat.lane_tab.subagent" else "chat.lane_tab.side_chat")
end

function M.icon(_tab: any): string
	return "side-chat"
end

local function project_of(tab: any, picked: State<string?>): any
	local chat = tab.chat
	local parent = lanes.unsent:get()[chat]
	local id: string? = nil
	if parent then
		id = picked:get()
	else
		local s = lanes.view(tab.id).session:get()
		if s and s.id == chat and s.harness then
			id = s.project
			parent = nil
		else
			local row = row_of(chat)
			parent = if row then row.parent else nil
		end
	end
	local now = sessions.now:get()
	if not id and parent then
		for _, c in now.chats do
			if c.id == parent then
				id = c.project
			end
		end
	end
	for _, p in now.projects do
		if p.id == id then
			return p
		end
	end
	return nil
end

function M.tile(tab: any): Node
	local picked = ui.state(`chat_lane_project_{tab.chat}`, nil :: string?)
	return ui.presence(function(): string
		local p = project_of(tab, picked)
		return if p then p.id else ""
	end, function(which: string): Node
		if which == "" then
			return ds.Tile { size = 20, inside = ds.Icon { name = "side-chat", size = 14 } }
		end
		return ds.Tile {
			size = 20,
			label = function(): string?
				local p = project_of(tab, picked)
				return if p then p.name else nil
			end,
			hue = function(): string?
				local p = project_of(tab, picked)
				return if p then look.of(p).hue else nil
			end,
			src = function(): string?
				local p = project_of(tab, picked)
				return if p then look.of(p).src else nil
			end,
			emoji = function(): string?
				local p = project_of(tab, picked)
				return if p then look.of(p).emoji else nil
			end,
			project = function(): string?
				local p = project_of(tab, picked)
				return if p then p.id else nil
			end,
		}
	end, { w = 20, h = 20, shrink = 0 })
end

local TAB_STATES: { [string]: boolean } = { approval = true, input = true, working = true, connecting = true }
function M.state(tab: any): string?
	local row = row_of(tab.chat)
	local kind = if row then row.status else nil
	return if kind and TAB_STATES[kind] then kind else nil
end

local finders: { [string]: any } = {}
local pickers: { [string]: State<number> } = {}
local focusers: { [string]: State<number> } = {}
local composing: { [State<number>]: {} } = {}

function M.open_find(tab: any): boolean
	local find = finders[tab.id]
	return find ~= nil and find.open()
end

function M.open_model(tab: any): boolean
	local picker = pickers[tab.id]
	if not picker then
		return false
	end
	picker:add(1)
	return true
end

function M.focus_composer(tab: any): boolean
	local focus = focusers[tab.id]
	if not focus or not composing[focus] then
		return false
	end
	focus:add(1)
	return true
end

local function composer(chat: string, view: any, name: string, focus: State<number>, open_model: State<number>, split: boolean?, focused: (() -> boolean)?, own_draft: State<string>?, own_atoms: State<{ ComposerAtoms.AtomEntry }>?, dock_target: State<number>?): Node
	local draft = if not split and own_draft then own_draft else ui.state(if split then `chat_split_draft_{chat}` else `chat_lane_draft_{chat}`, "")
	local atoms = if not split and own_atoms then own_atoms else ui.state(if split then `chat_split_atoms_{chat}` else `chat_lane_atoms_{chat}`, {} :: { ComposerAtoms.AtomEntry })
	local carried = ui.use_state({} :: { any })
	ui.effect(function()
		carried:set(Shared.cargo_of(chat))
	end)
	local quotes = ui.state(`chat_lane_quotes_{chat}`, {} :: { [string]: string })
	local snap = ui.use_state(0)
	if split and focused then
		local was = focused()
		ui.effect(function()
			local now = focused()
			if now ~= was then
				was = now
				snap:set(snap:peek() + 1)
			end
		end)
	end
	local function remove_carried(cid: string)
		Shared.remove_cargo_of(chat, cid)
		if not split then
			local next_text, next_atoms, changed = ComposerAtoms.remove_by_cargo(draft:peek(), ComposerAtoms.live(atoms), cid)
			if changed then
				ComposerAtoms.apply(draft, atoms, next_text, next_atoms)
			end
		end
	end
	local chosen = if split then ui.use_state({} :: { [string]: boolean }) else ui.state(`chat_lane_chosen_{chat}`, {} :: { [string]: boolean })
	if split then
		local pulled, pushed, known = nil :: number?, nil :: number?, -1
		ui.effect(function()
			Shared.track_draft_of(chat)
			local echo = pushed
			pushed = nil
			local size = Shared.draft_size_of(chat)
			if echo ~= nil and size == echo then
				return
			end
			local d = Shared.draft_of(chat)
			if size ~= known or draft:peek() ~= d.text or #ComposerAtoms.live(atoms) ~= #d.atoms then
				pulled, known = size, size
				ComposerAtoms.apply(draft, atoms, d.text, d.atoms)
			end
			chosen:set(d.chosen)
		end)
		local first = true
		ui.effect(function()
			local size = Draft.size(draft)
			known = size
			local echo = pulled
			pulled = nil
			if echo ~= nil and size == echo then
				return
			end
			local text = draft:peek()
			if first then
				first = false
				if Shared.draft_of(chat).text == text then
					return
				end
			end
			pushed = size
			Shared.set_draft_of(chat, "text", text)
		end)
		ui.effect(function()
			local picked = chosen:get()
			if Shared.chosen_of(chat) ~= picked then
				Shared.set_draft_of(chat, "chosen", picked)
			end
		end)
	end
	local notice = ui.use_state(nil :: any)
	local asks = Asks.bind {
		id = function(): string?
			return chat
		end,
		session = function(): any
			return view.session:get()
		end,
		chosen = chosen,
		asked = ui.state(`chat_split_asked_{chat}`, nil :: any),
		name = name,
		say = function(tone: string, key: string)
			notice:set({ tone = tone, text = locale.s(key), dismissable = true })
		end,
	}
	local made = {}
	composing[focus] = made
	ui.on_cleanup(function()
		if composing[focus] == made then
			composing[focus] = nil
		end
	end)
	local tray = ui.state(`chat_split_tray_{chat}`, nil :: any)
	local session = view.session
	local machine = CloudTray.bind {
		chat = function(): string?
			return chat
		end,
		device = function(): string?
			local s = session:get()
			return s and s.device
		end,
		running = function(): boolean
			local s = session:get()
			return s ~= nil and s.running == true
		end,
	}
	local editing = ui.state(`chat_lane_editing_{chat}`, nil :: { item: string, aside: string, aside_cargo: { any }?, aside_atoms: { any }? }?)
	local edits = Asks.queue_edits {
		id = function(): string?
			return chat
		end,
		text = draft,
		atoms = atoms,
		editing = editing,
		focus = function()
			focus:add(1)
		end,
		say = function(tone: string, key: string)
			notice:set({ tone = tone, text = locale.s(key), dismissable = true })
		end,
		cargo = function(): { any }
			return Shared.peek_cargo(chat)
		end,
		set_cargo = function(list: { any })
			Shared.set_cargo_of(chat, list)
		end,
	}
	if not split then
		ui.effect(function()
			local e = editing:get()
			local s = session:get()
			if not e or not s or s.state == "loading" then
				return
			end
			for _, row in s.queue or {} do
				if row.id == e.item and not row.editing then
					ui.batch(function()
						editing:set(nil)
						ComposerAtoms.apply(draft, atoms, e.aside, e.aside_atoms or {})
						if e.aside_cargo then
							Shared.set_cargo_of(chat, e.aside_cargo)
						end
					end)
				end
			end
		end)
	end
	local running = ui.computed(function(): boolean
		local s = session:get()
		return s ~= nil and s.running == true
	end)
	local model = ui.state(`chat_lane_model_{chat}`, nil :: string?)
	local effort = ui.state(`chat_lane_effort_{chat}`, nil :: string?)
	local access = ui.state(`chat_lane_access_{chat}`, nil :: string?)
	local project = ui.state(`chat_lane_project_{chat}`, nil :: string?)
	local device = ui.state(`chat_lane_device_{chat}`, nil :: string?)
	local checkout = ui.state(`chat_lane_checkout_{chat}`, nil :: string?)
	local fast = ui.state(`chat_lane_fast_{chat}`, false)
	local options = ui.state(`chat_lane_options_{chat}`, nil :: { [string]: any }?)
	local plan = ui.state(`chat_lane_plan_{chat}`, false)
	local branch = ui.state(`chat_lane_branch_{chat}`, nil :: string?)
	local seed = ui.state(`chat_lane_place_{chat}`, nil :: { [string]: any }?)
	local function unsent(): boolean
		return lanes.unsent:get()[chat] ~= nil
	end
	local function parent_of(): (any?, any?)
		local parent = lanes.unsent:get()[chat]
		if not parent then
			return nil, nil
		end
		local row: any = nil
		for _, c in sessions.now:get().chats do
			if c.id == parent then
				row = c
			end
		end
		local open = store.session:get()
		return row, if open and open.id == parent then open else nil
	end
	local function as_made(): (string?, string?, string?, string?)
		local s = session:get()
		if s and s.harness then
			return s.harness, s.model, s.effort, s.access
		end
		local row, open = parent_of()
		if open and open.harness then
			return open.harness, open.model, open.effort, open.access
		end
		if row then
			local m = row.model
			if m and row.harness and not string.find(m, "/", 1, true) then
				m = `{row.harness}/{m}`
			end
			return row.harness, m, nil, nil
		end
		return nil, nil, nil, nil
	end
	local seeded = ui.state(`chat_lane_seeded_{chat}`, {} :: { [string]: any })
	ui.effect(function()
		local harness, want, eff, acc = as_made()
		if not want and harness then
			for _, m in store.catalog:get().models do
				if m.harness == harness then
					want = m.value
					break
				end
			end
		end
		acc = acc or "full"
		local was = seeded:peek()
		local now = table.clone(was)
		local first = next(was) == nil
		if want then
			if (first or model:peek() == was.model) and model:peek() ~= want then
				model:set(want)
			end
			now.model = want
		end
		if (first or effort:peek() == was.effort) and effort:peek() ~= eff then
			effort:set(eff)
		end
		now.effort = eff
		if (first or access:peek() == was.access) and access:peek() ~= acc then
			access:set(acc)
		end
		now.access = acc
		local made = session:get()
		if not made or not made.harness then
			local _, open = parent_of()
			made = open
		end
		for key, st in { fast = fast, options = options, plan = plan } :: { [string]: any } do
			local v = if made then made[key] else nil
			local before = if was[key] ~= nil then was[key] elseif key == "options" then nil else false
			if v ~= nil and (first or same(st:peek(), before)) and not same(st:peek(), v) then
				st:set(v)
			end
			now[key] = v
		end
		if not same(now, was) then
			seeded:set(now)
		end
	end)
	ui.effect(function()
		if not unsent() or seed:peek() ~= nil then
			return
		end
		local row = parent_of()
		if not row then
			return
		end
		local place = {
			project = row.project or Where.NO_PROJECT,
			device = row.device,
			checkout = "local",
			branch = row.branch,
		}
		local at = lanes.starts:peek()[chat]
		local start_project = if at and at.project then at.project elseif at and at.device and at.device ~= place.device then nil else place.project
		local start_device = if at and at.device then at.device else place.device
		local moved = start_project ~= place.project or start_device ~= place.device
		project:set(start_project)
		device:set(start_device)
		checkout:set(place.checkout)
		branch:set(if moved then nil else place.branch)
		seed:set(place)
	end)
	local where = Where.bind {
		device = device,
		project = project,
		checkout = checkout,
		branch = branch,
		active = unsent,
		slot = `lane.{chat}`,
		remember = false,
	}
	local devices = ui.computed(function(): { any }
		local out = {}
		for _, d in where.devices:get() do
			if not d.cloud then
				table.insert(out, d)
			end
		end
		return out
	end)
	local function branch_fixed(): any
		if unsent() then
			return nil
		end
		local s = session:get()
		local function project_row(id: string?): any?
			for _, p in sessions.projects:get() do
				if p.id == id then
					return p
				end
			end
			return nil
		end
		if not s or s.harness == nil then
			local p = project_row(project:get())
			return {
				name = branch:get(),
				worktree = checkout:get() == "worktree",
				project = if p then p.name else nil,
				hue = if p then (route.look(p.id) or { hue = route.hue(p.id) }).hue else nil,
				src = if p then (route.look(p.id) or {}).src else nil,
				emoji = if p then (route.look(p.id) or {}).emoji else nil,
			}
		end
		local p = project_row(s.project)
		local on: string? = nil
		for _, d in sessions.devices:get() do
			if d.id == s.device then
				on = d.name
			end
		end
		return {
			device = on,
			name = s.branch,
			worktree = p ~= nil and s.cwd ~= nil and s.cwd ~= p.path,
			project = if p then p.name else nil,
			hue = if p then (route.look(p.id) or { hue = route.hue(p.id) }).hue else nil,
			src = if p then (route.look(p.id) or {}).src else nil,
			emoji = if p then (route.look(p.id) or {}).emoji else nil,
		}
	end
	local function picks(): { [string]: any }
		local m = model:peek()
		local out: { [string]: any } = { model = m, effort = effort:peek(), access = access:peek(), fast = fast:peek(), options = options:peek(), plan = plan:peek() }
		for _, c in store.catalog:peek().models do
			if c.value == m then
				out.harness = c.harness
			end
		end
		if not out.harness and type(m) == "string" then
			out.harness = string.match(m, "^([^/]+)/")
		end
		return out
	end
	local function place(): { [string]: any }?
		local was = seed:peek()
		if
			was
			and project:peek() == was.project
			and device:peek() == was.device
			and checkout:peek() == was.checkout
			and branch:peek() == was.branch
		then
			return nil
		end
		return where.plan() :: any
	end
	if lanes.take_keys:peek()[chat] then
		ui.on_mount(function()
			local left = table.clone(lanes.take_keys:peek())
			left[chat] = nil
			lanes.take_keys:set(left)
			focus:add(1)
		end)
	end
	local accounts = Shared.model_accounts(function(): string?
		if unsent() then
			return device:get()
		end
		local s = session:get()
		return if s then s.device else nil
	end)
	local function run_command(command: string)
		if command == "model" then
			open_model:add(1)
		else
			ZeronCommands.run(command, if unsent() then nil else chat)
		end
	end
	local completions = if split
		then nil
		else Completions.bind {
			key = `chat_lane_{chat}`,
			text = draft,
			agent = function(): string?
				return Completions.agent_of(model:get(), if unsent() then nil else session:get())
			end,
			target = function(): any
				if unsent() then
					local p = project:get()
					return if p and p ~= Where.NO_PROJECT then { space = p, device = device:get() } else nil
				end
				local s = session:get()
				return { chat = chat, device = if s then s.device else nil }
			end,
			files = function(): any
				if unsent() then
					local p = project:peek()
					return if p and p ~= Where.NO_PROJECT then { space = p, device = device:peek() } else nil
				end
				local s = session:peek()
				return { chat = chat, device = if s then s.device else nil }
			end,
			in_chat = function(): boolean
				return not unsent()
			end,
			run = run_command,
			cargo = function(): { any }
				return carried:get()
			end,
			chat = function(): string?
				return chat
			end,
		}
	local dictation = Dictation.bind(draft, function(): string
		local edit = editing:get()
		return `{chat}|{name}|{if edit then edit.item else ""}`
	end, function(): boolean
		local current = session:get()
		return asks.question:get() ~= nil or asks.approval:get() ~= nil
			or (current ~= nil and (current.state == "missing" or current.state == "offline"))
			or (focused ~= nil and not focused())
	end, name)
	return ds.Composer {
		dictation = dictation,
		on_sizes = if dock_target
			then function(sizes: ds.ComposerSizes)
				if math.abs(dock_target:peek() - sizes.target) > 0.01 then
					dock_target:set(sizes.target)
				end
			end
			else nil,
		value = draft,
		atoms = atoms,
		snap = if split then snap else nil,
		aside = function(): number?
			return Shared.pill_width_of("jump", name):get()
		end,
		on_pill_width = Shared.pill_teller("waiting", name),
		cargo = carried,
		on_remove_cargo = remove_carried,
		cargo_chip = Carried.chip_spec,
		drop_overlay = false,
		on_attach = if split
			then nil
			else function()
				ui.open_files({ title = ui.t("chat.composer.attach_files"):get(), multiple = true }):after(function(files: any)
					if files and #files > 0 then
						Shared.attach_files(files, chat)
						focus:add(1)
					end
				end, function() end)
			end,
		on_paste_image = if split
			then nil
			else function(): boolean
				store.paste_image():after(function(path: string?)
					if type(path) == "string" and path ~= "" then
						Shared.attach_pasted_image(path, chat)
						focus:add(1)
					end
				end, function() end)
				return true
			end,
		focus = if split then nil else focus,
		placeholder = locale.s(if split then "chat.composer.placeholder" else "chat.lane_tab.placeholder"),
		running = running,
		access = access,
		access_auto = function(): boolean
			return store.offers_auto(model:get())
		end,
		plan = plan,
		model = model,
		effort = effort,
		fast = fast,
		options = options,
		open_model = open_model,
		send_with = function(): string
			return prefs.send_with:get()
		end,
		on_escape = function(): boolean
			return store.escape_chat(chat, running:peek())
		end,
		disabled = function(): boolean
			local s = session:get()
			return s ~= nil and (s.state == "missing" or s.state == "offline")
		end,
		mentions = if completions then completions.lists else nil,
		on_mention = if completions then completions.on_mention else nil,
		mention_empty = if completions then completions.empty else nil,
		mention_sections = if completions then completions.sections else nil,
		notice = ui.computed(function(): any
			local mine = notice:get()
			if mine then
				return mine
			end
			local link = machine.cloud_link(Draft.has_text(draft))
			return if link then LinkNotice.of { cloud = link } else nil
		end),
		on_dismiss_notice = function()
			notice:set(nil)
		end,
		on_notice_action = machine.wake,
		alerts = machine.alerts,
		on_alert_action = machine.on_alert,
		on_dismiss_alert = machine.dismiss,
		harnesses = function(): { any }
			return store.catalog:get().harnesses
		end,
		models_loading = function(): boolean
			return store.catalog:get().complete ~= true
		end,
		models = function(): { any }
			return store.catalog:get().models
		end,
		accounts = accounts.accounts,
		account_group = accounts.account_group,
		on_account = accounts.on_account,
		on_accounts_open = accounts.on_accounts_open,
		usage = function(): any
			local s = session:get()
			if not s or (s.context_tokens == nil and s.context_window == nil) then
				return nil
			end
			return { tokens = s.context_tokens, window = s.context_window }
		end,
		project = project,
		projects = where.projects,
		device = device,
		devices = devices,
		checkout = checkout,
		branch = branch,
		branches = where.branches,
		branches_empty = where.branches_empty,
		branch_fixed = branch_fixed,
		on_new_project = function()
			local add: any = boundary.load("@app/screens/shell/add_project")
			if add then
				add.open()
			end
		end,
		on_send = function(text: string)
			if editing:peek() then
				edits.finish("commit")
				return
			end
			local command = if completions then completions.command_of(draft:peek()) else nil
			if command then
				ui.batch(function()
					draft:set("")
					atoms:set({})
				end)
				run_command(command)
				return
			end
			local said_quotes = quotes:peek()
			local said_atoms = ComposerAtoms.live(atoms)
			local encoded = ComposerAtoms.encode(text, said_atoms)
			local words = string.match(Quote.expand(encoded, Quote.kept(encoded, said_quotes)), "^%s*(.-)%s*$") or ""
			if words == "" and #carried:peek() == 0 then
				return
			end
			local is_unsent = lanes.unsent:peek()[chat] ~= nil
			if is_unsent and where.blocked:peek() then
				notice:set({ tone = "danger", text = where.blocked:peek(), dismissable = true })
				return
			end
			ui.batch(function()
				draft:set("")
				atoms:set({})
				quotes:set({})
			end)
			notice:set(nil)
			local chips = Shared.take_cargo_of(chat)
			local pack = Carried.pack(chips, words, words)
			local typed = Carried.settle(Invocations.encode(pack.typed), chips)
			local prompt = Carried.text(typed, pack)
			local queued = not is_unsent and running:peek()
			local req: { [string]: any } = picks()
			req.attachments = pack.attachments
			req.appshots = Appshots.of_cargo(chips)
			local function failed(err: any)
				ui.batch(function()
					ComposerAtoms.apply(draft, atoms, text, said_atoms)
					quotes:set(said_quotes)
				end)
				Shared.restore_cargo_of(chat, chips)
				local why = if type(err) == "table" and err.message then tostring(err.message) elseif type(err) == "string" then err else nil
				notice:set({
					tone = "danger",
					text = if why == "too_large"
						then locale.s("chat.lane_tab.file_too_large")
						elseif is_unsent and why then why
						else locale.s("chat.lane_tab.didnt_send"),
					dismissable = true,
				})
			end
			if queued then
				req.session, req.text = chat, prompt
				store.send(req :: any):after(function() end, failed)
				return
			end
			local mid = store.new_id()
			req.message_id = mid
			local catalog = store.catalog:peek()
			local from_h = T.session_harness(catalog, session:peek())
			local to_h = req.harness or (if type(req.model) == "string" then string.match(req.model, "^([^/]+)/") else nil)
			local sw = if not is_unsent then T.switch_row(catalog, from_h, to_h, mid) else nil
			local sent: any = nil
			T.send(function()
				local here = view.messages:index_of("id", mid) ~= nil
				if not here then
					if sw and view.messages:len() > 0 then
						local tail = view.messages:at(view.messages:len())
						if (not tail or tail.role ~= "switch") and view.messages:index_of("id", sw.id) == nil then
							view.messages:push(sw)
						end
					end
					view.messages:push { id = mid, role = "user", text = typed, attachments = Carried.shown(pack), waiting = "sending" }
				end
			end, mid, name)
			if is_unsent then
				sent = lanes.send_first(chat, prompt, req, place())
			else
				req.session, req.text = chat, prompt
				sent = store.send(req :: any)
			end
			sent:after(function() end, failed)
		end,
		on_stop = function()
			store.interrupt(chat)
		end,
		mention_enabled = if split and focused
			then function(_trigger: string): boolean
				return not focused()
			end
			elseif completions then completions.enabled
			else nil,
		question = asks.question,
		chosen = asks.chosen,
		on_pick = asks.on_pick,
		on_answer = asks.on_answer,
		on_close_question = asks.on_close_question,
		on_back = asks.on_back,
		approval = asks.approval,
		can_always = asks.can_always,
		on_approve = asks.on_approve,
		on_deny = asks.on_deny,
		queue = asks.queue,
		can_steer = function(): boolean
			local s = session:get()
			return running:get() and s ~= nil and s.steers == true
		end,
		turn_running = function(): boolean
			return running:get()
		end,
		on_queue_send = asks.on_queue_send,
		on_queue_edit = if split then nil else edits.on_queue_edit,
		on_queue_save = if split then nil else edits.on_queue_save,
		on_queue_cancel = if split then nil else edits.on_queue_cancel,
		on_queue_remove = asks.on_queue_remove,
		on_queue_reorder = asks.on_queue_reorder,
		todos = asks.todos,
		tasks = asks.tasks,
		on_stop_task = function(task: string)
			store.stop_task(chat, task):after(function() end, function()
				notice:set({ tone = "danger", text = locale.s("chat.composer.couldnt_stop_task"), dismissable = true })
			end)
		end,
		tray = tray,
	}
end

local function forking(chat: string): Node
	return ui.presence(function(): string?
		local f = lanes.forks:get()[chat]
		return if f then f.state else nil
	end, function(state: string): Node
		if state == "failed" then
			return ds.EmptyState {
				icon = "git-branch",
				size = "sm",
				fill = true,
				title = ui.t("chat.lane_tab.couldnt_fork") :: any,
				body = function(): string
					local f = lanes.forks:get()[chat]
					return if f and f.error then f.error else ""
				end,
				action = {
					label = ui.t("chat.lane_tab.retry") :: any,
					on_click = function()
						lanes.retry_fork(chat)
					end,
				},
			}
		end
		return ds.EmptyState { icon = "git-branch", size = "sm", fill = true, title = ui.t("chat.lane_tab.forking") :: any }
	end, { grow = 1, w_full = true })
end

function M.dock_height(slot: string): State<number>
	return ui.state(`chat_lane_dock_h_{slot}`, Dock.REST)
end

M.Tab = ui.component(function(props: { tab: any }): Node
	local tab = props.tab
	local slot, chat = tab.id, tab.chat
	local data = tab.data or {}
	local view = lanes.view(slot)
	local kind = ui.computed(function(): string
		local f = lanes.forks:get()[chat]
		if f then
			return "fork"
		end
		return if lanes.unsent:get()[chat] then "unsent" else "chat"
	end)
	local focus = ui.use_state(0)
	local open_model = ui.use_state(0)
	local find = Find.bind(`chat.lane.{slot}.find`, view.messages, function(): boolean
		return true
	end, `lane-find-{slot}`)
	finders[slot], pickers[slot] = find, open_model
	focusers[slot] = if tab.kind == "side_chat" and data.split ~= true then focus else nil
	ui.on_cleanup(function()
		if finders[slot] == find then
			finders[slot], pickers[slot], focusers[slot] = nil, nil, nil
		end
	end)
	local lane_draft = ui.state(`chat_lane_draft_{chat}`, "")
	local lane_atoms = ui.state(`chat_lane_atoms_{chat}`, {} :: { ComposerAtoms.AtomEntry })
	local zone, carrying, carrying_session = nil :: any, nil :: any, nil :: any
	if tab.kind == "side_chat" and data.split ~= true then
		zone, carrying, carrying_session = Shared.own_drop_zone(`lane.{slot}`, chat, function()
			focus:add(1)
		end, { text = lane_draft, atoms = lane_atoms })
	end
	local split = data.split == true
	ui.effect(function()
		if kind:get() == "chat" and not split then
			lanes.watch(slot, chat, data.frozen == true, data.parent)
		end
	end)
	local offset = ui.state(if split then `chat_split_offset_{chat}` else `chat_lane_offset_{slot}`, T.PAST_END)
	local anchor = ui.state(if split then `chat_split_anchor_{chat}` else `chat_lane_anchor_{slot}`, nil :: any)
	local function focused_now(): boolean
		local f = data.focused
		return f ~= nil and f() == true
	end
	local loaded = ui.computed(function(): boolean
		local s = view.session:get()
		return s ~= nil and s.id == chat and s.state ~= "loading"
	end)
	local messages: any = view.messages
	local reply: any = view.draft
	local function place_of(): any
		if Shared.shown:peek() == chat then
			return Shared.anchor:peek()
		end
		return Shared.places:peek()[chat]
	end
	local settled = false
	if split then
		ui.effect(function()
			local a = anchor:get()
			if not settled then
				return
			end
			local now = Shared.places:peek()
			if not same(now[chat], a) then
				local c = table.clone(now)
				c[chat] = a
				Shared.places:set(c)
			end
			if Shared.shown:peek() == chat and not same(Shared.anchor:peek(), a) then
				Shared.anchor:set(a)
			end
		end)
	end
	local ever = false
	local showable = ui.computed(function(): boolean
		if ever then
			return true
		end
		ever = messages:len() > 0 or loaded:get()
		return ever
	end)
	local dock_h = M.dock_height(slot)
	local dock_target = ui.state(`chat_lane_dock_target_{slot}`, Dock.REST)
	local room = Dock.room(function(): number
		return if split and focused_now() then Shared.dock_h:get() else dock_h:get()
	end, function(): number
		return if split and focused_now() then Shared.dock_target:get() else dock_target:get()
	end)
	local function lane_session(): any
		local s = view.session:get()
		return if s and s.state ~= "missing" then s else nil
	end
	local pictures = ReplyImages.for_session(lane_session)
	local sent_pictures = ReplyImages.for_attachments(function(): any
		local s = lane_session()
		if s then
			return { id = s.id, device = s.device, cwd = s.cwd, here = sessions.here:get() }
		end
		local parent = data.parent
		local open = store.session:get()
		if not parent or not open or open.id ~= parent or open.state == "missing" then
			return nil
		end
		return { id = open.id, device = open.device, cwd = open.cwd, here = sessions.here:get() }
	end)
	local function home_session(): string?
		if split then
			return chat
		end
		local s = route.session:peek()
		return if s then s.id else nil
	end
	local function open_link(target: string)
		local other = string.match(target, "^zeron%-chat:([%w%-_]+)$")
		if other then
			route.open_session(other)
			return
		end
		local s = view.session:peek()
		local r = FileLinks.resolve(target, if s then s.cwd else nil)
		local panel: any = boundary.load("@app/screens/panel")
		local home = home_session()
		if split and r and not r.outside then
			route.open_session(chat)
		end
		if r and not r.outside and panel and panel.open_file and home then
			(panel.open_file :: any)(home, r.path, route.project:peek(), { line = r.line, column = r.column, end_line = r.end_line })
		end
	end
	local draft = ui.state(`chat_lane_draft_{chat}`, "")
	local quotes = ui.state(`chat_lane_quotes_{chat}`, {} :: { [string]: string })
	local function quote(q: any)
		if split then
			route.open_session(chat)
			ui.after(0, function()
				Shared.mention(q)
			end)
			return
		end
		local line = Quote.line(q)
		local now = table.clone(quotes:peek())
		now[line] = q.text
		ui.batch(function()
			quotes:set(now)
			draft:set(Quote.add(draft:peek(), line))
		end)
		focus:add(1)
	end
	local function attach_quote(q: any)
		if split then
			route.open_session(chat)
			ui.after(0, function()
				Shared.attach_quote(q)
			end)
			return
		end
		Shared.attach_quote(q, chat)
		focus:add(1)
	end
	local function make_transcript(): Node
		return T.Transcript {
		name = `lane.{slot}`,
		measure = function(): number
			return prefs.conversation_width:get() + (if split then 24 else 0)
		end,
		side = if split then 20 else nil,
		fade_lead = if split then 12 else nil,
		messages = if tab.kind == "subagent" then messages else piHistory.bind(messages, view.session, function() return chat end),
		draft = reply,
		offset = offset,
		keep = anchor,
		foot = if tab.kind == "subagent" then nil else room.foot,
		foot_target = if tab.kind == "subagent" then nil else room.foot_target,
		beside = if tab.kind == "subagent"
			then nil
			else function(): number?
				return Shared.pill_width_of("waiting", if split and focused_now() then "window" else `lane.{slot}`):get()
			end,
		on_jump_width = Shared.pill_teller("jump", `lane.{slot}`),
		compact = function(): boolean
			return prefs.compact_transcript:get()
		end,
		on_mention = quote,
		on_attach = attach_quote,
		find = if split then nil else find.marks(),
		turn_state = if tab.kind == "subagent" then nil else TurnGlue.of(function(): any
			return view.session:get()
		end),
		on_retry = function(message: string)
			store.retry(chat, message)
		end,
		on_jump = if split
			then function()
				ui.after(0, function()
					Shared.focus:add(1)
				end)
			end
			else nil,
		pictures = pictures,
		sent_pictures = sent_pictures,
		on_open_subagent = function(sub: any)
			local home = home_session()
			if home then
				lanes.open_subagent(home, sub)
			end
		end,
		open_link = open_link,
		chat_of = Shared.chat_of,
		open_sender = function(chat: string, title: string)
			local home = home_session()
			if chat == home then
				open_link(`zeron-chat:{chat}`)
			elseif home then
				lanes.open(home, { kind = "side_chat", id = chat, title = title })
			end
		end,
		link_menu = LinkMenu(open_link, function(): any
			return view.session:peek()
		end),
		link_chip = LinkChips(function(): any
			return view.session:peek()
		end),
		was_at_end = if split then anchor:peek() == nil else nil,
	}
	end
	local transcript = if split
		then ui.presence(function(): string
			return if showable:get() then "shown" else "waiting"
		end, function(k: string): Node
			if k == "waiting" then
				return ui.div {}
			end
			ui.batch(function()
				offset:set(T.PAST_END)
				anchor:set(place_of())
			end)
			settled = false
			ui.after(400, function()
				settled = true
			end)
			return make_transcript()
		end, { w_full = true, grow = 1, min_h = 0 })
		else make_transcript()
	if tab.kind == "subagent" then
		return ui.column { id = `lane-{slot}`, class = "lane-tab subagent-tab", provide = { session = chat }, grow = 1, w_full = true, min_h = 0, relative = true, transcript, find.Bar() }
	end
	return ui.column {
		id = `lane-{slot}`,
		class = "lane-tab side-chat-tab",
		provide = { session = chat },
		grow = 1,
		w_full = true,
		min_h = 0,
		ui.presence(function(): string
			return if kind:get() == "fork" then "fork" else "chat"
		end, function(k: string): Node
			if k == "fork" then
				return forking(chat)
			end
			local body: { [any]: any } = {
				grow = 1,
				w_full = true,
				min_h = 0,
				relative = true,
				ui.column {
					w_full = true,
					h_full = true,
					min_h = 0,
					pb = Dock.page_pad(),
					ui.column { w_full = true, grow = 1, min_h = 0, relative = true, transcript, if split then nil else find.Bar() },
				},
				ui.div {
					absolute = true,
					left = 0,
					right = 0,
					top = 0,
					bottom = 0,
					pointer_events = "none",
					opacity = function(): number
						return if split and focused_now() then 0 else 1
					end,
					hidden = function(): boolean
						return split and focused_now()
					end,
					Dock.Dock { height = dock_h, composer = composer(chat, view, `lane.{slot}`, focus, open_model, data.split == true, if split then focused_now else nil, lane_draft, lane_atoms, dock_target), id = `lane-composer-{slot}` },
				},
			}
			if zone then
				for k, v in zone do
					body[k] = v
				end
				table.insert(body, DropOverlay { shown = carrying, id = `lane-drop-{slot}` })
				table.insert(body, DropOverlay { shown = carrying_session, id = `lane-drop-mention-{slot}`, label = ui.t("chat.composer.drop_to_mention") :: any })
				body.on_key = function(e: any): boolean
					if e.key == "Escape" and not e.shift and not e.cmd and not e.alt then
						local s = view.session:peek()
						return store.escape_chat(chat, s ~= nil and s.running == true)
					end
					return false
				end
			end
			return ui.column(body :: any)
		end, { grow = 1, w_full = true, min_h = 0 }),
	}
end)

return M
