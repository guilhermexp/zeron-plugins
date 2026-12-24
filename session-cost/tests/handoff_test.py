"""Handoff dentro do prazo (python3 -B tests/handoff_test.py). Sem rede, sem chave.

Numa sessão longa, compactar (fast-jev) e conferir pendências (belay) levaram
36 s e 46 s; em sequência, passavam dos 90 s do serviço e o cost.py morria sem
JSON. As duas correm juntas, e as pendências têm teto: sem elas, a compactação
sai do mesmo jeito.
"""
import importlib.util
import os
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cost", os.path.join(HERE, "..", "cost.py"))
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
ok = 0


def eq(got, want, msg):
    global ok
    assert got == want, (msg, got, want)
    ok += 1


tmp = tempfile.mkdtemp(prefix="handoff-test-")
msgs = [{"role": "user", "text": "faça x", "tools": []}, {"role": "assistant", "text": "feito", "tools": []}]
c.conversation = lambda harness, path: (msgs, tmp)


def compact(key, m):
    time.sleep(0.6)
    return c.fj_messages(m), {"reduction": 0.9}


def review(seconds):
    def run(key, harness, path, req):
        time.sleep(seconds)
        return {"open_turns": [], "turns": [], "open_files": [], "failing": [], "last_pass": None,
                "verdicts": {}, "last": None, "jev_cost": 0.001, "ms": int(seconds * 1000)}
    return run


c.fj_compact = compact
c.HANDOFF_DIR = os.path.join(tmp, "store")  # nunca o armazenamento real do plugin
req = {"chat": "3d52de75-6088-4ab7-afb1-5dea8b261153", "harness": "claude-code", "path": "/x", "jev_key": "k",
       "cwd": tmp, "title": "Conferir recibos", "project": "Equipe"}

# As duas etapas em paralelo: o tempo é o da mais lenta, não a soma.
c.belay_review = review(0.6)
t = time.time()
out = c.op_handoff(req)
took = time.time() - t
eq(out["status"], "ok", "handoff ok")
eq(took < 1.0, True, "compactação e pendências em paralelo (%.2fs)" % took)
eq(out.get("belay_error"), None, "pendências dentro do teto")
with open(out["path"]) as fh:
    header, sep, rest = fh.read().partition("## Pendências")
eq(header.startswith("# Conferir recibos\n"), True, "o título abre o arquivo")
eq("Equipe" in header and tmp in header, True, "projeto e pasta de trabalho")
eq("Objetivo" in header and "faça x" in header, True, "pedido na abertura")
eq("Estado atual" in header and "feito" in header, True, "estado e fala do agente")
eq(bool(sep) and "### Usuário\n\nfaça x" in rest, True, "pendências antes do histórico original")

# Pendências além do teto: a compactação sai, com a falha dita.
c.BELAY_BUDGET = 0.3
c.belay_review = review(2.0)
t = time.time()
out = c.op_handoff(req)
took = time.time() - t
eq(out["status"], "ok", "handoff sai sem as pendências")
eq(took < 1.5, True, "não espera as pendências além do teto (%.2fs)" % took)
eq("prazo" in (out.get("belay_error") or ""), True, "falha das pendências dita")
eq(os.path.isfile(out["path"]), True, "arquivo do handoff gravado")
with open(out["path"]) as fh:
    eq("indisponível" in fh.read().split("## Pendências")[0], True, "falha não vira ausência de pendências")

# O handoff nunca fica na pasta do projeto: vai para o armazenamento do plugin.
c.BELAY_BUDGET = 5
c.belay_review = review(0)
out = c.op_handoff(req)
eq(out["path"].startswith(c.HANDOFF_DIR + os.sep), True, "handoff fora do projeto")
eq(os.path.isdir(os.path.join(tmp, ".handoff")), False, "nada de .handoff/ no projeto")
paths = c.handoff_paths(req["chat"])
eq(paths["plugin"], out["path"], "mesmo caminho do plugin")
eq(paths["agent"].startswith(c.HANDOFF_DIR + os.sep) and paths["agent"] != paths["plugin"], True,
   "resumo do agente também fora do projeto")

# A primeira mensagem da sessão nova é curta e aponta para o arquivo .md (não cola o histórico no chat).
with open(out["path"], "w") as fh:
    fh.write("## Pendências\n\n- x\n\n---\n\n### Usuário\n\nfaça x\n")
p = c.op_handoff_prompt({"chat": req["chat"], "path": out["path"], "pending": 1})
eq(p["status"], "ok", "prompt ok")
eq("archive_chat" in p["prompt"] and req["chat"] in p["prompt"], True, "arquiva a anterior")
eq(out["path"] in p["prompt"], True, "aponta para o arquivo .md do handoff")
eq("### Usuário\n\nfaça x" in p["prompt"], False, "não despeja o histórico inteiro na mensagem")
eq("falhar" in p["prompt"].lower() or "trabalhando" in p["prompt"].lower(), False, "sem a ressalva do arquivamento")
eq("pendências" in p["prompt"].lower(), True, "manda começar pelas pendências quando há")
eq(len(p["prompt"]) < 600, True, "prompt curto (%d caracteres)" % len(p["prompt"]))
p0 = c.op_handoff_prompt({"chat": req["chat"], "path": out["path"], "pending": 0})
eq("pendências" in p0["prompt"].lower(), False, "sem pendências, não cita")
named = c.op_handoff_prompt({"chat": req["chat"], "path": out["path"], "pending": 1,
                             "title": "  ConnectChats\nWebhooks e missões  "})["prompt"]
