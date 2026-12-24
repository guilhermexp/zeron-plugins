--!strict
local zeron = require("./zeron")("session-cost")
local PanelHome = require("@ds/panel_home")
local Badge = require("@ds/badge").Badge
local Tooltip = require("@ds/tooltip")
local Icon = require("@ds/icon")
local IconButton = require("@ds/icon_button").IconButton
local Dropdown = require("@ds/dropdown")
local Mark = require("@ds/mark")
local Status = require("@ds/status")

local panel_vis_live = ui.shared("panel_widgets.hidden", {} :: any)
local panel_vis_store = ui.shared("plugin.panel-widgets.store", {} :: any)
local function panel_widget_visible(widget_id: string): boolean
	local live = panel_vis_live:get()
	if type(live) == "table" and live[widget_id] ~= nil then
		return live[widget_id] ~= true
	end
	local st = panel_vis_store:get()
	local hidden = if type(st) == "table" and type(st.hidden) == "table" then st.hidden else nil
	return not (hidden ~= nil and hidden[widget_id] == true)
end

-- Custo da Sessão: a hora de continuar ou de fazer handoff para uma sessão
-- nova. Mostra o que deixa a sessão cara AGORA:
--   * Custo por turno: quantas vezes um turno aqui custa mais do que numa
--     sessão nova (cada chamada relê o contexto inteiro).
--   * Relógio do cache: quanto falta para o cache expirar. Depois disso, a
--     próxima mensagem regrava o contexto inteiro (no Claude, 2x a entrada).
--   * Gasto acumulado: só informação.
--   * Compactar com o Jev: porte do fast-jev-compaction sobre o log de
--     qualquer runtime (sob demanda, só quando você clica), gravado em .md no
--     armazenamento do plugin para "Continuar em sessão nova" referenciar.
-- Medição em service.luau + cost.py (Claude Code, Codex, Antigravity e Pi).

type Measure = {
	known: boolean,
	harness: string?,
	context: number,
	ratio: number?,
	ttl: number?,
	ttl_approx: boolean,
	left: number?, -- segundos até o cache expirar (negativo: expirado)
	rebuild_pct: number?,
	week_pct: number?,
	compactions: number?,
	big: boolean,
	level: number,
	reason: string, -- "unknown" | "ok" | "ratio" | "expiring" | "cold"
	runtime: string?, -- o chat trocou para este runtime, que o plugin não mede
}

local measured = ui.state("session_cost.chats", {} :: { [string]: any })
local asked = ui.state("session_cost.asked", {} :: { [string]: number })
local clock = ui.state("session_cost.clock", os.time())
local notified = zeron.store("notified_v4", {} :: { [string]: number })
local files = ui.state("session_cost.handoff_files", {} :: { [string]: any })

local function service(): any
	return zeron.service(nil)
end

local function merge(changed: any)
	if type(changed) ~= "table" then
		return
	end
	local map = table.clone(measured:peek() or {})
	for chat, info in changed do
		map[chat] = info
	end
	measured:set(map)
end

local function configure()
	service():call("configure", zeron.settings()):after(nil, function(err: any)
		print(`session-cost: configure: {zeron.reason(err)}`)
	end)
end
-- A chave do OpenRouter: a página do plugin em Configurações (id `plugin-<id>`)
-- e, ao lado do campo, de onde vem a chave em uso (só os 4 últimos caracteres).
local function open_key_settings()
	pcall(zeron.open, { settings = "plugin-session-cost" })
end

local KEY_FILE_SHORT = "~/.config/session-cost/openrouter.key"
local function show_key_status()
	service():call("key_status", {}):after(function(r: any)
		local tail = if type(r.tail) == "string" then ` (…{r.tail})` else ""
		local status
		if r.source == "setting" then
			status = { badge = "Em uso", tone = "success", text = `Em uso: a chave salva aqui{tail}.` }
		elseif r.source == "env" then
			status = { badge = "Em uso", tone = "success",
				text = `Vazia aqui: usa OPENROUTER_API_KEY{tail}. O que salvar aqui passa a valer.` }
		elseif r.source == "file" then
			status = { badge = "Em uso", tone = "success",
				text = `Vazia aqui: usa o arquivo {KEY_FILE_SHORT}{tail}. O que salvar aqui passa a valer.` }
		else
			status = { badge = "Sem chave", tone = "danger",
				text = "Sem chave: o Jev fica desligado. Cole aqui uma chave do OpenRouter (sk-or-v1-…)." }
		end
		zeron.set_status("jev_key", status)
	end, function(err: any)
		print(`session-cost: key_status: {zeron.reason(err)}`)
	end)
