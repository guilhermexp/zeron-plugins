--!strict
local zeron = require("./zeron")("session-recap")

-- Session Recap service: inspects Zeron chats via MCP (get_chat) and
-- generates concise recaps via the chat's active provider CLI (or fallback).

local INSPECT_CACHE_TTL_SEC = 5
local inspect_cache: { [string]: { at: number, data: any } } = {}

local bootstrap = [[import os, runpy
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
runpy.run_path(str(root / "plugins" / "session-recap" / "recap.py"), run_name="__main__")
]]

local function run_backend(payload: { [string]: any }, timeout_sec: number): any
	local result = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode(payload),
		timeout = timeout_sec,
	}):await()
	local ok, value = pcall(zeron.json.decode, result.stdout or "")
	if not ok or type(value) ~= "table" then
		error("session-recap backend did not return JSON", 0)
	end
	if result.status ~= 0 then
		error(value.error or "session-recap backend failed", 0)
	end
	return value
end

zeron.serve("inspect", function(args: any)
	local chat = if type(args) == "table" then args.chat else nil
	if type(chat) ~= "string" then
		error("chat id required", 0)
	end
	local force = type(args) == "table" and args.force == true
	local now = os.time()
	local hit = inspect_cache[chat]
	if not force and hit ~= nil and (now - hit.at) < INSPECT_CACHE_TTL_SEC then
		return hit.data
	end
	local value = run_backend({ op = "inspect", chat = chat }, 25)
	if value.status == "ok" then
		inspect_cache[chat] = { at = os.time(), data = value }
	end
	return value
end, { safe = true })

zeron.serve("generate", function(args: any)
	if type(args) ~= "table" or type(args.chat) ~= "string" then
		error("chat id required", 0)
	end
	local value = run_backend({
		op = "generate",
		chat = args.chat,
		provider_mode = args.provider_mode or "auto",
		allow_fallback = args.allow_fallback ~= false,
		force = args.force == true,
	}, 115)
	if value.status == "ok" then
		inspect_cache[args.chat] = nil
	end
	return value
end, { safe = true })
