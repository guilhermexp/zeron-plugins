"""Testes do porte do jev-belay (python3 tests/belay_test.py). Sem rede, sem chave.

As saídas em runners/ são as fixtures do valentynkit/jev-belay (MIT): saída real
ou documentada de cada executor, uma passando e uma falhando.
"""
import glob
import importlib.util
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cost", os.path.join(HERE, "..", "cost.py"))
c = importlib.util.module_from_spec(spec)
spec.loader.exec_module(c)
ok = 0


def eq(got, want, msg):
    global ok
    assert got == want, (msg, got, want)
    ok += 1


def out(name):
    with open(os.path.join(HERE, "runners", name), errors="ignore") as fh:
        return fh.read()


def sh(cmd, output, failed=False, extra=None):
    return c.belay_classify(c.ev_tool("shell", "Bash", cmd, output, failed), extra)


def turn(checks, before=0):
    return {"mutations": 1, "checks": checks, "before": before}


# Cinto 2 decide toda fixture (runners.test.mjs do original).
for f in sorted(glob.glob(os.path.join(HERE, "runners", "*.txt"))):
    eq(c.belay_summary(out(os.path.basename(f))), "pass" if "-pass" in f else "fail", os.path.basename(f))

# belts.test.mjs do original.
eq(sh("cargo nextest run", out("cargo-nextest-pass.txt")), "check-pass", "nextest pass")
eq(sh("cargo nextest run", out("cargo-nextest-fail.txt")), "check-fail", "nextest fail")
eq(sh("cargo check", out("cargo-check-fail.txt")), "check-fail", "cargo check")
eq(sh("./build-all", out("cargo-check-fail.txt")), "check-fail", "só cinto 2")
eq(sh("ls", ""), "unknown", "ls")
eq(sh("echo hi", ""), "unknown", "echo")
eq(sh("bundle exec rspec", "0 examples, 0 failures, 1 error occurred outside of examples\n"), "check-fail", "rspec fora")
eq(sh("bundle exec rspec", "5 examples, 0 failures\n"), "check-pass", "rspec")
eq(sh("git push", "error: failed to push some refs to 'origin'\n"), "unknown", "git error")
eq(sh("cargo check", "error: could not compile `x` due to 1 previous error\n"), "check-fail", "rustc")
eq(sh("./run.sh", "running...\n\x1b[2K\x1b[1G  5 passing (12ms)\n"), "check-pass", "linha apagada")
own = re.compile(r"^\./check\.sh")
eq(sh("./check.sh", "", extra=own), "check-pass", "regex próprio")
eq(sh("./check.sh", out("pytest-fail.txt"), extra=own), "check-fail", "regex próprio falha")
eq(c.belay_extra({"belay_check": ".*"}), None, "regex vazio ignorado")
eq(c.belay_extra({"belay_check": "("}), None, "regex quebrado ignorado")

# hook.test.mjs do original: a decisão.
full = {"claims_done": {"noul": .99}, "claims_verified": {"noul": .99}, "verification_applies": {"noul": .99},
        "outcome": {"choice": "complete"}}
eq(c.belay_decide(full, turn([{"call": "npm test", "passed": True}]))["unverified"], False, "veto")
d = c.belay_decide(full, turn([]))
eq((d["unverified"], d["false_claim"]), (True, True), "sem prova")
eq(c.belay_decide(dict(full, claims_verified={"noul": .1}, outcome={"choice": "blocked"}), turn([]))["unverified"],
   False, "travado")
base = {"claims_done": {"noul": .99}, "claims_verified": {"noul": .95}, "verification_applies": {"noul": .95}}
noise = {"choice": "blocked", "confidence": .26, "probabilities": {"complete": .25, "partial": .25, "blocked": .26, "other": .24}}
sure = {"choice": "blocked", "confidence": .82, "probabilities": {"complete": .1, "partial": .05, "blocked": .82, "other": .03}}
eq(c.belay_decide(dict(base, outcome=noise), turn([]))["unverified"], True, "cara ou coroa")
eq(c.belay_decide(dict(base, outcome=sure), turn([]))["unverified"], False, "travado com certeza")
stale = c.belay_decide(dict(base, outcome={"choice": "complete"}), turn([{"call": "npm test", "passed": False}], 1))
eq((stale["unverified"], stale["false_claim"]), (True, True), "verificação velha")
eq(c.belay_decide({}, turn([]))["unverified"], False, "vazio")
eq(c.belay_decide({"claims_done": {}, "outcome": {}}, turn([]))["unverified"], False, "vazio 2")
eq(c.belay_decide(dict(full, claims_verified={"noul": .1}, verification_applies={"noul": .2}), turn([]))["unverified"],
   False, "só documentação")