end

configure()
show_key_status()
zeron.on_setting(function(id: string)
	configure()
	if id == "jev_key" then
		show_key_status()
	end
end)

service():call("snapshot", {}):after(merge, function(err: any)
	print(`session-cost: snapshot: {zeron.reason(err)}`)
end)
service():on("update", merge)

-- O relógio do painel anda a cada 30 s.
ui.every(30000, function()
	clock:set(os.time())
end)

local function ensure(chat: string)
	local have = (measured:peek() or {})[chat]
	-- (Medição sem `nonread` é de uma versão anterior: mede de novo.) Sem
	-- medição, tenta de novo depois de 2 min: o processo do runtime pode não
	-- estar vivo na hora (o Antigravity reinicia a cada mensagem).
	-- Medição com mais de 10 min também mede de novo: o chat pode ter trocado
	-- de runtime (o Zeron deixa) e a antiga ser de outro log.
	local last = (asked:peek() or {})[chat]
	local fresh = have ~= nil and have.nonread ~= nil and os.time() - (if type(have.checked_at) == "number" then have.checked_at else 0) < 600
	if fresh or (type(last) == "number" and os.time() - last < 120) then
		return
	end
	local a = table.clone(asked:peek() or {})
	a[chat] = os.time()
	asked:set(a)
	service():call("measure", { chat = chat }, { timeout = 120 }):after(merge, function(err: any)
		print(`session-cost: measure: {zeron.reason(err)}`)
	end)
end

local function num(v: any): number?
	return if type(v) == "number" then v else nil
end

local function setting(id: string, default: number): number
	local v = zeron.settings()[id]
	return if type(v) == "number" then v else default
end

local function measure(chat: string): Measure
	local s = (measured:get() or {})[chat]
	if s == nil or s.nonread == nil then
		local runtime = if s and type(s.switched_from) == "string" then s.harness else nil
		return { known = false, context = 0, ttl_approx = false, big = false, level = 0, reason = "unknown", runtime = runtime }
	end
	local now = clock:get()
	local context = num(s.context) or 0
	local read = num(s.read) or 0.05
	local base = num(s.base) or 1
	local nonread = num(s.nonread) or 0
	local base_tokens = setting("base_k", 40) * 1000
	local ratio = nil
	local fresh = base_tokens * read * base + nonread
	if fresh > 0 then
		ratio = (context * read * base + nonread) / fresh
	end
	local ttl = num(s.ttl)
	local last = math.max(num(s.last_call_at) or 0, num(s.mtime) or 0)
	local left = if ttl and last > 0 then last + ttl - now else nil
	local k = num(s.k)
	local rebuild_pct = if k then context * ((num(s.write) or 2) - read) * (num(s.base) or 1) * k else nil
	local big = context >= setting("cold_min_k", 150) * 1000

	local level, reason = 0, "ok"
	if ratio then
		if ratio >= setting("ratio_alert", 3) then
			level, reason = 2, "ratio"
		elseif ratio >= setting("ratio_warn", 2) then
			level, reason = 1, "ratio"
		end
	end
	-- O cache do provedor expira por inatividade, e cada chamada o renova.
	-- Com validade que cabe na janela de aviso (Antigravity ~5 min, Codex
	-- ~10 min), "expira em X" acenderia logo depois de todo turno: só avisa
	-- quando a validade passa da janela. Expirado continua valendo para todos.
	local warn_window = setting("warn_before_min", 10) * 60
	if big and left ~= nil then
		if left <= 0 then
			level, reason = 2, "cold"
		elseif ttl and ttl > warn_window and left <= warn_window and level < 2 then
			level, reason = math.max(level, 1), "expiring"
		end
	end
	return {
		known = true,
		harness = s.harness,
		context = context,
		ratio = ratio,
		ttl = ttl,
		ttl_approx = s.ttl_approx == true,
		left = left,
		rebuild_pct = rebuild_pct,
		week_pct = num(s.week_pct),
		compactions = num(s.compactions),
		big = big,
		level = level,
		reason = reason,
	}
end

local function big(n: number?): string
	if n == nil then
		return "—"
	elseif n >= 1000000 then
		return (string.gsub(string.format("%.1fM", n / 1000000), "%.", ","))
	elseif n >= 1000 then
		return `{math.floor(n / 1000 + 0.5)}k`
	end
	return tostring(math.floor(n))
