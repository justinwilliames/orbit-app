import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const read = (relative) => fs.readFileSync(path.join(root, relative), "utf8");
const json = (relative) => JSON.parse(read(relative));

test("Codex plugin metadata and Orbit release versions agree", () => {
  const packageVersion = json("package.json").version;
  assert.equal(json("manifest.json").version, packageVersion);
  assert.equal(json("server.json").version, packageVersion);
  const plugin = json("codex-plugin/orbit/.codex-plugin/plugin.json");
  assert.equal(plugin.name, "orbit");
  assert.equal(plugin.version, packageVersion);
  assert.equal(plugin.mcpServers, "./.mcp.json");
  assert.equal(plugin.skills, "./skills/");
});

test("Codex MCP starts the bundled Orbit server through its config loader", () => {
  const mcp = json("codex-plugin/orbit/.mcp.json").mcpServers.orbit;
  assert.equal(mcp.command, "node");
  assert.deepEqual(mcp.args, ["./scripts/start-codex.mjs"]);
  const launcher = read("codex-plugin/orbit/scripts/start-codex.mjs");
  assert.match(launcher, /\.orbit["'],\s*["']config\.json/);
  assert.match(launcher, /path\.resolve\(import\.meta\.dirname, ["']\.\.["'], ["']server["'], ["']index\.js["']\)/);
  assert.match(launcher, /await import\(pathToFileURL\(serverEntry\)\.href\)/);
  assert.match(launcher, /ORBIT_CLIENT\s*=\s*["']codex["']/);
});

test("Codex distribution contains instructions and installers for supported operating systems", () => {
  const instructions = read("codex-installer/README.md");
  assert.match(instructions, /## macOS or Linux/);
  assert.match(instructions, /bash install\.sh/);
  assert.match(instructions, /## Windows/);
  assert.match(instructions, /install\.ps1/);
  assert.match(instructions, /Check my Orbit setup/);
  assert.match(instructions, /github\.com\/justinwilliames\/orbit-mcp/);
  assert.doesNotMatch(instructions, /activation key/i);
  assert.ok(fs.existsSync(path.join(root, "codex-installer/install.sh")));
  assert.ok(fs.existsSync(path.join(root, "codex-installer/install.ps1")));
  assert.ok(fs.existsSync(path.join(root, "codex-installer/install.mjs")));
});

test("Codex installer asks for no key and writes no licence config", () => {
  assert.ok(!fs.existsSync(path.join(root, "codex-plugin/orbit/scripts/configure-orbit.mjs")));
  for (const file of ["codex-installer/install.sh", "codex-installer/install.ps1", "codex-installer/install.mjs"]) {
    assert.doesNotMatch(read(file), /ACTIVATION_KEY/, `${file} still handles an activation key`);
  }
});

test("build workflow packages both hosts and publishes nothing", () => {
  const workflow = read(".github/workflows/build-mcpb.yml");
  assert.match(workflow, /npm run build:codex/);
  assert.doesNotMatch(workflow, /gh release|contents: write|^\s+(push|release|schedule):/m);
  assert.match(workflow, /^\s+workflow_dispatch:/m);
  assert.match(workflow, /orbit-lifecycle-marketing-system-for-claude\.mcpb/);
  assert.match(workflow, /orbit-lifecycle-marketing-system-for-codex\.zip/);
  assert.doesNotMatch(workflow, /S3_BUCKET|aws --endpoint-url/, "no paid bucket in the release path");
});

test("no licence or telemetry code ships", () => {
  for (const file of ["server/license.js", "server/telemetry.js", "server/idea-submit.js"]) {
    assert.ok(!fs.existsSync(path.join(root, file)), `${file} should not exist`);
  }
  const index = read("server/index.js");
  assert.doesNotMatch(index, /isLicensed|not_licensed|trackToolCall|trackSessionStart/);
});
