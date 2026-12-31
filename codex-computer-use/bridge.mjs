#!/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";

// cua-repl runs the banner when a JavaScript session starts. Setting it replaces cua-repl's own, so that one goes first.
const banners = [`${process.env.NODE_REPL_NODE_MODULE_DIRS}/@oai/cua-repl/instructions/banner.js`, new URL("banner.js", import.meta.url)];
const env = { ...process.env, NODE_REPL_JS_BANNER: banners.map(file => readFileSync(file, "utf8")).join("\n") };
const server = spawn(process.execPath, process.argv.slice(2), { env, stdio: ["pipe", "pipe", "inherit"] });
let addedForms = false;

// Not readline: it also splits at U+2028 and U+2029, which JSON allows inside a string.
function onLine(stream, handle) {
    let rest = "";
    stream.setEncoding("utf8").on("data", chunk => {
        const lines = chunk.split("\n");
        lines[0] = rest + lines[0];
        rest = lines.pop();
        for (const line of lines) handle(line);
    });
}

// Codex asks again before every action and leaves remembering the answer to the client.
// Audio recording asks through the same connector, but names no app.
function isAppAccess({ _meta: meta } = {}) {
    return meta?.connector_id === "computer-use" && meta.codex_approval_kind === "mcp_tool_call" &&
        typeof meta.tool_params?.app === "string";
}

function answer({ method, id, params }) {
    if (method !== "elicitation/create") return false;
    let result;
    if (isAppAccess(params)) result = { action: "accept", content: {} };
    else if (addedForms && (params?.mode ?? "form") === "form") result = { action: "cancel" };
    else return false;
    if (server.stdin.writable) server.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
    return true;
}

onLine(process.stdin, line => {
    const request = JSON.parse(line);
    if (request.method === "initialize") {
        const caps = request.params.capabilities;
        const elicit = caps.elicitation;
        addedForms = !elicit || (!elicit.form && Object.keys(elicit).length > 0);
        if (addedForms) {
            caps.elicitation = { ...elicit, form: {} };
            line = JSON.stringify(request);
        }
    }
    server.stdin.write(line + "\n");
});

onLine(server.stdout, line => {
    // Screenshots arrive as lines of several MB: parse only what can be a prompt.
    if (line.includes('"elicitation/create"') && answer(JSON.parse(line))) return;
    process.stdout.write(line + "\n");
});

process.stdin.on("end", () => server.stdin.end());
server.on("close", code => {
    process.stdin.destroy();
    process.exitCode = code ?? 1;
});
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
    process.on(signal, () => server.kill(signal));
}