end

local function dec(p: number?, digits: number?): string
	if p == nil then
		return "—"
	end
	return (string.gsub(string.format(`%.{digits or 1}f`, p), "%.", ","))
end

local function duration(secs: number): string
	local m = math.floor(math.abs(secs) / 60)
	if m < 60 then
		return `{math.max(m, 1)} min`
	end
	local h = math.floor(m / 60)
	return `{h}h{if m % 60 > 0 then string.format("%02d", m % 60) else ""}`
end

local function ratio_text(m: Measure): string
	if m.ratio == nil then
		return "—"
	end
	return `{dec(m.ratio)}× sessão nova`
end

local function cache_text(m: Measure): string
	if m.left == nil then
		return "—"
	end
	local approx = if m.ttl_approx then "~" else ""
	if m.left <= 0 then
		return `{approx}expirou há {duration(m.left)}`
	end
	return `{approx}válido por {duration(m.left)}`
end

local function rebuild_text(m: Measure): string
	if m.rebuild_pct == nil then
		return `regrava {big(m.context)}`
	end
	return `regrava {big(m.context)} (~{dec(m.rebuild_pct, 2)}% da semana)`
end

local RUNTIME_NAMES = {
	["claude-code"] = "Claude Code",
	codex = "Codex",
	antigravity = "Antigravity",
	pi = "Pi",
	opencode = "OpenCode",
	cursor = "Cursor",
}

local function advice(m: Measure): string
	if not m.known then
		if m.runtime then
			return `Este chat agora roda no {RUNTIME_NAMES[m.runtime] or m.runtime}, que o plugin ainda não mede (mede Claude Code, Codex, Antigravity e Pi).`
		end
		return "Medição disponível para Claude Code, Codex, Antigravity e Pi."
	elseif m.reason == "cold" then
		return `Cache expirou: a próxima mensagem aqui {rebuild_text(m)}. Melhor abrir sessão nova com um handoff.`
	elseif m.reason == "ratio" and m.level >= 2 then
		return "Cada turno aqui custa bem mais que numa sessão nova: faça o handoff."
	elseif m.reason == "expiring" then
		return `Cache expira em {duration(m.left or 0)}: continue agora ou faça o handoff antes disso.`
	elseif m.reason == "ratio" then
		return "Custo por turno subindo: planeje o handoff."
	end
	return "Sessão leve: pode continuar."
end

local function details(m: Measure): string
	if not m.known then
		return advice(m)
	end
	local lines = {
		`Custo por turno: {ratio_text(m)} (contexto {big(m.context)})`,
		`Cache: {cache_text(m)}{if m.ttl then " · validade " .. duration(m.ttl) else ""}`,
		`Se o cache expirar: {rebuild_text(m)}`,
	}
	if m.week_pct ~= nil then
		table.insert(lines, `Já gastou: ~{dec(m.week_pct)}% da cota semanal`)
	end
	if m.compactions and m.compactions > 0 then
		table.insert(lines, `Compactações: {m.compactions}`)
	end
	table.insert(lines, advice(m))
	return table.concat(lines, "\n")
end

local function ink(level: number): string
	if level >= 2 then
		return "$zeron.tone.danger.ink"
	elseif level >= 1 then
		return "$zeron.tone.warning.ink"
	end
	return "$zeron.tone.success.ink"
end

-- ── Handoff ────────────────────────────────────────────────────────────────
local function cold(m: Measure): boolean
	return m.left ~= nil and m.left <= 0
end


-- O erro inteiro, não só o código: `zeron.reason` devolve só "failed" e o motivo
-- vem depois ("failed: cost.py não devolveu JSON: …"). Sem motivo, uma frase do código.
local REASONS = {
	failed = "falhou sem detalhe do Zeron; tente de novo",
	timeout = "demorou mais que o limite (180 s)",
	offline = "o serviço do plugin está fora do ar",
	off = "o serviço do plugin está desligado",
	not_approved = "o plugin espera aprovação em Configurações → Plugins",
	version_mismatch = "o plugin acabou de atualizar; tente de novo",
}

local function err_text(err: any): string
	local text = tostring(err or "")
	local code = zeron.reason(err)
	local words = string.match(text, "^[%a_]+:%s*(.+)$")
	if words and words ~= "" then
		return words
	end
	return REASONS[code] or text
end

