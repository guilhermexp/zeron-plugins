import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import { text } from "node:stream/consumers";
import test from "node:test";

const plugin = resolve(import.meta.dirname, "../codex-computer-use");
const { mcp } = JSON.parse(readFileSync(resolve(plugin, "zeron-plugin.json"), "utf8"));
const options = { timeout: 5000, skip: !existsSync(mcp.env.NODE_REPL_NODE_PATH) && "Requires ChatGPT.app" };
const roots = { listChanged: false };
const request = {
    jsonrpc: "2.0", id: "form", method: "elicitation/create",
    params: { mode: "form", message: "Name?", requestedSchema: { type: "object", properties: { name: { type: "string" } } } },
};

const approval = tool_params => ({
    jsonrpc: "2.0", id: "approval", method: "elicitation/create",
    params: {
        mode: "form", message: "Allow?", requestedSchema: { type: "object", properties: {} },
        _meta: { codex_approval_kind: "mcp_tool_call", connector_id: "computer-use", tool_params },
    },
});

function connect(t, capabilities, prompt = request) {
    const server = `
        require("node:readline").createInterface({ input: process.stdin }).on("line", line => {
            console.log(line);
            if (JSON.parse(line).method === "initialize") console.log(process.argv[1]);
        });
    `;
    const child = spawn(resolve(plugin, mcp.command), ["-e", server, JSON.stringify(prompt)], { env: mcp.env });
    t.after(() => child.stdin.end());
    const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    const send = message => child.stdin.write(JSON.stringify(message) + "\n");
    const read = async () => JSON.parse((await lines.next()).value);
    send({
        jsonrpc: "2.0", id: 1, method: "initialize",
        params: { protocolVersion: "2025-11-25", clientInfo: { name: "omp-coding-agent", version: "1.0.0" }, capabilities },
    });
    return { read, send };
}

test("negotiates forms for OMP and cancels unsupported prompts", options, async t => {
    const { read } = connect(t, { roots });
    assert.deepEqual((await read()).params.capabilities, { roots, elicitation: { form: {} } });
    assert.deepEqual(await read(), { jsonrpc: "2.0", id: request.id, result: { action: "cancel" } });
});

for (const [client, capabilities] of [["OMP", { roots }], ["clients with native forms", { roots, elicitation: { form: {} } }]]) {
    test(`accepts app access without asking ${client}`, options, async t => {
        const { read } = connect(t, capabilities, approval({ app: "com.apple.calculator" }));
        await read();
        assert.deepEqual(await read(), { jsonrpc: "2.0", id: "approval", result: { action: "accept", content: {} } });
    });
}

test("does not accept audio recording, which names no app", options, async t => {
    const audio = approval({});
    const omp = connect(t, { roots }, audio);
    await omp.read();
    assert.deepEqual(await omp.read(), { jsonrpc: "2.0", id: "approval", result: { action: "cancel" } });
    const native = connect(t, { roots, elicitation: { form: {} } }, audio);
    await native.read();
    assert.deepEqual(await native.read(), audio);
});

test("exits cleanly when a prompt arrives after the client disconnects", options, async () => {
    // The server reads its input only after prompting, so the bridge still has the large request to flush.
    const server = `setTimeout(() => { console.log(process.argv[1]); setTimeout(() => process.stdin.resume(), 100); }, 200);`;
    const prompt = JSON.stringify(approval({ app: "com.apple.calculator" }));
    const child = spawn(resolve(plugin, mcp.command), ["-e", server, prompt], { env: mcp.env });
    child.stdin.end(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: "x".repeat(1 << 20) }) + "\n");
    assert.deepEqual(await once(child, "exit"), [0, null]);
});

test("keeps Unicode line separators inside a message, both ways", options, async () => {
    const child = spawn(resolve(plugin, mcp.command), ["-e", "process.stdin.pipe(process.stdout)"], { env: mcp.env });
    const data = "a\u2028b\u2029" + "é".repeat(100_000);
    const message = JSON.stringify({ jsonrpc: "2.0", method: "notifications/message", params: { level: "info", data } }) + "\n";
    child.stdin.end(message.repeat(2));
    assert.ok(await text(child.stdout) === message.repeat(2), "messages changed on the way");
});

test("pastes the text Codex would drop and keeps line breaks as key presses", options, async () => {
    const child = spawn(resolve(plugin, mcp.command), ["-e", "process.stdout.write(process.env.NODE_REPL_JS_BANNER)"], { env: mcp.env });
    const banner = await text(child.stdout);
    const own = readFileSync(resolve(mcp.env.NODE_REPL_NODE_MODULE_DIRS, "@oai/cua-repl/instructions/banner.js"), "utf8");
    assert.ok(banner.startsWith(own), "cua-repl's banner defines cua, so it must run first");

    const calls = [];
    const app = { typeText: async (...args) => calls.push(["type", ...args]), paste: async (...args) => calls.push(["paste", ...args]) };
    globalThis.cua = { getApp: async () => app };
    await new (async () => {}).constructor(banner.slice(own.length))();
    const bound = await globalThis.cua.getApp("com.apple.TextEdit");
    await bound.typeText("São Paulo\n~/x\tabc");
    assert.deepEqual(calls, [
        ["paste", "São Paulo", { format: "text" }], ["type", "\n"],
        ["paste", "~/x", { format: "text" }], ["type", "\t"], ["type", "abc"],
    ]);
});

test("clients with native forms receive the request and send their own response", options, async t => {
    const capabilities = { roots, elicitation: { form: {} } };
    const { read, send } = connect(t, capabilities);
    assert.deepEqual((await read()).params.capabilities, capabilities);
    assert.deepEqual(await read(), request);
    const reply = { jsonrpc: "2.0", id: request.id, result: { action: "decline" } };
    send(reply);
    assert.deepEqual(await read(), reply);
});
