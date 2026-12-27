--!strict
local zeron = require("./zeron")("mermaid-paper")
local page = require("./page")
local PanelHome = require("@ds/panel_home")
local EmptyState = require("@ds/empty_state")

type Diagram = { source: string, revision: number, updated: number }
type Drawing = { ok: boolean, kind: string, error: string?, w: number?, h: number? }

local diagrams = zeron.store("diagrams", {})
local panelBackground = zeron.store("panelBackground", false)
local results: { [string]: Drawing } = {}
local title = "Mermaid Paper"
local icon = "git-branch"
local example = [=[
flowchart LR
  A([Pedido]) --> B{Em estoque?}
  B -->|Sim| C[Separar itens]
  B -->|Não| D[Avisar cliente]
  C --> E([Enviar])
  style A fill:#e8a324
  style E fill:#149675
]=]

local function open(session: string)
	ui.invoke("plugin.mermaid-paper.open_tab", {
		session = session,
		kind = "paper",
		title = title,
		icon = icon,
		data = { key = "paper", session = session },
	})
end

local function save(session: string, source: string): Diagram
	local all = table.clone(diagrams:peek())
	local previous = all[session]
	local diagram = {
		source = source,
		revision = if previous then previous.revision + 1 else 1,
		updated = os.time(),
	}
	all[session] = diagram
	results[session] = nil
	diagrams:set(all)
	return diagram
end

local function preview(session: string, diagram: Diagram): Node
	local dark = string.find(ui.theme.kind(), "dark", 1, true) ~= nil
	local ink = ui.theme.get("text.primary")
	local fields = {
		SOURCE = string.gsub(ui.json.encode(diagram.source), "<", "\\u003c"),
		REV = tostring(diagram.revision),
		PANEL = tostring(panelBackground:peek() == true),
		SCHEME = if dark then "dark" else "light",
		INK = if type(ink) == "string" and string.match(ink, "^#%x+$") then ink else "CanvasText",
	}
	return ui.webview {
		w_full = true,
		h_full = true,
		transparent = true,
		html = string.gsub(page, "@@(%u+)@@", fields),
		base_url = "https://cdn.jsdelivr.net/",
		messages = true,
		on_message = function(event: any, _origin: string, main: boolean)
			local current = diagrams:peek()[session]
			if not main or type(event) ~= "table" or not current
				or current.revision ~= diagram.revision or event.revision ~= diagram.revision
				or current.source ~= diagram.source then
				return
			end
			if event.kind == "background" and type(event.panel) == "boolean" then
				panelBackground:set(event.panel)
			elseif event.kind == "copy" then
				ui.clipboard.write(diagram.source)
				zeron.toast("Código copiado")
			elseif event.kind == "ok" then
				results[session] = { ok = true, kind = "ok", w = event.w, h = event.h }
			elseif event.kind == "error" then
				results[session] = { ok = false, kind = "error", error = event.error }
			end
		end,
	}
end

zeron.tab("paper", function(tab: any): Node
	local session = tab.data.session
	return ui.presence(function(): string
		local diagram = diagrams:get()[session]
		return if diagram then `{diagram.revision}|{ui.theme.kind()}` else "empty"
	end, function(): Node
		local diagram = diagrams:peek()[session]
		if diagram then
			return preview(session, diagram)
		end
		return EmptyState {
			fill = true,
			size = "sm",
			icon = icon,
			title = "Nenhum diagrama nesta conversa",
			body = "Peça ao agente para desenhar no Mermaid Paper ou abra um exemplo.",
			action = {
				label = "Abrir exemplo",
				on_click = function()
					save(session, example)
				end,
			},
		}
	end, { w_full = true, h_full = true })
end)

zeron.place {
	at = "hook:panel.empty",
	after = function(): Node
		local session = zeron.context("session")
		if not session then
			return ui.div {}
		end
		return PanelHome.Row {
			id = "panel-open-mermaid-paper",
			class = "panel-home-choice",
			icon = icon,
			label = title,
			on_click = function()
				open(session.id)
			end,
		}
	end,
}

local function chat(args: any, call: any): string
	local session = args.session or call.chat
	assert(type(session) == "string" and session ~= "", "Informe o ID da conversa.")
	return session
end

zeron.tool {
	name = "mermaid_set",
	run = function(args: any, call: any)
		local session = chat(args, call)
		assert(type(args.source) == "string" and string.find(args.source, "%S"), "Informe o código Mermaid.")
		local diagram = save(session, args.source)
		open(session)
		return { session = session, ok = true, revision = diagram.revision }
	end,
}

zeron.tool {
	name = "mermaid_get",
	run = function(args: any, call: any)
		local session = chat(args, call)
		local diagram = diagrams:peek()[session]
		if not diagram then
			return { session = session, found = false }
		end
		return {
			session = session,
			found = true,
			source = diagram.source,
			revision = diagram.revision,
			updated = diagram.updated,
			render = results[session],
		}
	end,
}

zeron.tool {
	name = "mermaid_open",
	run = function(args: any, call: any)
		local session = chat(args, call)
		local diagram = diagrams:peek()[session]
		open(session)
		return { session = session, open = true, diagram = diagram ~= nil, revision = diagram and diagram.revision }
	end,
}

zeron.tool {
	name = "mermaid_clear",
	run = function(args: any, call: any)
		local session = chat(args, call)
		local all = table.clone(diagrams:peek())
		all[session] = nil
		results[session] = nil
		diagrams:set(all)
		return { session = session, cleared = true }
	end,
}