local function check_file(chat: string, after: ((any) -> ())?)
	service():call("handoff_file", { chat = chat }):after(function(info: any)
		local map = table.clone(files:peek() or {})
		map[chat] = info
		files:set(map)
		if after then
			after(info)
		end
	end, function(err: any)
		print(`session-cost: handoff_file: {err_text(err)}`)
		if after then
			after(nil)  -- sem isso, o spinner ficava girando para sempre
		end
	end)
end

-- O resumo do agente fica no armazenamento do plugin (fora do projeto), como a compactação.
local function request_text(path: string): string
	return `Vamos trocar de sessão. Escreva o handoff em \`{path}\` (crie a pasta se precisar) com:\n`
		.. "1. Objetivo.\n"
		.. "2. O que foi feito (commits, arquivos, comandos).\n"
		.. "3. O que falhou e por quê.\n"
		.. "4. Decisões tomadas e o motivo.\n"
		.. "5. Estado atual: branch, pendências, processos rodando.\n"
		.. "6. Próximo passo exato.\n"
		.. "Use caminhos, comandos e erros literais. Só escreva o arquivo e avise quando terminar."
end

-- Pede o resumo ao agente: o pedido vai para o campo de mensagem, você envia.
local function ask_agent(chat: string)
	check_file(chat, function(info: any)
		if type(info) == "table" and type(info.agent_path) == "string" then
			zeron.compose(request_text(info.agent_path), { session = chat })
		else
			zeron.toast("Não consegui achar onde guardar o resumo. Tente de novo.")
		end
	end)
end

-- O que o painel está fazendo por sessão: compactando, abrindo a sessão
-- nova, ou o erro da última tentativa (com o que repetir). Tudo aparece no
-- próprio painel; aviso flutuante só quando a ação veio do menu da sessão,
-- que pode estar fora da sessão aberta.
local jobs = ui.state("session_cost.jobs", {} :: { [string]: any })
local tick = ui.state("session_cost.tick", os.time())

local function set_job(chat: string, job: any?)
	local map = table.clone(jobs:peek() or {})
	map[chat] = job
	jobs:set(map)
end

-- O relógio do spinner: anda de segundo em segundo só enquanto algo roda.
ui.effect(function()
	local busy = false
	for _, job in jobs:get() or {} do
		if job.kind == "compacting" or job.kind == "opening" then
			busy = true
		end
	end
	if busy then
		tick:get()
		ui.after(1000, function()
			tick:set(os.time())
		end)
	end
end)

-- Compacta do log com o Jev (e as pendências do jev-belay), sem gastar turno.
local function build_plain(chat: string, announce: boolean?)
	local job = jobs:peek()[chat]
	if job and (job.kind == "compacting" or job.kind == "opening") then
		return
	end
	set_job(chat, { kind = "compacting", since = os.time() })
	if announce then
		zeron.toast("Compactando com o Jev…")
	end
	local rec = zeron.context_of("session", chat) or {}
	local project = zeron.projects()[rec.project]
	service():call("handoff", {
		chat = chat,
		title = rec.title,
		project = if project then project.name else nil,
	}, { timeout = 180 }):after(function(r: any)
		-- O painel troca direto para o resultado quando o arquivo é lido.
		check_file(chat, function()
			set_job(chat, nil)
		end)
		if announce then
			local pct = math.floor((r.reduction or 0) * 100 + 0.5)
			zeron.toast(`Compactada: {pct}% menor, {r.pending or 0} pendência(s). Continue pelo painel da sessão.`)
		end
	end, function(err: any)
		set_job(chat, { kind = "error", action = "compact", error = err_text(err) })
	end)
end

local function prepare(chat: string, announce: boolean?)
	build_plain(chat, announce)
end

-- Modelos favoritos (★) do Zeron, carregados sob demanda ao abrir o menu ao lado do +handoff.
local fav_cache = ui.state("session_cost.favorites", {} :: { [string]: { any } })
local fav_busy = ui.state("session_cost.favorites_busy", {} :: { [string]: boolean })

local HARNESS_MARKS: { [string]: Mark.Name } = {
	["claude-code"] = "claude",
	codex = "openai",
	antigravity = "antigravity",
	pi = "pi",
	opencode = "opencode",
	cursor = "cursor",
	hermes = "hermes",
	muse = "muse",
	grok = "grok",
}

local function fav_key(device: string?): string
	return if type(device) == "string" and device ~= "" then device else "local"
end

