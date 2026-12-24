-- Copy-on-write projection, exercised without the Zeron client or its store.
table.clone = table.clone or function(t)
    local res = {}
    for k,v in pairs(t) do res[k] = v end
    return res
end
local H = dofile("pi_history.luau")
local function tool(id, name)
    return {id=id, kind="exec", verb="Used", target=name, call="args"}
end
local function msg(tools, live)
    return {id="m",role="assistant",streaming=live,blocks={
        {id="g:a",kind="tools",live=live,summary="Called tools",tools=tools}
    }}
end
local cmd={id="cmd",kind="exec",verb="Ran",target="pwd",output="/",exit_code=0,copy_command="pwd"}
local thought={id="t",kind="thought",target="note"}
local codemode=tool("call_code|ctc_example","codemode")
local child=table.clone(cmd)
child.id=codemode.id.."/1"
child.failed=true
child.output_ref="ref"
local bg=tool("bg","bg_run")
local sub=tool("sub","subagent")
local read={id="read",kind="read",verb="Read",target="test",diff_ref="d"}
local todo=tool("todo","todo")
local poll=tool("status","subagent")
local unk=tool("extra","something_else")
local native={id="agent",kind="agent",target="Native",subagent={ref="n"}}
local data={
    {chat="side",id="cmd",kind="exec",finished=true},
    {chat="side",id="sub",kind="subagent",active=true,count=2,label="scout",finished=true},
    {chat="side",id="bg",kind="bg_run",label="Build",active=true,finished=true},
    {chat="side",id="todo",kind="todo",label="update",finished=true},
    {chat="side",id="status",kind="subagent_status",finished=true},
    {chat="side",id=codemode.id,kind="codemode",finished=true},
    {chat="side",id=child.id,kind="exec",failed=true,finished=true},
}
local function project(m, override, who, age, session)
    local batch = {at=1000,chats=H.index(override or data)}
    return H.project(m, session or {id="side",harness="pi"}, who or "side",batch,1000+(age or 0))
