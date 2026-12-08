import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const packageRoot = path.dirname(fileURLToPath(import.meta.url));
const sourcePlugin = path.join(packageRoot, "plugins", "orbit");
const userHome = os.homedir();
const pluginsRoot = path.join(userHome, "plugins");
const destinationPlugin = path.join(pluginsRoot, "orbit");
const marketplacePath = path.join(userHome, ".agents", "plugins", "marketplace.json");
const orbitHome = path.join(userHome, ".orbit");
const backupRoot = path.join(orbitHome, "backups");

if (!fs.existsSync(path.join(sourcePlugin, ".codex-plugin", "plugin.json"))) {
  throw new Error(`Orbit plugin files are missing from ${sourcePlugin}. Extract the complete ZIP and try again.`);
}

fs.mkdirSync(pluginsRoot, { recursive: true });
const temporaryPlugin = path.join(pluginsRoot, `.orbit-install-${process.pid}`);
fs.rmSync(temporaryPlugin, { recursive: true, force: true });
fs.cpSync(sourcePlugin, temporaryPlugin, { recursive: true, force: true });

if (fs.existsSync(destinationPlugin)) {
  fs.mkdirSync(backupRoot, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");
  fs.renameSync(destinationPlugin, path.join(backupRoot, `codex-plugin-${stamp}`));
}
fs.renameSync(temporaryPlugin, destinationPlugin);

let marketplace = {
  name: "personal",
  interface: { displayName: "Personal" },
  plugins: [],
};
if (fs.existsSync(marketplacePath)) {
  marketplace = JSON.parse(fs.readFileSync(marketplacePath, "utf8"));
}
if (!marketplace || typeof marketplace !== "object" || Array.isArray(marketplace)) {
  throw new Error(`${marketplacePath} is not a valid marketplace object.`);
}
if (!/^[A-Za-z0-9_-]+$/.test(marketplace.name ?? "")) {
  throw new Error(`${marketplacePath} has an invalid marketplace name.`);
}
if (!Array.isArray(marketplace.plugins)) marketplace.plugins = [];
if (!marketplace.interface || typeof marketplace.interface !== "object") {
  marketplace.interface = { displayName: "Personal" };
}

const entry = {
  name: "orbit",
  source: { source: "local", path: "./plugins/orbit" },
  policy: { installation: "AVAILABLE", authentication: "ON_INSTALL" },
  category: "Productivity",
};
const existingIndex = marketplace.plugins.findIndex((plugin) => plugin?.name === "orbit");
if (existingIndex >= 0) marketplace.plugins[existingIndex] = entry;
else marketplace.plugins.push(entry);

fs.mkdirSync(path.dirname(marketplacePath), { recursive: true });
fs.writeFileSync(marketplacePath, `${JSON.stringify(marketplace, null, 2)}\n`);

const codex = process.env.ORBIT_CODEX_CLI || "codex";
const install = spawnSync(codex, ["plugin", "add", `orbit@${marketplace.name}`], {
  stdio: "inherit",
});
if (install.error) {
  process.stderr.write(
    `Orbit's files were installed, but Codex could not be started (${install.error.message}).\n` +
    `Run: codex plugin add orbit@${marketplace.name}\n`,
  );
  process.exit(1);
}
if (install.status !== 0) process.exit(install.status ?? 1);

process.stdout.write(
  "\nOrbit is installed for Codex. Restart the ChatGPT desktop app, open a new Codex task, and ask: Check my Orbit setup.\n",
);
