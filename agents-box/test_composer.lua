-- Exercise the actual two adapters with the minimal native binding contract.
table.clone = function(t)
    local copy = {}
    for k,v in pairs(t) do copy[k] = v end
    return copy
end
local native = { { id = "chat:codex", kind = "agent", stops = true }, { id = "done", ended = "done" } }
local row = {id = "agentsbox:ci/1", origin = "side", name = "repo", detail = "image", since = 200}
local batch = {at = os.time(), chats = {side = {row, row}}}
ui = {
    shared = function() return {get = function() return {live_tasks = batch} end} end,
    computed = function(f) return {get = f} end,
}
local ask = {}
local binding = {tasks = {get = function() return native end}, ask = ask}
package.loaded["@app-original/screens/chat/asks"] = {bind = function() return binding end}
package.loaded["@app-original/screens/chat/lanes"] = {
    tasks = function(id) assert(id == "host"); return {} end
}
local lanes = dofile("chat_lanes.luau")
package.loaded["@app/screens/chat/lanes"] = lanes
local asks = dofile("chat_asks.luau")
local function bind(name, id)
    return asks.bind({name = name, id = function() return id end})
end
local side = bind("lane.2", "side")
assert(#lanes.tasks("host") == 0)
assert(bind(function() return "lane.2" end, "host") == binding)
assert(#bind("lane.1", "sibling").tasks:get() == 2)
local tasks = side.tasks:get()
assert(#tasks == 3 and tasks[1] == native[1] and tasks[3] == native[2])
local function background(t, id)
    assert(t.id == id and t.kind == "process" and t.stops == false)
    -- Zeron 0.3.33 counts falsy ended as running, but only nil exposes Stop.
    assert(not t.ended and t.ended ~= nil)
end
background(tasks[2], row.id)
assert(#native == 2 and side.ask == ask)
batch.at = os.time() - 61
assert(#side.tasks:get() == 2)
batch.at, batch.chats.side = os.time(), {}
assert(#side.tasks:get() == 2)
local opened
local stash = {live_tasks=batch}
ui.shared = function() return {
    get = function() return stash end, peek = function() return stash end,
    set = function(_, v) stash=v; opened=v.open_activity end,
} end
ui.effect = function(f) f() end
ui.after = function(_,f) f() end
local chats = {devices={{name="agents-us/Box-Dev", id="box", online=true}},
    chats={{id="host", device="mac", status="idle"}},
    children={host={{id="side", device="mac", status="idle"},
                    {id="worker",device="box",status="input",child_kind="subagent"}}}}
package.loaded["@account/sessions"] = {
    now = {get=function() return chats end},
    link=function(id) return {after=function(_,cb) cb("zeron://open/chat/"..id.."?workspace=0123456789abcdef") end} end
}
batch.chats.side={row}
local lanes2=dofile("chat_lanes.luau")
lanes2.open_task("side",row.id)
assert(opened and opened.chat=="side" and opened.ref=="ci/1")
assert(stash.bridge and #stash.bridge.rows==2)
for _,r in ipairs(stash.bridge.rows) do
    assert(r.chat=="side" or (r.chat=="worker" and r.state=="input"))
end

-- A local monitor belongs to Background. No remote bridge, file or fake stop.
local folder = "a1234567-1111-4111-8222-333333333333-123"
local task = { id="agentsbox:pi/"..folder.."/b012abcde", origin="side",
    name="Aguardar liberação da Box", detail="Pi", since=300 }
local file
package.loaded["@app/screens/panel"]={open_file=function(chat,path)
    assert(chat=="side")
    file=path
end}
batch.chats.side = {task,task}
local localLanes=dofile("chat_lanes.luau")
assert(#stash.bridge.rows==1 and stash.bridge.rows[1].chat=="worker")
local active = localLanes.with_box_tasks("side",native)
assert(#active==3 and active[1]==native[1] and active[1].stops and active[1].kind=="agent")
background(active[2],task.id)
background(side.tasks:get()[2],task.id)
assert(active[2].name == task.name and active[2].detail=="Pi" and active[2].since==300)
assert(#localLanes.tasks("host")==0)
local before=opened
localLanes.open_task("side",task.id)
assert(file==nil and opened==before)
batch.chats.side={}
assert(#side.tasks:get()==2 and side.tasks:get()[1]==native[1])
task.origin="host"
batch.chats.host={task, {id="agentsbox:session/work", origin="host", interactive=true, waiting=true}}
local main=localLanes.tasks("host")
assert(#main==2 and main[2].kind=="agent" and main[2].state=="waiting")
background(main[1],task.id)
assert(#side.tasks:get()==2)

-- Keep the user's own background process, its stop action and its position.
local process={id="native", kind="process", stops=true}
local mixed=localLanes.with_box_tasks("host",{process,native[2]})
assert(#mixed==4 and mixed[1]==process and mixed[1].ended==nil and mixed[1].stops)
background(mixed[2],task.id)
assert(mixed[4]==native[2])

-- The Pi workflow contributes one task per running child, never one for the
-- workflow, an approval, or the host that happens to contain the sidechat.
local function piAgent(id, chat)
    return {id="agentsbox:pi-subagent/"..id, origin=chat, name="researcher "..id,
        detail="Pi", since=os.time()-30}
end
local first, second, third = piAgent("1","side"), piAgent("2","side"), piAgent("3","side")
batch.chats={side={first,second,third,third}}
local piLanes=dofile("chat_lanes.luau")
local function assertAgents(rows, count)
    assert(#rows == count + 2)
    assert(rows[1]==native[1] and rows[#rows]==native[2])
    for i=2,#rows-1 do
        local child = rows[i]
        assert(child.kind=="agent" and child.detail=="Pi" and child.since)
        assert(child.stops==false and child.ended==nil and child.state==nil)
    end
end
assertAgents(side.tasks:get(),3)
assert(#piLanes.tasks("host")==0 and #bind("lane.2","other").tasks:get()==2)
assert(#stash.bridge.rows==1 and stash.bridge.rows[1].chat=="worker")
for n=2,0,-1 do
    batch.chats.side= n==2 and {first,third} or n==1 and {third} or {}
    assertAgents(side.tasks:get(),n)
end
local notice
package.loaded["@ds"]={toast={show=function(info) notice=info.title end}}
package.loaded["@ds/status"]={elapsed=function(sec) return tostring(sec).."s" end}
local direct = piAgent("4","host")
batch.chats.host={direct,task}
local atHost=piLanes.tasks("host")
assert(#atHost==2 and atHost[1].kind=="agent" and atHost[1].name=="researcher 4")
background(atHost[2],task.id)
piLanes.open_task("host",direct.id)
assert(notice and notice:find("researcher 4",1,true) and not notice:find("agentsbox:",1,true))
assert(opened==before and file==nil)
batch.chats.host={first}
assert(#piLanes.tasks("host")==0)
batch.chats.host={direct}
batch.at=os.time()-61
assert(#piLanes.tasks("host")==0)

-- Main composer passes id via session_id:peek() (untracked) and session via
-- open() (tracked). Track dependencies explicitly to catch stale todo pills
-- when leaving a Pi/OMP session whose native todos stayed empty ({}).
do
    local active_obs = nil
    local function signal(initial)
        local value, subs = initial, {}
        return {
            get = function()
                if active_obs then subs[active_obs] = true end
                return value
            end,
            peek = function() return value end,
            set = function(_, next_val)
                if next_val == value then return end
                value = next_val
                local list = {}
                for obs in pairs(subs) do list[#list + 1] = obs end
                for _, obs in ipairs(list) do obs() end
            end,
        }
    end
    local function computed(fn)
        local cached, dirty = nil, true
        local subs = {}
        local function notify()
            if dirty then return end
            dirty = true
            local list = {}
            for obs in pairs(subs) do list[#list + 1] = obs end
            for _, obs in ipairs(list) do obs() end
        end
        return {
            get = function()
                if active_obs then subs[active_obs] = true end
                if dirty then
                    local prev = active_obs
                    active_obs = notify
                    cached = fn()
                    active_obs = prev
                    dirty = false
                end
                return cached
            end,
        }
    end
    local function effect(fn)
        local function run()
            local prev = active_obs
            active_obs = run
            fn()
            active_obs = prev
        end
        run()
    end

    local todo_store = signal({
        pi_todos = {
            chats = {
                a = { override = true, items = { { id = "1", text = "one", state = "done" }, { id = "2", text = "two", state = "done" } } },
                b = { override = true, items = { { id = "3", text = "three", state = "doing" } } },
            },
        },
    })
    local route_id = signal("a")
    local loaded = signal({ id = "a", state = "ready" })
    local empty_native = {}
    local native_todos = { get = function() return empty_native end }
    local cleanups = {}
    ui = {
        shared = function() return todo_store end,
        computed = computed,
        effect = effect,
        on_cleanup = function(fn) cleanups[#cleanups + 1] = fn end,
    }
    package.loaded["@app-original/screens/chat/asks"] = {
        bind = function() return { todos = native_todos } end,
    }
    local todo_asks = dofile("chat_asks.luau")
    local bound = todo_asks.bind({
        id = function() return route_id:peek() end,
        session = function()
            local s = loaded:get()
            local id = route_id:get()
            if s and id and s.id == id and s.state == "ready" then return s end
            return nil
        end,
    })
    assert(#bound.todos:get() == 2)
    assert(next(todo_store:peek().todo_chats) ~= nil)

    -- Leave session A for Home while native todos remain the exact same {} table.
    route_id:set(nil)
    assert(#bound.todos:get() == 0)
    assert(next(todo_store:peek().todo_chats) == nil)

    -- Switch to session B: while loading (loaded still points to A), show nothing; once ready, show B.
    route_id:set("b")
    assert(#bound.todos:get() == 0)
    loaded:set({ id = "b", state = "ready" })
    assert(#bound.todos:get() == 1 and bound.todos:get()[1].id == "3")
    local found_b = false
    for _, cid in pairs(todo_store:peek().todo_chats) do if cid == "b" then found_b = true end end
    assert(found_b)

    for _, fn in ipairs(cleanups) do fn() end
    assert(next(todo_store:peek().todo_chats) == nil)
end
