"""De onde vem a chave do OpenRouter (python3 -B tests/key_test.py). Sem rede.

A configuração do plugin mostra a origem da chave em uso e só os 4 últimos
caracteres: a chave inteira nunca sai do cost.py.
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


tmp = tempfile.mkdtemp(prefix="key-test-")
c.KEY_FILE = os.path.join(tmp, "openrouter.key")
os.environ.pop("OPENROUTER_API_KEY", None)

r = c.op_key_status({"jev_key": ""})
eq((r["status"], r["source"], r["tail"]), ("ok", None, None), "sem chave")

with open(c.KEY_FILE, "w") as fh:
    fh.write("sk-or-v1-ARQUIVO-1234\n")
r = c.op_key_status({"jev_key": ""})
eq((r["source"], r["tail"], r["file"]), ("file", "1234", c.KEY_FILE), "chave do arquivo")

os.environ["OPENROUTER_API_KEY"] = "sk-or-v1-AMBIENTE-5678"
r = c.op_key_status({"jev_key": "  "})
eq((r["source"], r["tail"]), ("env", "5678", ), "ambiente antes do arquivo")

r = c.op_key_status({"jev_key": "sk-or-v1-CONFIG-9abc"})
eq((r["source"], r["tail"]), ("setting", "9abc"), "configuração do plugin vence")
eq("CONFIG" in json.dumps(r) or "AMBIENTE" in json.dumps(r), False, "a chave inteira não sai")

# A mesma ordem que o Jev usa de fato.
eq(c.jev_key({"jev_key": "sk-or-v1-CONFIG-9abc"}), "sk-or-v1-CONFIG-9abc", "jev_key segue a configuração")
os.environ.pop("OPENROUTER_API_KEY")
eq(c.jev_key({}), "sk-or-v1-ARQUIVO-1234", "jev_key cai no arquivo")

print(ok, "casos ok (chave)")
