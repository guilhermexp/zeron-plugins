--!strict
local zeron = require("./zeron")("session-cost")

-- Custo da Sessão (serviço).
--   * Ao fim de cada turno (e quando a janela pede), mede a sessão do chat
--     pelo log local do runtime (cost.py): contexto, custo médio por chamada,
--     validade do cache, última atividade, gasto acumulado.
--   * A cada minuto, confere a última atividade das sessões grandes e avisa
--     antes de o cache expirar (só onde a validade é conhecida: Claude Code).
--   * O Jev só roda sob demanda (quando o usuário clica em Compactar com o Jev):
--     nunca faz chamadas automáticas à API em segundo plano.
--   * O relógio só faz stat (mtime) nas sessões com cache ainda quente; não lê
--     os arquivos de log nem roda processos quando tudo está ocioso.

local CALIBRATE_EVERY = 10 * 60
local MAX_KEPT = 80
local CLOCK_FRESH = 26 * 3600 -- só vigia sessões medidas nas últimas 26h

local bootstrap = [[import os, runpy
from pathlib import Path
root = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
runpy.run_path(str(root / "plugins" / "session-cost" / "cost.py"), run_name="__main__")
]]

local chats_store = zeron.store("chats", {} :: { [string]: any })
local calib_store = zeron.store("calibration", {} :: { [string]: any })
local codex_store = zeron.store("codex", {} :: { [string]: string })
local config_store = zeron.store("settings", {} :: { [string]: any })
local warned_store = zeron.store("warned", {} :: { [string]: number })

local function setting(id: string, default: any): any
	local v = (config_store:get() or {})[id]
	if v == nil then
		return default
	end
	return v
end

local function weekly_window(provider: string): any
	local ok, rows = pcall(function()
		return zeron.usage({ provider = provider }):await()
	end)
	if not ok or type(rows) ~= "table" then
		return nil
	end
	local best = nil
	for _, row in rows do
		if row.active ~= false and type(row.windows) == "table" then
			for _, w in row.windows do
				local label = string.lower(tostring(w.label or ""))
				local weekly = string.find(label, "week") or string.find(label, "seman")
				local per_model = string.find(label, "fable") or string.find(label, "opus") or string.find(label, "sonnet")
				if weekly and not per_model and (best == nil or (w.used or 0) > (best.used or 0)) then
					best = { used = w.used, resets_at = w.resets_at }
				end
			end
		end
	end
	return best
end

-- `timeout`: 90 s; o handoff pede 170 (a janela espera 180, e o cost.py põe
-- teto nas pendências para caber: HANDOFF_BACKEND_SECONDS e BELAY_BUDGET).
local function run_backend(payload: any, timeout: number?): any
	local result = zeron.run("python3", { "-B", "-c", bootstrap }, {
		stdin = zeron.json.encode(payload),
		timeout = timeout or 90,
	}):await()
	local ok, value = pcall(zeron.json.decode, result.stdout or "")
	if not ok or type(value) ~= "table" then
		local stderr = tostring(result.stderr or "")
		if result.status == -1 and stderr == "" then  -- o zeron.run o encerrou no prazo
			error(`cost.py passou do prazo de {timeout or 90} s e foi encerrado`, 0)
		end
		error(`cost.py não devolveu JSON (saída {tostring(result.status)}): {string.sub(stderr, -400)}`, 0)
	end
	if value.status ~= "ok" then
		error(value.error or "cost.py falhou", 0)
	end
	return value
end

local function prune(map: { [string]: any })
	local list = {}
	for chat, info in map do
		table.insert(list, { chat = chat, at = info.checked_at or 0 })
	end
	if #list <= MAX_KEPT then
		return
	end
	table.sort(list, function(a, b)
		return a.at > b.at
	end)
	for i = MAX_KEPT + 1, #list do
		map[list[i].chat] = nil
	end
end

local function last_activity(info: any): number
	return math.max(info.last_call_at or 0, info.mtime or 0)
end

