#!/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node
import { execFile, spawn } from "node:child_process";
import { createInterface } from "node:readline";

const dialog = `
on run argv
    set choice to display dialog (item 1 of argv) with title "Zeron · Codex Computer Use" buttons {"Negar", "Permitir"} default button 1 cancel button 1 giving up after 45
    if not (gave up of choice) and (button returned of choice is "Permitir") then return "accept"
end run`;

const server = spawn(process.execPath, process.argv.slice(2), { stdio: ["pipe", "pipe", "inherit"] });
const prompts = new AbortController();
let localForms = false;

function ask({ id, params }) {
    const meta = params?._meta;
    const app = meta?.tool_params?.app;
    const schema = params?.requestedSchema;
    const reply = result => {
        if (server.stdin.writable) server.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    };
    if (meta?.connector_id !== "computer-use" || meta.codex_approval_kind !== "mcp_tool_call" ||
        typeof app !== "string" || !app.trim() || typeof params.message !== "string" || !params.message.trim() ||
        schema?.type !== "object" || !schema.properties || Object.keys(schema.properties).length || schema.required?.length) {
        return reply({ action: "cancel" });
    }

    const message = [params.message, app, meta.subtitle].filter(Boolean).join("\n\n");
    execFile("/usr/bin/osascript", ["-e", dialog, "--", message], { signal: prompts.signal }, (error, stdout) => {
        reply(!error && stdout.trim() === "accept" ? { action: "accept", content: {} } : { action: "cancel" });
    });
}

const client = createInterface({ input: process.stdin });
client.on("line", line => {
    const request = JSON.parse(line);
    if (request.method === "initialize") {
        const caps = request.params.capabilities;
        const elicit = caps.elicitation;
        localForms = !elicit || (!elicit.form && Object.keys(elicit).length > 0);
        if (localForms) {
            caps.elicitation = { ...elicit, form: {} };
            line = JSON.stringify(request);
        }
    }
    server.stdin.write(line + "\n");
});

createInterface({ input: server.stdout }).on("line", line => {
    if (localForms) {
        const request = JSON.parse(line);
        if (request.method === "elicitation/create" && (request.params?.mode ?? "form") === "form") {
            return ask(request);
        }
    }
    process.stdout.write(line + "\n");
});

client.on("close", () => {
    prompts.abort();
    server.stdin.end();
});
server.on("close", code => {
    prompts.abort();
    process.stdin.destroy();
    process.exitCode = code ?? 1;
});
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
    process.on(signal, () => {
        prompts.abort();
        server.kill(signal);
    });
}
