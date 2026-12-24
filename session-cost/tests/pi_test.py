"""Leitor do Pi (python3 -B tests/pi_test.py). Sem rede, sem chave; tudo sintético.

O Pi grava cada sessão em ~/.pi/agent/sessions/<cwd>/<iso>_<sessionId>.jsonl, em
árvore (id/parentId); o diário do Zeron diz qual sessão é de cada chat
(evento `sessionStarted` com harness "pi").
"""
import importlib.util
import json
import os
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cost", os.path.join(HERE, "..", "cost.py"))
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
ok = 0


def eq(got, want, msg):
    global ok
    assert got == want, (msg, got, want)
    ok += 1


def write_jsonl(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        for r in rows:
            fh.write(json.dumps(r) + "\n")


def usage(inp, out, read, write=0):
    return {"input": inp, "output": out, "cacheRead": read, "cacheWrite": write,
            "totalTokens": inp + out + read + write, "cost": {"total": 0.01}}


def msg(id_, parent, role, content, **extra):
    m = {"role": role, "content": content}
    m.update(extra)
    return {"type": "message", "id": id_, "parentId": parent, "timestamp": "2026-12-02T10:00:%02dZ" % (len(id_) % 60),
            "message": m}


tmp = tempfile.mkdtemp(prefix="pi-test-")
pi_dir = os.path.join(tmp, "pi")
zeron_dir = os.path.join(tmp, "zeron")
SID = "11111111-2222-3333-4444-555555555555"
CHAT = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

session = os.path.join(pi_dir, "sessions", "--Users-x-proj--", "2026-12-02T10-00-00-000Z_%s.jsonl" % SID)
write_jsonl(session, [
    {"type": "session", "version": 3, "id": SID, "timestamp": "2026-12-02T10:00:00Z", "cwd": "/Users/x/proj"},
    {"type": "model_change", "id": "m1", "parentId": None, "provider": "openai-codex", "modelId": "gpt-6.2-sol"},
    msg("u1", "m1", "user", [{"type": "text", "text": "rode os testes e corrija"}]),
    msg("a1", "u1", "assistant", [{"type": "toolCall", "id": "c1", "name": "bash",
                                   "arguments": {"command": "pytest -q"}}],
        provider="openai-codex", model="gpt-6.2-sol", usage=usage(1000, 50, 20000), stopReason="toolUse"),
    msg("r1", "a1", "toolResult", [{"type": "text", "text": "1 failed"}], toolCallId="c1", toolName="bash",
        isError=True),
    # Ramo abandonado (o usuário voltou atrás): não conta.
    msg("x1", "r1", "assistant", [{"type": "text", "text": "ramo velho"}],
        provider="openai-codex", model="gpt-6.2-sol", usage=usage(9, 9, 999999), stopReason="stop"),
    {"type": "compaction", "id": "k1", "parentId": "r1", "summary": "resumo", "firstKeptEntryId": "u1",
     "tokensBefore": 233909},
    {"type": "model_change", "id": "m2", "parentId": "k1", "provider": "alibaba-plan", "modelId": "qwen4-max"},
    msg("a2", "m2", "assistant", [{"type": "toolCall", "id": "c2", "name": "edit",
                                   "arguments": {"path": "/Users/x/proj/a.py", "oldText": "a", "newText": "b"}}],
        provider="alibaba-plan", model="qwen4-max", usage=usage(3000, 100, 40000, 500), stopReason="toolUse"),
    msg("r2", "a2", "toolResult", [{"type": "text", "text": "ok"}], toolCallId="c2", toolName="edit", isError=False),
    msg("a3", "r2", "assistant", [{"type": "text", "text": "Corrigido."}],
        provider="alibaba-plan", model="qwen4-max", usage=usage(2000, 80, 45000), stopReason="stop"),
    # Chamada que deu erro: vem zerada e não vale como contexto.
    msg("a4", "a3", "assistant", [], provider="alibaba-plan", model="qwen4-max", usage=usage(0, 0, 0),
        stopReason="error"),
])
with open(os.path.join(pi_dir, "models-store.json"), "w") as fh:
    json.dump({"openai-codex": {"models": [{"id": "gpt-6.2-sol", "contextWindow": 500000}]}}, fh)
with open(os.path.join(pi_dir, "alibaba-plan-models.cache.json"), "w") as fh:
    json.dump({"models": [{"id": "qwen4-max", "contextWindow": 262144}]}, fh)

journal = os.path.join(zeron_dir, "orgs", "o", "u", "journals", CHAT + ".jsonl")
write_jsonl(journal, [
    {"seq": 1, "event": {"type": "sessionStarted", "harness": "codex", "sessionId": "outro"}},
    {"seq": 2, "event": {"type": "message", "text": "sessionStarted aparece no texto"}},
    {"seq": 3, "event": {"type": "sessionStarted", "harness": "pi", "model": "gpt-6.2-sol", "cwd": "/Users/x/proj",
                         "sessionId": SID}},
])

# Chat -> sessão do Pi, pelo último sessionStarted do Pi no diário do chat.
eq(c.pi_for(CHAT, zeron_dir, pi_dir), session, "sessão pelo diário")
eq(c.pi_for("ffffffff-0000-0000-0000-000000000000", zeron_dir, pi_dir), None, "chat sem diário")

# Janela pelo provider e modelo da última chamada.
eq(c.pi_window("alibaba-plan", "qwen4-max", pi_dir), 262144, "janela do alibaba-plan")
eq(c.pi_window("openai-codex", "gpt-6.2-sol", pi_dir), 500000, "janela do models-store")
eq(c.pi_window("vercel-ai-gateway", "nada", pi_dir), None, "janela desconhecida")

st = c.pi_scan(session, pi_dir)
eq(st["harness"], "pi", "runtime")
eq((st["provider"], st["model"]), ("alibaba-plan", "qwen4-max"), "modelo da última chamada válida")
eq(st["context"], 2000 + 45000 + 0, "contexto = input + cacheRead + cacheWrite da última chamada válida")
eq(st["window"], 262144, "janela do modelo atual")
eq(st["compactions"], 1, "compactações do ramo ativo")
eq(st["turns"], 1, "pedidos do usuário")
eq(st["calls"], 3, "chamadas válidas do ramo (sem a abandonada nem a com erro)")
eq((st["ttl"], st["cwd"], st["path"]), (None, "/Users/x/proj", session), "sem validade de cache conhecida")
eq(st["last_call_at"], c.epoch_of("2026-12-02T10:00:02Z"), "última chamada válida")
eq(bool(st["recent"]), True, "custo por chamada para a razão")

# Sem cota: finish(st, None) não calcula semana.
done = c.finish(dict(st), None)
eq((done["week_pct"], done["k"]), (None, None), "sem cota para o Pi")

# Conversa para o handoff (Jev) e eventos para o belay.
msgs, cwd = c.conversation("pi", session)
eq(cwd, "/Users/x/proj", "cwd da conversa")
eq([m["role"] for m in msgs][0], "user", "começa no pedido")
texts = " ".join(m.get("text") or "" for m in msgs)
eq(("ramo velho" in texts, "Corrigido." in texts), (False, True), "só o ramo ativo")
tools = [t for m in msgs for t in (m.get("tools") or [])]
eq([(t["name"], t["error"]) for t in tools], [("bash", True), ("edit", False)], "ferramentas com resultado")

ev = c.session_events("pi", session)
eq(ev[0]["k"], "prompt", "evento do pedido")
shell = next(e for e in ev if e.get("kind") == "shell")
eq((shell["command"], shell["failed"]), ("pytest -q", True), "bash com falha")
mut = next(e for e in ev if e.get("kind") == "mutation")
eq(mut["files"], ["/Users/x/proj/a.py"], "edit é mutação com o arquivo")
eq(ev[-1]["k"], "say", "termina na fala final")

# op_inspect mede o chat Pi pelo diário, sem cota.
orig = (c.ZERON_DIR, c.PI_DIR)
c.ZERON_DIR, c.PI_DIR = zeron_dir, pi_dir
try:
    r = c.op_inspect({"chats": [CHAT], "harness": {CHAT: "pi"}, "calibration": {}})
finally:
    c.ZERON_DIR, c.PI_DIR = orig
info = r["chats"].get(CHAT) or {}
eq((info.get("harness"), info.get("context"), info.get("week_pct")), ("pi", 47000, None), "inspect do chat Pi")
eq(info.get("nonread") is not None, True, "medição completa para o painel")

print(ok, "casos ok (Pi)")