local function inspect(chats: { string }?, harness: { [string]: string }?): { [string]: any }
	local week = weekly_window("claude-code")
	local week_agy = weekly_window("antigravity")
	local calib = calib_store:get() or {}
	local now = os.time()
	local recalibrate = calib.data == nil
		or (calib.at or 0) + CALIBRATE_EVERY < now
		or (week ~= nil and (calib.used ~= week.used or calib.resets_at ~= week.resets_at))
		or (week_agy ~= nil and (calib.agy_used ~= week_agy.used or calib.agy_resets_at ~= week_agy.resets_at))
	local value = run_backend({
		op = "inspect",
		chats = chats,
		week = week,
		week_antigravity = week_agy,
		recalibrate = recalibrate,
		calibration = calib.data,
		harness = harness or {},
		codex_known = codex_store:get() or {},
		agy_known = (function()
			local known = {}
			for chat, info in chats_store:get() or {} do
				if info.harness == "antigravity" and type(info.path) == "string" then
					known[chat] = info.path
				end
			end
			return known
		end)(),
	})
	if recalibrate then
		calib_store:set({
			at = now,
			used = week and week.used,
			resets_at = week and week.resets_at,
			agy_used = week_agy and week_agy.used,
			agy_resets_at = week_agy and week_agy.resets_at,
			data = value.calibration,
		})
	end

	local map = chats_store:get() or {}
	local codex = codex_store:get() or {}
	local codex_dirty = false
	local changed = {}
	for chat, info in value.chats or {} do
		info.checked_at = now
		if type(info.rollout) == "string" and codex[chat] ~= info.rollout then
			codex[chat] = info.rollout
			codex_dirty = true
		end
		info.rollout = nil
		local was = map[chat]
		if was then -- guarda o handoff; julgamentos antigos de compact-adviser são descartados
			info.handoff = was.handoff
		end
		info.judgment = nil
		map[chat] = info
		changed[chat] = info
	end
	if codex_dirty then
		codex_store:set(codex)
	end
	-- O chat trocou de runtime e o novo não tem medição: a antiga (de outro
	-- log) não vale mais. Fica só o runtime atual, para o painel dizer isso.
	for chat, provider in harness or {} do
		local was = map[chat]
		if type(provider) == "string" and was and was.harness ~= provider and not changed[chat] then
			local now_info = { harness = provider, switched_from = was.harness, checked_at = now }
			map[chat] = now_info
			changed[chat] = now_info
			if codex[chat] then
				codex[chat] = nil
				codex_store:set(codex)
			end
		end
	end
	prune(map)
	chats_store:set(map)
	if next(changed) ~= nil then
		zeron.emit("update", changed)
	end
	return changed
end

-- Relógio: atualiza mtime (sem ler conteúdo) só das sessões com cache ainda
-- quente (ou recém-expirado) e avisa antes de o cache expirar numa sessão grande.
local function tick()
	local map = chats_store:get() or {}
	local now = os.time()
	local paths = {}
	local any = false
	for chat, info in map do
		local ttl = info.ttl or 0
		if type(info.path) == "string" and ttl > 0 and now - (info.checked_at or 0) < CLOCK_FRESH then
			if last_activity(info) + ttl > now - 300 then
				paths[chat] = info.path
				any = true
			end
		end
	end
	if not any then
		return
	end
	local value = run_backend({ op = "clock", paths = paths })
	local changed = {}
	for chat, mtime in value.mtimes or {} do
		local info = map[chat]
		if info and mtime ~= info.mtime then
			info.mtime = mtime
			changed[chat] = info
		end
	end
	if next(changed) ~= nil then
		chats_store:set(map)
		zeron.emit("update", changed)
	end

	if setting("notify", true) == false then
		return
	end
	local warned = warned_store:get() or {}
	local warned_dirty = false
	local min_tokens = setting("cold_min_k", 150) * 1000
	local before = setting("warn_before_min", 10) * 60
	for chat, info in map do
		local ttl = info.ttl or 0
		if not info.ttl_approx and ttl >= 1800 and (info.context or 0) >= min_tokens then
			local last = last_activity(info)
			local left = last + ttl - now
			if left > 0 and left <= before and warned[chat] ~= last then
				local k = info.k or 0
				local rebuild = (info.context or 0) * ((info.write or 2) - (info.read or 0.05)) * (info.base or 1) * k
				local cost = if k > 0 then string.format(" (~%.1f%% da semana)", rebuild) else ""
				pcall(function()
					zeron.notify({
						title = `Cache esfria em {math.max(1, math.floor(left / 60))} min`,
						body = `Sessão com {math.floor((info.context or 0) / 1000)}k de contexto. Depois disso, a próxima mensagem regrava tudo{cost}. Continue agora ou faça o handoff.`,
						session = chat,
					}):await()
				end)
				warned[chat] = last
				warned_dirty = true
			end
		end
	end
	if warned_dirty then
		warned_store:set(warned)
	end
end

