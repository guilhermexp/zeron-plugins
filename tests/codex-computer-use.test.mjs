import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { createInterface } from "node:readline";
import test from "node:test";

const plugin = resolve(import.meta.dirname, "../codex-computer-use");
const { mcp } = JSON.parse(readFileSync(resolve(plugin, "zeron-plugin.json"), "utf8"));
const options = { timeout: 5000, skip: !existsSync(mcp.env.NODE_REPL_NODE_PATH) && "Requires ChatGPT.app" };
const roots = { listChanged: false };
const request = {
    jsonrpc: "2.0", id: "form", method: "elicitation/create",
    params: { mode: "form", message: "Name?", requestedSchema: { type: "object", properties: { name: { type: "string" } } } },
};

function connect(t, capabilities) {
    const server = `
        require("node:readline").createInterface({ input: process.stdin }).on("line", line => {
            console.log(line);
            if (JSON.parse(line).method === "initialize") console.log(process.argv[1]);
        });
    `;
    const child = spawn(resolve(plugin, mcp.command), ["-e", server, JSON.stringify(request)], { env: mcp.env });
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

test("clients with native forms receive the request and send their own response", options, async t => {
    const capabilities = { roots, elicitation: { form: {} } };
    const { read, send } = connect(t, capabilities);
    assert.deepEqual((await read()).params.capabilities, capabilities);
    assert.deepEqual(await read(), request);
    const reply = { jsonrpc: "2.0", id: request.id, result: { action: "decline" } };
    send(reply);
    assert.deepEqual(await read(), reply);
});