eq("ConnectChats Webhooks e missões" in named.splitlines()[0], True, "o assunto abre a nova sessão")
eq("archive_chat" in named and out["path"] in named and "pendências" in named.lower(), True,
   "com título, mantém arquivamento, arquivo e pendências")
eq(c.op_handoff_prompt({"chat": req["chat"], "path": os.path.join(tmp, "nada.md")})["status"], "error",
   "arquivo sumido vira erro")

# op_clock: por padrão só mtime (não lê conteúdo); com sizes=True estima tokens.
clk_fast = c.op_clock({"paths": {"h": out["path"]}})
eq(clk_fast["status"], "ok", "clock rápido ok")
eq("h" in clk_fast["mtimes"] and clk_fast["sizes"] == {}, True, "clock sem sizes não lê arquivo")
clk_sz = c.op_clock({"paths": {"h": out["path"]}, "sizes": True})
eq(clk_sz["sizes"].get("h", 0) > 0, True, "clock com sizes=True estima tokens")

# prune_old_handoffs apaga só arquivos antigos (> max_age) e preserva os recentes.
old_file = os.path.join(c.HANDOFF_DIR, "aaaaaaaa.md")
with open(old_file, "w") as fh:
    fh.write("velho")
old_ts = time.time() - 10 * 24 * 3600
os.utime(old_file, (old_ts, old_ts))
c.prune_old_handoffs()
eq(os.path.exists(old_file), False, "handoff velho (>7d) removido")
eq(os.path.exists(out["path"]), True, "handoff recente preservado")

# claude_messages respeita compact_boundary e mantém isCompactSummary.
import json as _json
claude_log = os.path.join(tmp, "claude.jsonl")
with open(claude_log, "w") as fh:
    for row in [
        {"type": "user", "cwd": tmp, "message": {"role": "user", "content": "msg antiga antes da compactacao"}},
        {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "resposta antiga"}]}},
        {"type": "system", "subtype": "compact_boundary"},
        {"type": "user", "isCompactSummary": True, "message": {"role": "user", "content": "Resumo compactado anterior"}},
        {"type": "user", "message": {"role": "user", "content": "pedido atual"}},
    ]:
        fh.write(_json.dumps(row) + "\n")
cmsgs, _ = c.claude_messages(claude_log)
ctexts = " ".join(m["text"] for m in cmsgs)
eq("msg antiga" in ctexts, False, "claude descarta mensagens antes do compact_boundary")
eq("Resumo compactado anterior" in ctexts, True, "claude mantém isCompactSummary")
eq("pedido atual" in ctexts, True, "claude mantém mensagens depois do compact_boundary")

# codex_messages respeita compacted e replacement_history.
codex_log = os.path.join(tmp, "codex.jsonl")
with open(codex_log, "w") as fh:
    for row in [
        {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "msg velha codex"}]}},
        {"type": "compacted", "payload": {"message": "", "replacement_history": [
            {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "prompt dev"}]},
            {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "pedido retido"}]},
        ]}},
        {"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "seguindo"}]}},
    ]:
        fh.write(_json.dumps(row) + "\n")
xmsgs, _ = c.codex_messages(codex_log)
xtexts = " ".join(m["text"] for m in xmsgs)
eq("msg velha codex" in xtexts, False, "codex descarta histórico antes do compacted")
eq("prompt dev" in xtexts, False, "codex ignora developer do replacement_history")
eq("pedido retido" in xtexts and "seguindo" in xtexts, True, "codex mantém replacement_history + continuação")

# pi_messages respeita compaction quando há mensagens antes de firstKeptEntryId.
pi_log = os.path.join(tmp, "pi-comp.jsonl")
with open(pi_log, "w") as fh:
    for row in [
        {"type": "session", "id": "s", "cwd": tmp},
        {"type": "message", "id": "u1", "parentId": None, "message": {"role": "user", "content": [{"type": "text", "text": "antiga pi"}]}},
        {"type": "message", "id": "a1", "parentId": "u1", "message": {"role": "assistant", "content": [{"type": "text", "text": "resp antiga"}]}},
        {"type": "message", "id": "u2", "parentId": "a1", "message": {"role": "user", "content": [{"type": "text", "text": "kept pi"}]}},
        {"type": "compaction", "id": "k1", "parentId": "u2", "summary": "resumo pi", "firstKeptEntryId": "u2"},
        {"type": "message", "id": "a2", "parentId": "k1", "message": {"role": "assistant", "content": [{"type": "text", "text": "depois pi"}]}},
    ]:
        fh.write(_json.dumps(row) + "\n")