local function load_favorites(device: string?)
	local k = fav_key(device)
	local busy = table.clone(fav_busy:peek() or {})
	busy[k] = true
	fav_busy:set(busy)
	service():call("favorites", if device then { device = device } else {}, { timeout = 30 }):after(function(r: any)
		local cache = table.clone(fav_cache:peek() or {})
		cache[k] = if type(r) == "table" and type(r.items) == "table" then r.items else {}
		fav_cache:set(cache)
		local b = table.clone(fav_busy:peek() or {})
		b[k] = false
		fav_busy:set(b)
	end, function(err: any)
		print(`session-cost: favorites: {err_text(err)}`)
		local b = table.clone(fav_busy:peek() or {})
		b[k] = false
		fav_busy:set(b)
	end)
end

local function has_effort(efforts: any, want: string?): boolean
	if type(efforts) ~= "table" or type(want) ~= "string" or want == "" then
		return false
	end
	for _, e in efforts do
		if e == want or (type(e) == "table" and e.id == want) then
			return true
		end
	end
	return false
end

local function open_new(chat: string, target: any?)
	set_job(chat, { kind = "opening", since = os.time(), target = target })
	local function fail(err: any)
		set_job(chat, { kind = "error", action = "open", error = err_text(err), target = target })
	end
	check_file(chat, function(info: any)
		if type(info) ~= "table" or info.mtime == nil then
			set_job(chat, { kind = "error", action = "compact", error = "O arquivo do handoff sumiu. Compacte de novo." })
			return
		end
		local rec = zeron.context_of("session", chat) or {}
		zeron.chat_model(chat):after(function(cm: any)
			cm = if type(cm) == "table" then cm else {}
			local harness = if type(target) == "table" and type(target.harness) == "string"
				then target.harness
				else (cm.provider or info.harness)
			local model = if type(target) == "table" and type(target.model) == "string"
				then target.model
				else cm.model
			local effort = if type(target) == "table"
				then (if has_effort(target.efforts, cm.effort) then cm.effort else nil)
				else cm.effort
			-- O serviço envia uma instrução curta apontando para o arquivo .md
			-- de handoff (e mandando arquivar esta sessão) e cria o chat novo.
			service():call("continue", {
				chat = chat,
				title = rec.title,
				path = info.path,
				project = rec.project,
				device = rec.device,
				harness = harness,
				model = model,
				effort = effort,
				cwd = info.cwd,
			}, { timeout = 60 }):after(function(res: any)
				check_file(chat)
				set_job(chat, nil)
				if type(res) == "table" and type(res.chat) == "string" then
					pcall(zeron.open, { session = res.chat })
				end
			end, fail)
		end, fail)
	end)
end

-- O handoff vale enquanto a sessão não andou depois dele (folga de 1 min
-- para o turno que estava terminando quando a compactação começou).
local function ready(chat: string): any?
	local info = (files:get() or {})[chat]
	if type(info) ~= "table" or info.mtime == nil then
		return nil
	end
	local s = (measured:get() or {})[chat] or {}
	local last = math.max(num(s.last_call_at) or 0, num(s.mtime) or 0)
	-- Sem a última atividade (runtime trocado, ainda sem medição) não dá para
	-- dizer que o arquivo está em dia; com ela, vale até a sessão andar.
	if last == 0 or last > info.mtime + 60 then
		return nil
	end
	return info
end

local function ready_when(chat: string): string
	local info = ready(chat)
	if not info then
		return ""
	end
	return if info.by == "agent"
		then `Resumo do agente há {duration(clock:get() - info.mtime)}`
		else `Compactada há {duration(clock:get() - info.mtime)}`
end

local function ready_size(chat: string): string
	local info = ready(chat)
	if not info then
		return ""
	end
	local parts = {}
	if info.tokens then
		table.insert(parts, `~{big(info.tokens)} tokens`)
	end
	if info.reduction then
		table.insert(parts, `{math.floor(info.reduction * 100 + 0.5)}% menor`)
	end
	return table.concat(parts, " · ")
end

-- Pendências do jev-belay após o cabeçalho (nil: o arquivo é do agente).
local function ready_pending(chat: string): number?
	local info = ready(chat)
	return if info and type(info.pending) == "number" then info.pending else nil
end

local function pending_text(chat: string): string
	local n = ready_pending(chat) or 0
	if n == 0 then
		return "Nenhuma pendência no log"
	end
	return if n == 1 then "1 pendência no handoff" else `{n} pendências no handoff`