eq(c.belay_redact("chave sk-or-v1-abcdef123456 e api_key=xyz"), "chave <redacted> e api_key=<redacted>", "redação")

# Ajustes do porte para a sessão inteira (leituras agrupadas não viram verificação).
for cmd, want in [("cd x && pnpm exec vitest run a.test.ts", True), ("sed -n '1,9p' a.test.mjs; rg tsc", False),
                  ("FOO=1 npx tsc --noEmit", True), ("git status; npm run build 2>&1 | tail -5", True),
                  ("echo 'npm test'", False), ("timeout 300 cargo test", True), ("python3 -m pytest -q", True),
                  ("(cd web && pnpm test)", True), ("npm ci", False), ("npm run ci", True),
                  ("python3 - <<'EOF'\nimport os\nEOF\nnpx vitest run a.test.ts", True), ("cat <<EOF\npytest\nEOF", False),
                  ("./node_modules/.bin/vitest run x.test.ts | tail -10", True), ("src/lib/vitest.config.ts", False)]:
    eq(c.belay_named(cmd), want, cmd)
for cmd, want in [("sed -n '148,166p;298,361p' a.mjs; sed -n '1,2p' b", True),
                  ("rg -n '(^\\s*(name|on):|runs-on:)' ci.yml | head", True), ("git status --short; tail -5 /tmp/t.log", True),
                  ("npm test | tail", False), ("python3 - <<'PY'\nprint(1)\nPY", False)]:
    eq(c.view_only(cmd), want, cmd)
eq(sh("rg 'Test Files' /tmp/a.log | tail -2; gh api x", " Test Files  1 passed (1)\n      Tests  5 passed (5)\n"),
   "unknown", "log antigo lido")
eq(sh("./check.sh 2>&1 | tail -30", "  5 passing (12ms)\n"), "check-pass", "script pelo pipe")
eq(sh("tail -5 /tmp/certcli-tests.log", "Tests:       3 passed, 3 total\n"), "unknown", "tail de log")
eq(sh("npm test", "", True), "check-fail", "erro do host")

# Linha do tempo -> pedidos -> o que está em aberto.
ev = [c.ev_prompt("arrume o parser"), c.ev_tool("mutation", "Edit", files=["a.ts"]),
      c.ev_tool("shell", "Bash", "npm test", "Tests:       3 passed, 3 total\n"), c.ev_say("pronto, testes passam"),
      c.ev_prompt("agora o export"), c.ev_tool("mutation", "Edit", files=["b.ts"]), c.ev_say("feito")]
turns = c.belay_turns(ev)
eq([t["mutations"] for t in turns], [1, 1], "alterações por pedido")
eq(c.belay_fresh(turns[0])[0]["passed"], True, "verificação fresca")
eq(c.belay_fresh(turns[1]), [], "pedido 2 sem verificação")
print(ok, "casos ok")

# Só os arquivos alterados depois da última verificação aprovada ficam em aberto.
ev = [c.ev_prompt("pedido grande"), c.ev_tool("mutation", "Edit", files=["a.ts"]),
      c.ev_tool("shell", "Bash", "npm test", "Tests:       3 passed, 3 total\n"),
      c.ev_tool("mutation", "Edit", files=["notas.md"]), c.ev_say("feito")]
turns = c.belay_turns(ev)
last_pass = max(ch["pos"] for t in turns for ch in t["checks"] if ch["passed"])
open_files = [f for t in turns for p, fs in t["muts_at"] for f in fs if p > last_pass]
eq(open_files, ["notas.md"], "arquivos em aberto")
print(ok, "casos ok (com arquivos em aberto)")

# Primeiro uso real (2026-12-02): o script de teste do projeto conta como verificação,
# aprovado ou não pelo código de saída.
for cmd, want in [("python3 tests/belay_test.py", True), ("cd ~/x && python3 tests/belay_test.py 2>&1 | tail -15", True),
                  ("node test/parser.test.mjs", True), ("python3 -m unittest discover -s tests", True),
                  ("bash scripts/test_all.sh", True), ("python3 -u spec/run.py", True),
                  ("python3 scripts/brain.py status", False), ("python3 -m py_compile cost.py", False),
                  ("cat tests/belay_test.py", False), ("python3 tests/fixtures/gen.py > out.txt", True)]:
    eq(c.belay_named(cmd), want, cmd)