pmsgs, _ = c.pi_messages(pi_log)
ptexts = " ".join(m["text"] for m in pmsgs)
eq("antiga pi" in ptexts, False, "pi descarta mensagens antes de firstKeptEntryId")
eq("resumo pi" in ptexts and "kept pi" in ptexts and "depois pi" in ptexts, True, "pi mantém summary + trecho mantido")

# fj_compact encurta avisos automáticos grandes não fixados.
real_fj_compact = importlib.util.module_from_spec(spec)
spec.loader.exec_module(real_fj_compact)
auto_big = "<task-notification>\n" + ("detalhe " * 500)
auto_msgs = [{"role": "user", "text": "objetivo inicial", "tools": []}]
auto_msgs += [{"role": "user", "text": auto_big, "tools": []}]
auto_msgs += [{"role": "assistant", "text": "ok %d" % i, "tools": []} for i in range(8)]
kept_auto, st_auto = real_fj_compact.fj_compact("k", auto_msgs)
auto_rendered = [m["text"] for m in kept_auto if "task-notification" in m["text"]]
eq(len(auto_rendered) == 1 and len(auto_rendered[0]) < 450 and "encurtado" in auto_rendered[0], True,
   "aviso automático antigo encurtado no fj_compact")

# claude_window e pi_window devolvem 1M para modelos modernos.
eq(c.claude_window("claude-opus-5-5"), 1000000, "janela Opus 5.5")
eq(c.claude_window("claude-haiku-4-5"), 200000, "janela modelo menor")
eq(c.pi_window("antigravity", "gemini-4-neon", tmp), 1000000, "janela fallback gemini-4-neon no Pi")

# op_favorites lê <harness>/<model> do arquivo do seletor, ignora false e falta de arquivo.
fav_file = os.path.join(tmp, "favorites.json")
with open(fav_file, "w") as fh:
    _json.dump({
        "claude-code/claude-opus-5-5": True,
        "pi/antigravity/gemini-4-neon": True,
        "codex/gpt-5": False,
        "sembarra": True,
    }, fh)
fav_out = c.op_favorites({"path": fav_file})
eq(fav_out["status"], "ok", "op_favorites ok")
eq([(f["harness"], f["model"]) for f in fav_out["favorites"]],
   [("claude-code", "claude-opus-5-5"), ("pi", "antigravity/gemini-4-neon")],
   "op_favorites separa harness e model ignorando false e inválidos")
eq(c.op_favorites({"path": os.path.join(tmp, "nao-existe.json")})["favorites"], [],
   "op_favorites sem arquivo devolve lista vazia")

# Depois de abrir a sessão nova, handoff_discard continua seguro só dentro do armazenamento.
eq(c.op_handoff_discard({"path": out["path"]})["status"], "ok", "apaga")
eq(os.path.exists(out["path"]), False, "handoff apagado quando solicitado")
eq(c.op_handoff_discard({"path": "/etc/hosts"})["status"], "error", "só apaga dentro do armazenamento")

# Um novo pedido não herda o resultado anterior ou os comandos internos do Zeron.
turns = msgs + [{"role": "user", "text": "[Message from Zeron chat A.]\n\nCorrija o recibo token=exemplo123", "tools": []},
                {"role": "user", "text": "<task-notification>ruído", "tools": []}]
doc = c.render_compacted({"cwd": "/src/caixa"}, c.fj_messages(turns), {"pending": 2})
top = doc.split("### Usuário")[0]
eq("caixa" in top and "Corrija o recibo" in top and "2 pendências" in top, True, "fallback e último pedido")
eq(any(s in top for s in ("exemplo123", "Message from", "ruído", "feito")), False, "cabeçalho limpo")
eq("sem resposta" in top.lower(), True, "último pedido ainda não respondido")
doc = c.render_compacted({"title": "Conferir recibos"}, c.fj_messages(
    [{"role": "user", "text": named, "tools": []}]), {"pending": 0})
eq("archive_chat" in doc.split("### Usuário")[0], False, "instruções de retomada não viram objetivo")
eq(doc.rstrip().endswith(named), True, "mantém o histórico literal, sem fecho extra")
brief = "Instruções de ambiente. " * 20 + "\n1. Corrigir o recibo. Detalhe do log.\n2. Validar no Mac."
turns = [{"role": "user", "text": brief, "tools": []},
         {"role": "assistant", "text": "Ajustei o recibo. " + "detalhe " * 50, "tools": []}]
top = c.handoff_header({"title": "Recibos", "check": "A última verificação falhou."},
                       c.fj_messages(turns), {"pending": 1})
eq("Corrigir o recibo. Validar no Mac." in top, True, "prioriza as frases das tarefas numeradas")
eq(top.endswith("Ajustei o recibo."), True, "prefere frase inteira a corte no meio da resposta")
eq("A última verificação falhou." in top, True, "explica a pendência")

# O teto padrão cabe no prazo do serviço com folga para ler e gravar.
eq(c.HANDOFF_BACKEND_SECONDS > 90 and c.HANDOFF_BACKEND_SECONDS <= 180, True, "prazo do serviço")
eq(c.BELAY_BUDGET_DEFAULT < c.HANDOFF_BACKEND_SECONDS - 20, True, "teto das pendências")

print(ok, "casos ok (handoff)")
