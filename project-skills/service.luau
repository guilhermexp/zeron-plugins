--!strict

local zeron = require("./zeron")("project-skills")

-- Bundled backend; -B prevents creating __pycache__ inside the signed plugin directory.
local bootstrap = [[import os, runpy
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
runpy.run_path(str(root / "plugins" / "project-skills" / "skills.py"), run_name="__main__")
]]

local function backend(request: { [string]: any }, timeout_s: number): { [string]: any }
	local result: any = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode(request),
		timeout = timeout_s,
	}):await()
	local stdout = if type(result) == "table" and type(result.stdout) == "string" then result.stdout else ""
	local ok, value = pcall(zeron.json.decode, stdout)
	if not ok or type(value) ~= "table" then
		error("O backend de skills não retornou JSON válido", 0)
	end
	if type(result) ~= "table" or result.status ~= 0 then
		local msg = if type(value.error) == "string" and value.error ~= ""
			then value.error
			else "Falha ao escanear skills do projeto"
		error(msg, 0)
	end
	return value
end

local function extract_paths(args: any): (string?, string?)
	if type(args) ~= "table" then
		error("Argumentos inválidos", 0)
	end
	local project_path = if type(args.project_path) == "string" and args.project_path ~= "" then args.project_path else nil
	local cwd = if type(args.cwd) == "string" and args.cwd ~= "" then args.cwd else nil
	if project_path == nil and cwd == nil then
		error("Informe project_path ou cwd", 0)
	end
	return project_path, cwd
end

zeron.serve("count", function(args: any): { [string]: any }
	local project_path, cwd = extract_paths(args)
	return backend({
		op = "count",
		project_path = project_path,
		cwd = cwd,
	}, 10)
end, { safe = true })

zeron.serve("scan", function(args: any): { [string]: any }
	local project_path, cwd = extract_paths(args)
	return backend({
		op = "scan",
		project_path = project_path,
		cwd = cwd,
		force = args.force == true,
	}, 30)
end, { safe = true })

zeron.serve("read", function(args: any): { [string]: any }
	local project_path, cwd = extract_paths(args)
	local skill_id = if type(args.skill_id) == "string" and args.skill_id ~= "" then args.skill_id else nil
	if skill_id == nil then
		error("Informe skill_id", 0)
	end
	return backend({
		op = "read",
		project_path = project_path,
		cwd = cwd,
		skill_id = skill_id,
	}, 10)
end, { safe = true })