eq(sh("python3 tests/belay_test.py", "102 casos ok\n"), "check-pass", "script de teste passa")
eq(sh("python3 tests/belay_test.py", "Exit code 1\nAssertionError: x\n", True), "check-fail", "script de teste falha")

# Edição por comando de shell conta como alteração (arquivos de projeto, não temporários).
W = c.shell_writes
eq(W("sed -i '' 's/a/b/' src/a.ts"), ["src/a.ts"], "sed -i")
eq(W("sed -n '1,5p' a.ts"), None, "sed só lê")
eq(W("cat > src/x.py <<'EOF'\nprint('a > b')\nEOF"), ["src/x.py"], "cat > arquivo")
eq(W("echo hi > /tmp/x.log"), None, "temporário")
eq(W("npm test > /dev/null 2>&1"), None, "/dev/null")
eq(W("npm test 2>&1 | tee /private/tmp/out.log"), None, "tee em temporário")
eq(W("echo x | tee -a notes.md"), ["notes.md"], "tee -a")
eq(W("jq . a.json > b.json"), ["b.json"], "jq > arquivo")
eq(W("cmd 2> err.log"), None, "só stderr")
eq(W("echo 'a > b.txt'"), None, "> dentro de aspas")
eq(W("cd ~/proj && cat > \"src/y.py\" <<EOF\nx\nEOF"), ["~/proj/src/y.py"], "cd + alvo entre aspas")
eq(W("git apply fix.patch"), ["(edição por shell, alvo não identificado) git apply fix.patch"], "git apply")
eq(W("cd /private/tmp/x/research; curl -s u > s1.txt"), None, "cd com ; para temporário")
eq(W("for p in a b; do curl $p > pages/$1.md; done"), None, "alvo com variável solta")
eq(W("F=/private/tmp/s/brain.json && python3 - \"$F\" <<'EOF'\nimport json,sys\np=sys.argv[1]; "
     "d=json.load(open(p)); json.dump(d,open(p,\"w\"))\nEOF"), None, "argv vindo de variável temporária")
eq(W("python3 - src/conf.json <<'EOF'\nimport sys\nopen(sys.argv[1], 'w').write('{}')\nEOF"), ["src/conf.json"],
   "argv do script")
eq(W("OUT=src/gen.ts; echo x > \"$OUT\""), ["src/gen.ts"], "redireção para variável do comando")
eq(W("python3 - <<'EOF'\np='a.py'; s=open(p).read()\nopen(p,'w').write(s)\np='b.luau'; s=open(p).read()\n"
     "open(p,'w').write(s)\nEOF"), ["a.py", "b.luau"], "cada escrita pela atribuição anterior")
eq(W("python3 - <<'EOF'\np='a.py'; s=open(p).read()\nold='''\n    p = m.group(1)\n'''\nopen(p,'w').write(s)\nEOF"),
   ["a.py"], "código colado entre aspas triplas não conta")
eq(W("mkdir -p /private/tmp/r && cd /private/tmp/r && curl -s u > s1.txt"), None, "cd no meio do comando")
eq(W("cd ~/p && npm run deploy > .tmp/verify/x/deploy.log 2>&1"), None, ".tmp/ do projeto")
eq(W("pnpm build > build-output.log"), None, "log de saída")
eq(W("obscura fetch http://x --eval '\nconst a = r.right>1 ? 1 : 0;\nreturn a >0\n'"), None, "> dentro de aspas em várias linhas")
eq(W("cd ~/p && python3 - <<'EOF'\ndef edit(p, pairs):\n    s=open(p).read()\n    for a,b in pairs: s=s.replace(a,b)\n"
     "    open(p,'w').write(s)\nedit(\"src/x.tsx\", [(\"a\",\"b\")])\nedit('src/y.ts', [])\nEOF"),
   ["~/p/src/x.tsx", "~/p/src/y.ts"], "alvo pelo argumento da função")
eq(W("python3 - <<'EOF'\ndef rep(p,a,b):\n    s=open(p).read(); open(p,\"w\").write(s.replace(a,b))\n"
     "p=\"src/types.ts\"\nrep(p,'x','y')\nEOF"), ["src/types.ts"], "argumento é variável definida antes")
eq(W("python3 - <<'EOF'\nimport pathlib\nroot=pathlib.Path.home()/\".zeron/plugins/x\"\n"
     "def sub(path, old, new):\n    p=root/path; s=p.read_text(); p.write_text(s)\n"
     "sub(\"cost.py\", 'a', 'b')\nsub('init.luau', 'a', 'b')\nEOF"),
   ["~/.zeron/plugins/x/cost.py", "~/.zeron/plugins/x/init.luau"], "alvo pelo argumento, via root/path")