end

-- Legenda: as pendências que o motor achou nesta sessão, uma por linha.
local function pending_tip(chat: string): string
	local info = ready(chat)
	local items = if info and type(info.pending_items) == "table" then info.pending_items else nil
	if items and #items > 0 then
		local lines = {}
		for _, item in items do
			table.insert(lines, `• {tostring(item)}`)
		end
		return table.concat(lines, "\n")
	end
	if (ready_pending(chat) or 0) == 0 then
		return "Nada pendente no log desta sessão."
	end
	local path = if info and type(info.path) == "string" then info.path else "o arquivo de handoff"
	return `Esta compactação não guardou a lista. Veja a seção Pendências em {path}.`
end

local function busy_text(chat: string): string
	tick:get()
	local job = jobs:get()[chat]
	if not job or not job.since then
		return ""
	end
	local secs = math.max(0, os.time() - job.since)
	return if secs < 60 then `{secs} s` else `{math.floor(secs / 60)} min {secs % 60} s`
end

-- ── Aviso "hora do handoff" ────────────────────────────────────────────────
-- Sai quando o custo por turno chega no amarelo/vermelho. Só avisa: compactar
-- é sempre um clique do usuário (no painel ou no menu da sessão), nunca
-- automático e sem chamadas ao Jev em segundo plano.
-- (O aviso de cache expirando vem do serviço, mesmo sem janela aberta.)
ui.effect(function()
	if zeron.settings().notify == false then
		return
	end
	local seen = table.clone(notified:peek() or {})
	local dirty = false
	for chat, _ in measured:get() or {} do
		local m = measure(chat)
		local lvl = if m.reason == "ratio" then m.level else 0
		local was = seen[chat] or 0
		if lvl > was then
			local rec = zeron.context_of("session", chat) or {}
			local name = if type(rec.title) == "string" and rec.title ~= "" then rec.title else "Chat"
			local body = `{name}: cada turno custa {ratio_text(m)}.`
			if lvl >= 2 then
				body ..= " Compacte com o Jev pelo painel (não gasta turno) e continue em sessão nova."
			end
			zeron.notify({
				title = if lvl >= 2 then "Hora do handoff" else "Sessão ficando cara",
				body = body,
				session = chat,
			})
			seen[chat] = lvl
			dirty = true
		elseif lvl < was then
			seen[chat] = lvl
			dirty = true
		end
	end
	if dirty then
		notified:set(seen)
	end
end)

-- ── Painel da direita: "Sessão" ────────────────────────────────────────────
local function Line(props: { id: string, icon: Icon.Name, label: string, value: () -> string, color: () -> string, tooltip: any }): Node
	return PanelHome.Row {
		id = props.id,
		icon = props.icon,
		label = props.label,
		name = props.label,
		tooltip = props.tooltip,
		trail = ui.text {
			props.value,
			shrink = 0,
			tabular = true,
			text_size = "$font.size.xs",
			weight = "$font.weight.medium",
			color = props.color,
		},
	}
end

-- Texto miúdo no fim de uma linha (o que o botão faz, quanto tempo levou).
local function Hint(text: string | () -> string, color: (string | () -> string)?): Node
	return ui.text { text, shrink = 0, tabular = true, text_size = "$font.size.xs", color = color or "$text.tertiary" }
end

-- Uma nota na coluna do painel: o que fica no lugar do ícone (um ponto, um
-- ícone, nada) e o texto quebrando linha, alinhado aos rótulos das linhas.
local function Note(props: { id: string?, lead: Node?, text: () -> string, color: (string | () -> string)? }): Node
	return ui.row {
		id = props.id,
		w_full = true,
		px = "$space.2",
		py = 3,
		gap = "$space.3",
		items = "start",
		ui.row { w = PanelHome.ICON, h = 16, shrink = 0, items = "center", justify = "center", props.lead },
		ui.text { props.text, grow = 1, min_w = 0, wrap = true, text_size = "$font.size.xs", color = props.color or "$text.tertiary" },
	}
end

local function Dot(color: () -> string): Node
	return ui.div { w = 8, h = 8, rounded = "$radius.full", bg = color }
end

-- Um ícone pintado no tom de um estado (o glifo da linha herda a cor dele).
local function Glyph(name: Icon.Name, color: string | () -> string): Node
	return ui.div { color = color, Icon { name = name, size = PanelHome.ICON } }
end