end
local m=msg({thought,cmd,read,sub,bg,todo,poll,codemode,child,unk,native},false)
local source={{role="user",text="test"},m}
assert(project(source,nil,"host")==source)
assert(project(source,nil,"side",0,{id="side",harness="codex"})==source)
local function flattened(list)
    local rows,running,order={},{},{}
    for _,b in ipairs(list) do
        if b.live then running[b.tools[#b.tools].id]=true end
        for _,t in ipairs(b.tools or {}) do
            assert(not rows[t.id],t.id)
            rows[t.id]=t
            table.insert(order,t.id)
        end
    end
    return rows,running,order
end
local a=project(source)
assert(a[1]==source[1] and a[2]~=m and not a[2].streaming)
local rows,running,order=flattened(a[2].blocks)
assert(#order==11 and order[4]=="sub" and order[9]==child.id)
assert(rows.sub.kind=="agent" and rows.sub.target:find("scout",1,true))
assert(not rows.sub.subagent and rows.sub.call=="args" and rows.bg.target=="Build")
assert(running.sub and running.bg and not running.cmd and not running.status)
assert(rows.todo.kind=="todo" and rows.status.kind~="agent")
assert(rows[codemode.id].target~="codemode" and not rows[codemode.id].failed)
assert(rows[child.id].failed and rows[child.id].output_ref=="ref")
assert(rows.read==read and rows.agent==native and rows.extra==unk)
assert(rows.cmd.exit_code==0 and rows.cmd.copy_command=="pwd" and rows.cmd.output=="/")
assert(not m.blocks[1].live and m.blocks[1].summary=="Called tools" and sub.verb=="Used")
local _,expired=flattened(project(source,nil,nil,61)[2].blocks)
assert(not next(expired))
local _,ended=flattened(project(source,{{chat="side",id="sub",kind="subagent",finished=true}})[2].blocks)
assert(not next(ended))
local _,foreign=flattened(project(source,{{chat="host",id="sub",kind="subagent",active=true}})[2].blocks)
assert(not next(foreign))
local _,ambiguous=flattened(project(source,{data[2],data[2]})[2].blocks)
assert(not next(ambiguous))
local other = msg({thought,unk},false)
assert(project({other})[1] == other, "unmatched settled tools must keep their native group")
assert(project(source,{data[2],data[2]}) == source, "ambiguous IDs must not change finished messages")
local commands=msg({thought,cmd,read},true)
local shown=project({commands})[1]
assert(#shown.blocks==2 and shown.blocks[1].tools[1]==thought)
assert(shown.blocks[2].live and shown.blocks[2].tools[1].target=="pwd")
local notlast=project({msg({cmd},true)})[1]
assert(not notlast.blocks[1].live and notlast.streaming)
local failed=project({msg({todo},true)},{{chat="side",id="todo",kind="todo",failed=true,finished=true}})[1]
assert(failed.blocks[1].tools[1].failed and not failed.blocks[1].live)
local compact=msg({sub},false)
compact.compact={{id="work",kind="work",tools={sub},blocks=compact.blocks,live=false}}
local c=project({compact})[1]
assert(c.compact[1].blocks[1].live and c.compact[1].live and not compact.compact[1].live)
local plain=msg({unk},false)
assert(project({plain})[1]==plain)
-- Same Pi reply while the 81st call is running. The first 80 groups are
-- finished but should still be visible, even before the collector refreshes.
local function longReply()
    local turn={id="long",role="assistant",streaming=true,blocks={}}
    for i=1,81 do
        local t=table.clone(i%2==0 and thought or cmd)
        t.id="call"..i
        turn.blocks[i]={kind="tools",id="group"..i,tools={t},live=i==81}
    end
    local history={other,turn}
    local view=project(history,{})
    assert(view[2].pi_streaming==true,"streaming Pi reply needs its own disclosure default")
    assert(view[1]==other and not other.pi_streaming and not turn.pi_streaming)
    assert(view[2].blocks==turn.blocks, "expansion alone must not rewrite blocks")
    local _,spinning=flattened(view[2].blocks)
    assert(spinning.call81 and next(spinning,"call81")==nil and next(spinning)=="call81")
    assert(project(history,nil,"host")==history)
    assert(project(history,nil,"side",0,{id="side",harness="codex"})==history)
    assert(project(history,nil,nil,61)[2].pi_streaming,"collector expiry is independent")
    turn.streaming=false
    turn.blocks[81].live=false
    assert(project(history,{})==history and not turn.pi_streaming,"return to normal after the turn")
end
longReply()
-- Zeron keys a manual toggle by message and group ID. A receipt, a later
-- command or an activity split must not change the first group's key.
local before=msg({cmd},true)
local key=project({before},{})[1].blocks[1].id
local after=project({before})[1]
assert(after.blocks[1].id==key and not after.blocks[1].live, "receipt changed group key")
local split=project({msg({cmd,sub,bg},true)})[1]
assert(split.blocks[1].id==key and #split.blocks==3)
assert(split.blocks[2].id~=key and split.blocks[3].id~=split.blocks[2].id)
assert(split.blocks[2].live and split.blocks[3].live)
local done=project({msg({cmd,sub,bg},false)})[1]
assert(not done.pi_streaming and done.blocks[2].live and done.blocks[3].live)
assert(done.blocks[2].id==split.blocks[2].id and done.blocks[3].id==split.blocks[3].id)
compact.streaming=true
local openCompact=project({compact})[1]
assert(openCompact.pi_streaming and openCompact.compact[1].blocks[1].live)
local legacy={role="assistant",id="old",streaming=true,tools={read}}
assert(project({legacy},{})[1].pi_streaming and not legacy.pi_streaming)
print("Pi history: OK")
local current={id="side",harness="pi"}
local stored={pi_stream={at=os.time(),chats=H.index(data)}}
local native={get=function() return source end, push=function() error("write") end}
local session={get=function() return current end}
local clock
ui={
  shared=function(name) assert(name=="plugin.agents-box.store");return {get=function() return stored end} end,
  computed=function(fn) return {get=fn} end,
  use_state=function(v) return {get=function() return v end, set=function(_,value) v=value end} end,
  effect=function(fn) fn() end,
  every=function(_,cb) clock=cb; return function() end end,
  on_cleanup=function() end,
  call_sync=function(name,id) assert(name=="chat.reply_blocks" and id=="lazy");return m.blocks end
}
local bound=H.bind(native,session,function() return "side" end)
assert(bound:get()[2]~=m and source[2]==m)
current.harness="codex"
assert(bound:get()==source)
current.harness="pi"
source[3]={role="assistant",id="lazy",runs={{key="a",sum="s"}}}
local lazy=bound:get()[3]
assert(lazy.blocks and not lazy.runs and source[3].runs)
ui.call_sync=function() error("missing data") end
local old = source[3]
for i=4,9 do source[i]={role="user",id=i} end
bound:get()
for i=9,4,-1 do source[i]=nil end
assert(bound:get()[3]==old,"out-of-window runs must be evicted")
source[3].runs={{key="b",sum="new"}}
assert(bound:get()[3]==source[3])
print("Pi history bindings: OK")