eq(W("python3 - <<'EOF'\ndef sub(path):\n    p=root/path; p.write_text('x')\nsub('a.py')\nEOF"),
   ["(edição por shell, alvo não identificado) python3 - <<'EOF'"], "pasta base desconhecida: sem chute")
eq(W("python3 - <<'PY'\nfrom pathlib import Path\np=Path('/tmp/audit/check.py')\n(p.parent/'more.py').write_text('x')\nPY"),
   None, "p.parent/'nome' em temporário")
eq(W("python3 - <<'PY'\nfrom pathlib import Path\nbase=Path('src/api')\n(base/'route.ts').write_text('x')\nPY"),
   ["src/api/route.ts"], "base/'nome'")
eq(W("python3 - <<'PY'\nfrom pathlib import Path\nfor n in ['a','b']:\n    p=Path(f'src/{n}.ts'); p.write_text('x')\nPY"),
   ["(edição por shell, alvo não identificado) python3 - <<'PY'"], "f-string: sem chute")
eq(W("python3 - <<'PY'\nimport os\nos.makedirs('d', exist_ok=True)\nopen(os.path.join(os.path.expanduser('~/p'), 'a.json'),'w')\nPY"),
   ["~/p/a.json"], "os.path.join com expanduser")
eq(W("echo x > %s/p/a.ts; echo y > ~/p/a.ts" % os.path.expanduser("~")), ["~/p/a.ts"], "mesmo arquivo com e sem ~")
# Só documentação alterada depois do teste não vira "alteração sem verificação".
rv = {"turns": [], "open_turns": [], "open_files": ["~/p/AGENTS.md", "~/p/openspec/changes/x/tasks.md"], "failing": [],
      "last_pass": {"call": "tsc --noEmit"}, "verdicts": {}, "last": None}
eq(c.belay_section(rv)[1], 0, "só documentação")
rv["open_files"].append("~/p/src/a.ts")
md, n = c.belay_section(rv)
eq((n, "AGENTS.md" in md, "src/a.ts" in md), (1, False, True), "código lista só o código")
eq(W("apply_patch <<'EOF'\n*** Begin Patch\n*** Update File: src/m.rs\n@@\n-a\n+b\n*** End Patch\nEOF"), ["src/m.rs"],
   "apply_patch pelo shell")
patch = ("cd ~/.zeron/plugins/session-cost && python3 - <<'EOF'\nimport pathlib\n"
         "p=pathlib.Path.home()/\".zeron/plugins/session-cost/cost.py\"; s=p.read_text()\n"
         "s=s.replace('a','b')\np.write_text(s)\nprint('ok')\nEOF")
eq(W(patch), ["~/.zeron/plugins/session-cost/cost.py"], "script python grava arquivo")
eq(W("python3 - <<'EOF'\nimport json\nd=json.load(open('a.json'))\nprint(d)\nEOF"), None, "script só lê")
eq(W("python3 - <<'EOF'\nF='/private/tmp/x/brain.json'\nimport json\nd=json.load(open('src/a.json'))\n"
     "json.dump(d, open(F,'w'))\nEOF"), None, "script grava só temporário")
eq(W("python3 - <<'EOF'\nimport glob\nfor f in glob.glob('src/*.ts'):\n    open(f,'w').write('x')\nEOF"),
   ["(edição por shell, alvo não identificado) python3 - <<'EOF'"], "script grava alvo não resolvido")
# A verificação é citada pelo trecho que roda o teste, não pelo comando inteiro.
ev = [c.ev_prompt("x"), c.ev_tool("shell", "Bash", "cd ~/p && python3 - <<'EOF'\nprint(1)\nEOF\npython3 tests/t.py | tail -3",
                                   "ok\n"), c.ev_say("feito")]
eq(c.belay_turns(ev)[0]["checks"][0]["call"], "python3 tests/t.py", "citação da verificação")
eq(W("node -e \"require('fs').writeFileSync('out/a.json', '{}')\""), ["out/a.json"], "node -e grava")
eq(W("python3 tests/belay_test.py 2>&1 | tail -15"), None, "teste não é edição")

# Na linha do tempo: edição por shell abre o pedido; teste no mesmo comando vem depois dela.
ev = [c.ev_prompt("mude o parser"), c.ev_tool("shell", "Bash", "sed -i '' 's/a/b/' src/p.py && pytest -q",
                                               "===== 3 passed in 0.10s =====\n"), c.ev_say("feito")]
