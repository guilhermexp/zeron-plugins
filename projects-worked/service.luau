local zeron = require("./zeron")("projects-worked")

-- The backend is bundled with this plugin, independent of any project checkout.
local bootstrap = [[import os, runpy
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
runpy.run_path(str(root / "plugins" / "projects-worked" / "projects.py"), run_name="__main__")
]]

local function backend(request: any): any
	local result = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode(request),
		timeout = 25,
	}):await()
	local ok, value = pcall(zeron.json.decode, result.stdout or "")
	if not ok or type(value) ~= "table" then
		error("The projects backend did not return JSON; inspect plugin_status", 0)
	end
	if result.status ~= 0 then
		error(value.error or "The projects backend failed", 0)
	end
	return value
end

-- The projects the chat worked on, on this device and others:
-- { projects = { { name, label, path, device, device_name?, remote, project? } … }, partial }.
-- Read-only; the backend keeps its own cache between calls.
zeron.serve("projects_worked", function(args)
	if type(args.chat) ~= "string" or args.chat == "" then
		error("A chat id is required", 0)
	end
	return backend({ chat = args.chat, cwd = args.cwd })
end, { safe = true })

-- A row's message sent: a side chat of the chat, in that project on its
-- device, started with the message. { chat = the new chat's id }.
zeron.serve("side_chat", function(args)
	if type(args.chat) ~= "string" or args.chat == "" then
		error("A chat id is required", 0)
	end
	if type(args.prompt) ~= "string" or not string.find(args.prompt, "%S") then
		error("Write the side chat's first message", 0)
	end
	if type(args.device) ~= "string" or type(args.path) ~= "string" then
		error("The project's device and folder are required", 0)
	end
	return backend({
		op = "side_chat",
		chat = args.chat,
		prompt = args.prompt,
		device = args.device,
		project = if type(args.project) == "string" then args.project else nil,
		path = args.path,
	})
end)
