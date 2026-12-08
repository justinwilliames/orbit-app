#!/usr/bin/env node
// toolkit-proxy.mjs: starts Orbit's local engine for one drone toolkit.
//
//   node toolkit-proxy.mjs --toolkit lifecycle          serve MCP on stdio (what Claude Code runs)
//   node toolkit-proxy.mjs --toolkit lifecycle --probe braze
//                                                       run one connector's check, print one JSON line
//
// What it does, in order:
// 1. Reads toolkits.json and connectors.json from its own folder.
// 2. Reads each connector value for this toolkit from the macOS Keychain
//    (service "Orbit Connectors", account "<connector>.<field>") with
//    /usr/bin/security, and puts it in the engine's environment. Values are never
//    written to a file, logged or printed.
// 3. Starts the engine (mcp/server/index.js) with that environment.
// 4. Passes MCP messages through, except that tools/list only shows the
//    toolkit's allow-listed tools and tools/call refuses any other tool.
//
// Test seams (never needed in normal use): ORBIT_ENGINE_ENTRY points at a
// different engine script, PULSAR_SECURITY_BIN at a stand-in for
// /usr/bin/security, ORBIT_TOOLKITS_JSON at a different toolkits file.

import { spawn, spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import readline from "node:readline";

const HERE = path.dirname(fileURLToPath(import.meta.url));

function arg(name) {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
}

function fail(message) {
  process.stderr.write(`[orbit toolkit] ${message}\n`);
  process.exit(2);
}

const toolkitsFile = process.env.ORBIT_TOOLKITS_JSON || path.join(HERE, "toolkits.json");
const connectorsFile = process.env.ORBIT_CONNECTORS_JSON || path.join(HERE, "connectors.json");
const toolkits = JSON.parse(readFileSync(toolkitsFile, "utf8"));
const connectorDoc = JSON.parse(readFileSync(connectorsFile, "utf8"));
const kitId = arg("--toolkit");
const kit = toolkits.toolkits.find((k) => k.id === kitId);
if (!kit) fail(`unknown toolkit: ${kitId}`);
// A toolkit with no tools is a skill pack only. The app never registers it as
// a server, and the proxy refuses to start an engine for it.
if (!Array.isArray(kit.tools) || kit.tools.length === 0) fail(`the ${kit.title} toolkit has no tools, so it has no server`);
const allowed = new Set(kit.tools);
const connectors = connectorDoc.connectors.filter((c) => kit.connectors.includes(c.id));

// Locate the engine: next to the app's Resources (Contents/Resources/engine),
// or the repo's mcp/ folder when run from a checkout.
function engineEntry() {
  if (process.env.ORBIT_ENGINE_ENTRY) return process.env.ORBIT_ENGINE_ENTRY;
  const candidates = [
    path.resolve(HERE, "../../engine", toolkits.engine.entry),
    path.resolve(HERE, "../../../../../..", toolkits.engine.entry),
  ];
  for (const candidate of candidates) {
    try { readFileSync(candidate); return candidate; } catch { /* try the next */ }
  }
  fail("the engine is missing from this Orbit build; reinstall Orbit");
}

function keychainValue(account) {
  const bin = process.env.PULSAR_SECURITY_BIN || "/usr/bin/security";
  const service = connectorDoc.keychainService;
  const out = spawnSync(bin, ["find-generic-password", "-s", service, "-a", account, "-w"], {
    encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
  });
  if (out.status !== 0) return null;
  const value = out.stdout.replace(/\n$/, "");
  return value === "" ? null : value;
}

const secrets = [];
const env = { ...process.env, ORBIT_UPDATE_CHECK: "0", ORBIT_TELEMETRY: "false", ORBIT_CLIENT: "orbit-app" };
for (const connector of connectors) {
  for (const field of connector.fields) {
    delete env[field.env];
    const value = keychainValue(`${connector.id}.${field.key}`);
    if (value == null) continue;
    env[field.env] = value;
    if (field.secret) secrets.push(value);
  }
}
delete env.PULSAR_SECURITY_BIN;

function redact(text) {
  let out = text;
  for (const secret of secrets) if (secret.length >= 4) out = out.split(secret).join("[redacted]");
  return out;
}

const engine = spawn(process.execPath, [engineEntry()], { env, stdio: ["pipe", "pipe", "pipe"] });
engine.stderr.on("data", (chunk) => process.stderr.write(redact(chunk.toString())));

const CONNECT_HINT = "Connect this service in Orbit Settings, Connectors. Never paste a key into chat.";
const pendingLists = new Set();
const pendingCalls = new Set();

function send(target, message) {
  target.write(JSON.stringify(message) + "\n");
}

function fromEngine(message) {
  if (message.id !== undefined && pendingLists.has(message.id)) {
    pendingLists.delete(message.id);
    if (message.result && Array.isArray(message.result.tools)) {
      message.result.tools = message.result.tools.filter((t) => allowed.has(t.name));
    }
  }
  if (message.id !== undefined && pendingCalls.has(message.id)) {
    pendingCalls.delete(message.id);
    const text = JSON.stringify(message.result || {});
    if (/needs_setup|missing credential|not configured/i.test(text) && Array.isArray(message.result?.content)) {
      message.result.content.push({ type: "text", text: CONNECT_HINT });
    }
  }
  return message;
}

function fromClient(message) {
  if (message.method === "tools/list") pendingLists.add(message.id);
  if (message.method === "tools/call") {
    const name = message.params?.name;
    if (!allowed.has(name)) {
      return { reply: { jsonrpc: "2.0", id: message.id, result: { isError: true, content: [{ type: "text", text: `${name} is not part of the ${kit.title} toolkit.` }] } } };
    }
    pendingCalls.add(message.id);
  }
  return { forward: message };
}

function lines(stream, onMessage) {
  readline.createInterface({ input: stream }).on("line", (line) => {
    if (!line.trim()) return;
    let message;
    try { message = JSON.parse(line); } catch { return; }
    onMessage(message);
  });
}

const probe = arg("--probe");
if (probe) {
  const connector = connectorDoc.connectors.find((c) => c.id === probe);
  if (!connector || !connector.test) fail(`no check for connector: ${probe}`);
  const timer = setTimeout(() => { console.log(JSON.stringify({ ok: false, status: "timeout", detail: "The check did not answer in 30 seconds." })); engine.kill(); process.exit(1); }, 30000);
  lines(engine.stdout, (message) => {
    if (message.id === 1) {
      send(engine.stdin, { jsonrpc: "2.0", method: "notifications/initialized" });
      send(engine.stdin, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: connector.test.tool, arguments: connector.test.arguments } });
    } else if (message.id === 2) {
      clearTimeout(timer);
      const text = (message.result?.content || []).map((c) => c.text || "").join("\n");
      let status = "unknown";
      const match = text.match(/"(?:status|code)"\s*:\s*"(ok|needs_setup|auth_failed|permission_denied|rate_limited)"/) || text.match(/"ok"\s*:\s*(true)/);
      if (match) status = match[1] === "true" ? "ok" : match[1];
      if (/"needs_setup"\s*:\s*true/.test(text)) status = "needs_setup";
      if (message.error) status = "error";
      console.log(JSON.stringify({ ok: status === "ok", status, detail: redact(text).slice(0, 400) }));
      engine.kill();
      process.exit(status === "ok" ? 0 : 1);
    }
  });
  send(engine.stdin, { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "orbit-connectors", version: "1" } } });
} else {
  lines(process.stdin, (message) => {
    const { reply, forward } = fromClient(message);
    if (reply) send(process.stdout, reply);
    else send(engine.stdin, forward);
  });
  // Replies are redacted too, so a tool that echoes a key cannot leak it.
  lines(engine.stdout, (message) => send(process.stdout, JSON.parse(redact(JSON.stringify(fromEngine(message))))));
  process.stdin.on("end", () => engine.stdin.end());
  engine.on("exit", (code) => process.exit(code ?? 0));
}
