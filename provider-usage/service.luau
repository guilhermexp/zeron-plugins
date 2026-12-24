--!strict
local zeron = require("./zeron")("provider-usage")

-- Runs the bundled read-only collector for providers Zeron's native usage API
-- does not populate locally yet (Antigravity and OpenCode Go) plus disabled
-- harness preferences from ~/.zeron/harness-prefs.json.

local CACHE_TTL_SEC = 60

local cached_result: any = nil
local cached_at = 0

local bootstrap = [[import os, runpy
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
runpy.run_path(str(root / "plugins" / "provider-usage" / "extra_usage.py"), run_name="__main__")
]]

local function collect(force: boolean): any
	local result = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode({ force = force }),
		timeout = 25,
	}):await()
	local ok, value = pcall(zeron.json.decode, result.stdout or "")
	if not ok or type(value) ~= "table" then
		error("extra_usage collector did not return JSON", 0)
	end
	if result.status ~= 0 then
		error(value.error or "extra_usage collector failed", 0)
	end
	return value
end

zeron.serve("extra_usage", function(args: any)
	local force = type(args) == "table" and args.force == true
	local now = os.time()
	if not force and cached_result ~= nil and (now - cached_at) < CACHE_TTL_SEC then
		return cached_result
	end
	local value = collect(force)
	cached_result = value
	cached_at = os.time()
	return value
end, { safe = true })
