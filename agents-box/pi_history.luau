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