zeron.every(60, function()
	local ok, err = pcall(tick)
	if not ok then
		print(`session-cost: relógio: {err}`)
	end
end)

local function jev_args(): any
	return {
		jev = setting("jev", true) ~= false,
		jev_key = setting("jev_key", ""),
		belay_check = setting("belay_check", ""),
	}
end

-- Ao fim de cada turno, apenas mede o log local (sem chamadas externas ao Jev:
-- o Jev só roda quando o usuário clica em Compactar com o Jev).
zeron.on("turn.finished", function(e: any)
	if type(e) == "table" and type(e.chat) == "string" then
		local h = if type(e.provider) == "string" then { [e.chat] = e.provider } else {}
		local ok, err = pcall(inspect, { e.chat }, h)
		if not ok then
			print(`session-cost: {err}`)
		end
	end
end)

-- De onde vem a chave do OpenRouter em uso (configuração, ambiente ou arquivo),
-- com só os 4 últimos caracteres: a configuração mostra isso ao lado do campo.
zeron.serve("key_status", function()
	local req = jev_args()
	req.op = "key_status"
	local value = run_backend(req)
	return { source = value.source, tail = value.tail }
end)

-- Compactação com o Jev (porte do fast-jev-compaction): histórico literal sem
-- as chamadas de ferramenta dispensáveis, gravado para a sessão nova.
zeron.serve("handoff", function(args: any)
	local chat = if type(args) == "table" then args.chat else nil
	if type(chat) ~= "string" then
		error("chat obrigatório", 0)
	end
	local info = (chats_store:get() or {})[chat]
	if not info or type(info.path) ~= "string" then
		inspect({ chat }, {})
		info = (chats_store:get() or {})[chat]
	end
	if not info or type(info.path) ~= "string" then
		error("sem log local desta sessão (runtime ainda não suportado)", 0)
	end
	local req = jev_args()
	req.op = "handoff"
	req.chat = chat
	req.title = args.title
	req.project = args.project
	req.harness = info.harness
	req.path = info.path
	req.model = info.model
	req.cwd = info.cwd
	local ok, value = pcall(run_backend, req, 170)
	if not ok then  -- fica no log do serviço (plugin_status), para a próxima falha ter causa
		print(`session-cost: handoff {string.sub(chat, 1, 8)}: {value}`)
		error(value, 0)
	end
	local map = chats_store:get() or {}
	if map[chat] then
		map[chat].handoff = {
			path = value.path,
			at = value.at,
			by = "plugin",
			tokens = value.tokens,
			reduction = value.reduction,
			pending = value.pending,
			pending_items = value.pending_items,
		}
		chats_store:set(map)
		zeron.emit("update", { [chat] = map[chat] })
	end
	return value
end)

-- Onde fica o handoff desta sessão e se ele já existe (escrito pelo agente ou
-- pelo plugin). Os dois moram no armazenamento do plugin, nunca no projeto.
zeron.serve("handoff_file", function(args: any)
	local chat = if type(args) == "table" then args.chat else nil
	if type(chat) ~= "string" then
		error("chat obrigatório", 0)
	end
	local info = (chats_store:get() or {})[chat] or {}
	local where = run_backend({ op = "handoff_paths", chat = chat })
	local paths = { agent = where.agent, plugin = where.plugin }
	local out = { cwd = info.cwd, path = paths.agent, agent_path = paths.agent, model = info.model, harness = info.harness }
	local clock = run_backend({ op = "clock", paths = paths, sizes = true })
	local mtimes = clock.mtimes or {}
	local sizes = clock.sizes or {}
	for key, m in mtimes do
		if out.mtime == nil or m > out.mtime then
			out.mtime = m
			out.path = paths[key]
			out.by = key
			out.tokens = sizes[key]
			out.reduction = nil
		end
	end
	local h = info.handoff
	if type(h) == "table" and out.path == h.path then
		out.tokens = h.tokens or out.tokens
		out.reduction = h.reduction
		out.pending = h.pending
		out.pending_items = h.pending_items
	end
	return out
end, { safe = true })

