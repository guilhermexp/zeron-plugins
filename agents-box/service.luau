local zeron = require("./zeron")("agents-box")

-- The backend is bundled with this plugin, independent of a project checkout.
local bootstrap = [[import os, runpy, sys
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
plugin = root / "plugins" / "agents-box"
sys.path.insert(0, str(plugin))
runpy.run_path(str(plugin / "box.py"), run_name="__main__")
]]

local function invoke(operation, args, parent)
	local request = { operation = operation, args = args, parent = parent }
	local result = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode(request),
		timeout = 25,
	}):await()
	local ok, value = pcall(zeron.json.decode, result.stdout or "")
	if not ok then
		error("The box backend did not return JSON; inspect plugin_status", 0)
	end
	if result.status ~= 0 then
		error(value.error or "The box backend failed", 0)
	end
	return value
end

local function chat_of(args)
	if type(args.chat) ~= "string" or args.chat == "" then
		error("A parent chat id is required", 0)
	end
	return args.chat
end

-- Read-only snapshot for the native task list and interactive terminal sessions.
zeron.serve("list_sessions", function()
	return invoke("list_sessions", {}, nil)
end, { safe = true })

-- A box session's row clicked: the window opens its Box tab from the answer.
zeron.serve("open_session", function(args)
	return invoke("open_session", { session = args.session }, chat_of(args))
end)

zeron.serve("sync_links", function(args)
	return invoke("sync_links", { rows=args.rows }, nil)
end)

zeron.serve("open_activity", function(args)
	return invoke("open_activity", { ref=args.ref }, chat_of(args))
end)

zeron.serve("read_todos", function(args)
	return invoke("read_todos", { chats = args.chats or {} }, nil)
end, { safe = true })