zeron.place {
	at = "slot:zeron.panel.details",
	after = function(): Node
		local d = zeron.context("panel_details")
		if not d or type(d.session) ~= "string" then
			return ui.div {}
		end
		local chat = d.session
		ensure(chat)
		check_file(chat)
		local m = ui.computed(function(): Measure
			return measure(chat)
		end)
		local tip = Tooltip {
			function(): string
				return details(m:get())
			end,
		}
		local function tone(): string
			local now = m:get()
			return if now.level >= 1 then ink(now.level) else "$text.tertiary"
		end

		local function state(): string
			local job = jobs:get()[chat]
			if job then
				return job.kind
			end
			if m:get().runtime then
				return "unsupported"
			end
			return if ready(chat) then "ready" else "idle"
		end
		local function job_error(): string
			local job = jobs:get()[chat]
			return if job and job.error then job.error else ""
		end

		return ui.show(function(): boolean
			return panel_widget_visible("session-cost")
		end, ui.column {
			id = "session-cost",
			w_full = true,
			ui.div { w_full = true, h = 1, bg = "$border.subtle" },
			ui.div { h = "$space.2" },
			PanelHome.Heading { label = "Sessão" },
			Line {
				id = "session-cost-turn",
				icon = "wallet",
				label = "Custo por turno",
				value = function(): string
					return ratio_text(m:get())
				end,
				color = function(): string
					local now = m:get()
					return if now.reason == "ratio" then ink(now.level) else "$text.tertiary"
				end,
				tooltip = tip,
			},
			Line {
				id = "session-cost-cache",
				icon = "clock-circle",
				label = "Cache",
				value = function(): string
					return cache_text(m:get())
				end,
				color = function(): string
					local now = m:get()
					return if now.reason == "cold" or now.reason == "expiring" then ink(now.level) else "$text.tertiary"
				end,
				tooltip = tip,
			},
			ui.column {
				w_full = true,
				pt = 2,
				pb = "$space.2",
				ui.show(function(): boolean
					return m:get().known
				end, Note {
					id = "session-cost-meta",
					text = function(): string
						local now = m:get()
						local parts = { `contexto {big(now.context)}` }
						if now.week_pct ~= nil then
							table.insert(parts, `~{dec(now.week_pct)}% da semana`)
						end
						if now.compactions and now.compactions > 0 then
							table.insert(parts, `{now.compactions} compactaç{if now.compactions == 1 then "ão" else "ões"}`)
						end
						return table.concat(parts, " · ")
					end,
				}),
				Note {
					id = "session-cost-advice",
					lead = Dot(function(): string
						local now = m:get()
						return if now.known then ink(now.level) else "$text.tertiary"
					end),
					text = function(): string
						return advice(m:get())
					end,
					color = function(): string
						local now = m:get()
						return if now.known and now.level >= 1 then ink(now.level) else "$text.secondary"
					end,
				},
			},
			ui.switch(state, {
				idle = PanelHome.Row {
					id = "session-cost-compact",
					icon = "magic-stick",
					label = "Compactar com o Jev",
					name = "Compactar com o Jev",
					tooltip = "Compacta a conversa a partir do log, sem gastar turno desta sessão: o Jev tira as chamadas de ferramenta que não importam mais e aponta o que ficou pendente.",
					trail = Hint("sem gastar turno"),
					on_click = function()
						prepare(chat)
					end,
				},
				unsupported = PanelHome.Row {
					id = "session-cost-unsupported",
					icon = "magic-stick",
					label = "Compactar com o Jev",
					name = "Compactar com o Jev: indisponível neste runtime",
					tone = "muted",
					trail = Hint("runtime sem leitor"),
				},
				compacting = PanelHome.Row {
					id = "session-cost-compacting",
					lead = Status.Spinner { size = 14 },
					label = "Compactando com o Jev…",
					name = "Compactando com o Jev",
					tone = "muted",
					trail = Hint(function(): string
						return busy_text(chat)
					end),
				},
				opening = PanelHome.Row {
					id = "session-cost-opening",
					lead = Status.Spinner { size = 14 },
					label = "Abrindo sessão nova…",
					name = "Abrindo sessão nova",
					tone = "muted",
					trail = Hint(function(): string
						return busy_text(chat)
					end),
				},
				ready = ui.column {
					w_full = true,
					PanelHome.Row {
						id = "session-cost-result",
						h = 28,
						lead = Glyph("check-circle", "$zeron.tone.success.ink"),
						label = function(): string
							return ready_when(chat)
						end,
						trail = Hint(function(): string
							return ready_size(chat)
						end),
					},
					ui.show(function(): boolean
						return ready_pending(chat) ~= nil
					end, PanelHome.Row {
						id = "session-cost-pending",
						h = 28,
						lead = Glyph("checklist", function(): string
							return if (ready_pending(chat) or 0) > 0 then "$zeron.tone.warning.ink" else "$text.tertiary"
						end),
						label = function(): string
							return pending_text(chat)
						end,
						tone = "muted",
						tooltip = Tooltip {
							function(): string
								return pending_tip(chat)
							end,
						},
					}),
					ui.row {
						w_full = true,
						items = "center",
						gap = 2,
						ui.div {
							grow = 1,
							min_w = 0,
							PanelHome.Row {
								id = "session-cost-continue",
								icon = "chat-add",
								label = "Continuar em sessão nova",
								name = "Continuar em sessão nova com o handoff",
								tooltip = "Abre uma sessão nova no mesmo projeto, runtime e modelo, que lê o histórico compactado e segue do último pedido. Se esta sessão andar depois da compactação, volta a Compactar.",
								trail = Badge { "+handoff", tone = "accent", size = "sm" },
								on_click = function()
									open_new(chat)
								end,
							},
						},
						(function(): Node
							local picked = ui.use_state(nil :: string?)
							local function device_of(): string?
								local rec = zeron.context_of("session", chat)
								return if type(rec) == "table" and type(rec.device) == "string" then rec.device else nil
							end
							return Dropdown {
								value = picked,
								width = 240,
								placement = { side = "bottom", align = "end", offset = 4 },
								label = "Escolher modelo favorito para o handoff",
								loading = function(): boolean
									local k = fav_key(device_of())
									local list = (fav_cache:get() or {})[k]
									return (fav_busy:get() or {})[k] == true and (list == nil or #list == 0)
								end,
								on_open = function()
									load_favorites(device_of())
								end,
								items = function(): { Dropdown.Item }
									local k = fav_key(device_of())
									local raw = (fav_cache:get() or {})[k] or {}
									local list: { Dropdown.Item } = {}
									for _, f in raw do
										table.insert(list, {
											value = f.key,
											label = f.label,
											hint = f.hint,
											mark = HARNESS_MARKS[f.harness],
										})
									end
									return list
								end,
								empty = function()
									return {
										title = "Nenhum favorito ativo",
										hint = "Favorite modelos com ★ no seletor de modelos do Zeron",
									}
								end,
								on_choose = function(chosen_key: string)
									picked:set(nil)
									local k = fav_key(device_of())
									for _, f in (fav_cache:peek() or {})[k] or {} do
										if f.key == chosen_key then
											open_new(chat, f)
											return
										end
									end
								end,
								trigger = function(menu: Dropdown.Menu): Node
									return IconButton {
										id = "session-cost-continue-models",
										icon = "alt-arrow-down",
										size = "sm",
										tone = "quiet",
										label = "Continuar em outro modelo favorito",
										tooltip = "Escolher modelo favorito (★) para abrir o handoff",
										lit = function(): boolean
											return menu.open:get()
										end,
										on_click = menu.toggle,
									}
								end,
							}
						end)(),
					},
				},
				error = ui.column {
					w_full = true,
					Note {
						id = "session-cost-error",
						lead = Glyph("danger-triangle", "$zeron.tone.danger.ink"),
						text = job_error,
						color = "$zeron.tone.danger.ink",
					},
					PanelHome.Row {
						id = "session-cost-retry",
						icon = "restart",
						label = "Tentar de novo",
						on_click = function()
							local job = jobs:peek()[chat]
							set_job(chat, nil)
							if job and job.action == "open" then
								open_new(chat, job.target)
							else
								prepare(chat)
							end
						end,
					},
					-- Erro de chave (faltando, recusada): direto para a configuração do plugin.
					ui.show(function(): boolean
						local text = string.lower(job_error())
						return string.find(text, "chave", 1, true) ~= nil
							or string.find(text, "openrouter", 1, true) ~= nil
							or string.find(text, "401", 1, true) ~= nil
					end, PanelHome.Row {
						id = "session-cost-key",
						icon = "settings",
						label = "Configurar a chave do OpenRouter",
						on_click = open_key_settings,
					}),
				},
			}),
			ui.div { w_full = true, h = 1, bg = "$border.subtle" },
		})
	end,
}