-- Abre a sessão nova com uma instrução curta apontando para o arquivo .md
-- de handoff (o arquivo fica disponível para a sessão nova ler; arquivos
-- antigos >7 dias são limpos automaticamente ao gerar novos handoffs).
zeron.serve("continue", function(args: any)
	local chat = if type(args) == "table" then args.chat else nil
	local path = if type(args) == "table" then args.path else nil
	if type(chat) ~= "string" or type(path) ~= "string" then
		error("chat e path obrigatórios", 0)
	end
	local info = (chats_store:get() or {})[chat] or {}
	local h = if type(info.handoff) == "table" and info.handoff.path == path then info.handoff else {}
	local built = run_backend({ op = "handoff_prompt", chat = chat, title = args.title, path = path, pending = h.pending })
	local res = zeron.new_chat({
		prompt = built.prompt,
		project = args.project,
		device = args.device,
		harness = args.harness,
		model = args.model,
		effort = args.effort,
		cwd = args.cwd,
	}):await()
	return { chat = if type(res) == "table" then res.chat else nil }
end)

-- Modelos favoritados (★) no seletor do Zeron, filtrados pelo catálogo vivo
-- do dispositivo (chamado só sob demanda quando o usuário abre o menu).
local HARNESS_ORDER: { [string]: number } = {
	["claude-code"] = 1,
	codex = 2,
	pi = 3,
	antigravity = 4,
	cursor = 5,
	opencode = 6,
}

local PROVIDER_HINTS: { [string]: string } = {
	["openai-codex"] = "Codex",
	antigravity = "Antigravity",
	anthropic = "Anthropic",
	openrouter = "OpenRouter",
	["alibaba-plan"] = "Alibaba",
	["vercel-ai-gateway"] = "Vercel",
	["xai-oauth"] = "xAI",
}

local HARNESS_HINTS: { [string]: string } = {
	["claude-code"] = "Claude Code",
	codex = "Codex",
	antigravity = "Antigravity",
	pi = "Pi",
	cursor = "Cursor",
	opencode = "OpenCode",
}

local function favorite_hint(harness: string, model_id: string): string
	local slash = string.find(model_id, "/", 1, true)
	if slash then
		local prefix = string.sub(model_id, 1, slash - 1)
		return PROVIDER_HINTS[prefix] or prefix
	end
	return HARNESS_HINTS[harness] or harness
end

zeron.serve("favorites", function(args: any)
	local device = if type(args) == "table" and type(args.device) == "string" then args.device else nil
	local raw = run_backend({ op = "favorites" })
	local favs = if type(raw.favorites) == "table" then raw.favorites else {}
	local harnesses: { [string]: boolean } = {}
	for _, f in favs do
		if type(f) == "table" and type(f.harness) == "string" then
			harnesses[f.harness] = true
		end
	end
	local catalogs: { [string]: { [string]: any } } = {}
	for h, _ in harnesses do
		local ok, rows = pcall(function()
			return zeron.models(h, if device then { device = device } else nil):await()
		end)
		if ok and type(rows) == "table" then
			local by_id: { [string]: any } = {}
			for _, m in rows do
				if type(m) == "table" and type(m.id) == "string" then
					by_id[m.id] = m
				end
			end
			catalogs[h] = by_id
		end
	end
	local out = {}
	for _, f in favs do
		local by_id = catalogs[f.harness]
		local m = if by_id then by_id[f.model] else nil
		if m then
			table.insert(out, {
				key = f.key,
				harness = f.harness,
				model = m.id,
				label = if type(m.label) == "string" and m.label ~= "" then m.label else m.id,
				hint = favorite_hint(f.harness, m.id),
				efforts = if type(m.efforts) == "table" then m.efforts else nil,
			})
		end
	end
	table.sort(out, function(a: any, b: any)
		local oa = HARNESS_ORDER[a.harness] or 99
		local ob = HARNESS_ORDER[b.harness] or 99
		if oa ~= ob then
			return oa < ob
		end
		return string.lower(a.label) < string.lower(b.label)
	end)
	return { items = out }
end, { safe = true })

zeron.serve("configure", function(args: any)
	if type(args) == "table" then
		config_store:set(args)
	end
	return true
end, { safe = true })

zeron.serve("measure", function(args: any)
	local chat = if type(args) == "table" then args.chat else nil
	if type(chat) ~= "string" then
		error("chat obrigatório", 0)
	end
	local provider = nil
	local ok, m = pcall(function()
		return zeron.chat_model(chat):await()
	end)
	if ok and type(m) == "table" then
		provider = m.provider
	end
	return inspect({ chat }, if type(provider) == "string" then { [chat] = provider } else {})
end, { safe = true })

zeron.serve("snapshot", function()
	return chats_store:get() or {}
end, { safe = true })

zeron.serve("refresh", function()
	inspect(nil)
	return chats_store:get() or {}
end, { safe = true })
