--!strict

local zeron = require("./zeron")("quick-compact")
local context_usage = require("@ds/context_usage")
local HoverCard = require("@ds/hover_card")
local progress = require("@ds/progress")
local locale = require("@ds/locale")
local Button = require("@ds/button")
local Icon = require("@ds/icon")

local chat_session = ui.shared("chat.session", nil :: any)

local function tone(f: number): progress.Tone
	return if f >= 0.9 then "danger" elseif f >= 0.75 then "warning" else "neutral"
end

zeron.place {
	at = "#composer-context",
	replace = function(): Node
		local ctx = zeron.context("session")
		local ctx_id = if type(ctx) == "table" and type(ctx.id) == "string" and ctx.id ~= "" then ctx.id else nil
		local sending = ui.use_state(false)

		local function live_session(): any
			local live = chat_session:get()
			if type(live) ~= "table" then
				return nil
			end
			if ctx_id ~= nil and type(live.id) == "string" and live.id ~= "" and live.id ~= ctx_id then
				return nil
			end
			return live
		end

		local function target_chat(): string?
			if ctx_id ~= nil then
				return ctx_id
			end
			local live = chat_session:peek()
			if type(live) == "table" and type(live.id) == "string" and live.id ~= "" then
				return live.id
			end
			return nil
		end

		local function usage(): context_usage.Usage?
			local live = live_session()
			if not live or (live.context_tokens == nil and live.context_window == nil) then
				return nil
			end
			return { tokens = live.context_tokens, window = live.context_window }
		end

		local function fraction(): number?
			return context_usage.fraction(usage())
		end

		local function ring_fraction(): number
			return fraction() or 0
		end

		local function known(): boolean
			return fraction() ~= nil
		end

		local function is_compacting(): boolean
			if sending:get() then
				return true
			end
			local live = live_session()
			if live and live.state == "compacting" then
				return true
			end
			local cid = ctx_id or (if live and type(live.id) == "string" and live.id ~= "" then live.id else nil)
			if cid ~= nil then
				local s = zeron.context_of("session", cid)
				if type(s) == "table" and s.status == "compacting" then
					return true
				end
			end
			return false
		end

		local function compact()
			if sending:peek() then
				return
			end
			local cid = target_chat()
			if cid == nil then
				return
			end
			sending:set(true)
			local ok, res = pcall(zeron.send_message, { chat = cid, text = "/compact" })
			if not ok then
				sending:set(false)
				zeron.toast("Falha ao iniciar compactação: " .. tostring(res))
				return
			end
			if type(res) == "table" and type(res.after) == "function" then
				res:after(function()
					sending:set(false)
				end, function(err: any)
					sending:set(false)
					local msg = if type(err) == "table" and err.message then tostring(err.message) else tostring(err)
					zeron.toast("Falha ao iniciar compactação: " .. msg)
				end)
			else
				sending:set(false)
			end
		end

		local card = HoverCard.Card {
			id = "quick-compact-card",
			w = 248,
			p = "$space.1",
			gap = 0,
			ui.row {
				h = "$zeron.menu.heading",
				px = "$space.2",
				gap = "$space.2",
				items = "center",
				ui.text {
					locale.t("ds.composer.context.heading"),
					grow = 1,
					text_size = "$font.size.xs",
					weight = "$font.weight.medium",
					color = "$text.tertiary",
				},
				ui.show(known, ui.text {
					function(): string
						return locale.s("ds.composer.context.percent", { n = math.floor((fraction() or 0) * 100 + 0.5) })
					end,
					tabular = true,
					text_size = "$font.size.xs",
					weight = "$font.weight.medium",
					color = function(): string
						return context_usage.ink(fraction() or 0)
					end,
				}),
			},
			ui.column {
				px = "$space.2",
				pt = "$space.1",
				pb = "$space.2",
				gap = "$space.2",
				ui.show(known, progress.ProgressBar {
					value = fraction,
					size = "thin",
					w_full = true,
					label = locale.t("ds.composer.context.heading"),
					tone = function(): progress.Tone
						return tone(fraction() or 0)
					end,
				}),
				ui.column {
					gap = "$zeron.space.hair",
					ui.text {
						function(): string
							return (context_usage.lines(usage()))
						end,
						id = "quick-compact-used",
						tabular = true,
						text_size = "$font.size.sm",
						line_height = "$font.line.sm",
						weight = "$font.weight.medium",
						color = "$text.primary",
					},
					ui.show(function(): boolean
						local _, second = context_usage.lines(usage())
						return second ~= nil
					end, ui.text {
						function(): string
							local _, second = context_usage.lines(usage())
							return second or ""
						end,
						id = "quick-compact-left",
						tabular = true,
						text_size = "$font.size.sm",
						line_height = "$font.line.sm",
						color = "$text.tertiary",
					}),
				},
			},
			ui.div {
				w_full = true,
				h = 1,
				bg = "$border.subtle",
			},
			ui.row {
				w_full = true,
				p = "$space.1",
				pt = "$space.2",
				Button {
					id = "quick-compact-btn",
					tone = "secondary",
					size = "xs",
					w_full = true,
					disabled = function(): boolean
						return is_compacting() or target_chat() == nil
					end,
					on_click = compact,
					Icon { name = "archive-minimalistic" :: any, size = 12, color = "$text.secondary" },
					ui.text {
						function(): string
							return if is_compacting() then "Compactando…" else "Compactar"
						end,
						literal = true,
						text_size = "$font.size.sm",
						weight = "$font.weight.medium",
						color = "$text.primary",
					},
				},
			},
		}

		return ui.row {
			id = "quick-compact-context",
			h = 24,
			px = "$zeron.space.tight",
			items = "center",
			rounded = "$radius.lg",
			hover = { bg = "$hover" },
			focusable = true,
			cursor = "pointer",
			label = locale.t("ds.composer.context_used"),
			tooltip = card,
			tooltip_interactive = true,
			tooltip_placement = { side = "top", align = "end", offset = 8 },
			tooltip_delay = 150,
			context_usage.Ring { fraction = ring_fraction },
		}
	end,
}