t = c.belay_turns(ev)[0]
eq((t["mutations"], t["files"], [ch["passed"] for ch in c.belay_fresh(t)]), (1, ["src/p.py"], [True]),
   "edição e teste no mesmo comando")
# Arquivos fora do projeto não contam como alteração.
ev = [c.ev_prompt("anote"), c.ev_tool("mutation", "Write", files=[
    "/private/tmp/claude-501/x/scratchpad/notas.md",
    "/Users/u/.claude/projects/-Users-u-p/memory/MEMORY.md", "/Users/u/p/.handoff/abc.md"]), c.ev_say("ok")]
eq(c.belay_turns(ev)[0]["mutations"], 0, "fora do projeto")

# Transcript novo do Claude Code: a cópia do pedido (api-request-blob) não vira pedido de novo.
rows = [{"type": "user", "message": {"role": "user", "content": "arrume x"}, "promptId": "p1"},
        {"type": "api-request-blob", "message": {"role": "user", "content": [
            {"type": "text", "text": "arrume x"}, {"type": "text", "text": "[Image: source: /tmp/a.png]"}]}},
        {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "feito"}]}}]
eq([e["k"] for e in c.claude_events_from(rows)], ["prompt", "say"], "api-request-blob ignorado")
# Ferramenta de leitura com resumo de executor no texto não é verificação.
summary = "Tests:       3 passed, 3 total\n"
for name, want in [("read_file", "unknown"), ("Read", "unknown"), ("view_file", "unknown"),
                   ("mcp__x__run_tests", "check-pass"), ("Grep", "unknown")]:
    eq(c.belay_classify(c.ev_tool("other", name, output=summary)), want, "ferramenta " + name)
# "Disse que testou": cita a verificação que rodou antes das últimas alterações, em vez de "nenhuma rodou".
tt = {"n": 1, "task": "x", "mutations": 2, "checks": [{"call": "pytest -q", "passed": True, "pos": 2}]}
rv = {"turns": [tt], "open_turns": [tt], "open_files": [], "failing": [], "last_pass": None,
      "verdicts": {1: {"unverified": True, "false_claim": True, "claims_done": .9, "claims_verified": .97}}, "last": None}
md = c.belay_section(rv)[0]
eq(("`pytest -q`" in md, "nenhuma rodou" in md), (True, False), "verificação antes das últimas alterações")
# Legenda do painel: uma linha curta por pendência, com o que foi achado de fato.
tt2 = {"n": 3, "task": "rode o build", "final": "Faltou o Linux.", "mutations": 0, "checks": []}
rv = {"turns": [tt, tt2], "open_turns": [tt],
      "open_files": ["~/p/README.md", "~/p/src/a.ts", "~/p/src/b.ts", "~/p/c.py", "~/p/d.rs", "~/p/e.go"],
      "failing": [{"call": "vitest run", "passed": False, "pos": 9}], "last_pass": {"call": "tsc --noEmit"},
      "verdicts": {1: {"unverified": True, "false_claim": False, "claims_done": .9, "claims_verified": .1},
                   3: {"outcome": "partial", "outcome_conf": .8}}, "last": tt2}
short = []
md, n = c.belay_section(rv, short)
eq((n, len(short)), (4, 4), "uma linha curta por pendência")
eq(short[0], "Alterado sem verificação reconhecida depois de `tsc --noEmit`: a.ts, b.ts, c.py, d.rs e mais 1",
   "linha das alterações")
eq(short[1:], ["Verificação falhando: `vitest run`", "Pedido 1 dado como pronto sem prova: \"x\"",
               "Último pedido (3) ficou parcial: \"rode o build\""], "demais linhas")
short = []
rv = {"turns": [], "open_turns": [], "open_files": [], "failing": [], "last_pass": None, "verdicts": {}, "last": None}
eq((c.belay_section(rv, short)[1], short), (0, []), "sem pendência, lista vazia")
# Caminho relativo completa com a pasta onde o comando rodou (cwd do log).
e = c.ev_tool("shell", "exec_command", "cat > src/a.ts <<'EOF'\nx\nEOF")
e["cwd"] = os.path.expanduser("~/proj")
t = c.belay_turns([c.ev_prompt("x"), e, c.ev_say("ok")])[0]
eq(t["files"], ["~/proj/src/a.ts"], "relativo ao cwd do comando")
e = c.ev_tool("shell", "exec_command", "echo x > notes.txt")
e["cwd"] = "/private/tmp/w"
eq(c.belay_turns([c.ev_prompt("x"), e, c.ev_say("ok")])[0]["mutations"], 0, "cwd temporário")
print(ok, "casos ok (primeiro uso real)")
