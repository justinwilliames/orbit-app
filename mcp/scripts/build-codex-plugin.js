import fs from "node:fs";
import path from "node:path";

const root = process.cwd();
const mcpbBuild = path.join(root, ".mcpb-build");
const template = path.join(root, "codex-plugin", "orbit");
const installer = path.join(root, "codex-installer");
const buildRoot = path.join(root, ".codex-build");
const pluginRoot = path.join(buildRoot, "plugins", "orbit");
const packageVersion = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8")).version;

if (!fs.existsSync(path.join(mcpbBuild, "server", "index.js"))) {
  throw new Error(".mcpb-build is missing. Run npm run build:extension before npm run build:codex.");
}

fs.rmSync(buildRoot, { recursive: true, force: true });
fs.mkdirSync(pluginRoot, { recursive: true });
fs.cpSync(mcpbBuild, pluginRoot, { recursive: true, force: true });
fs.cpSync(template, pluginRoot, { recursive: true, force: true });

const pluginManifestPath = path.join(pluginRoot, ".codex-plugin", "plugin.json");
const pluginManifest = JSON.parse(fs.readFileSync(pluginManifestPath, "utf8"));
pluginManifest.version = packageVersion;
fs.writeFileSync(pluginManifestPath, `${JSON.stringify(pluginManifest, null, 2)}\n`);

for (const file of ["install.mjs", "install.sh", "install.ps1", "README.md"]) {
  fs.copyFileSync(path.join(installer, file), path.join(buildRoot, file));
}
fs.chmodSync(path.join(buildRoot, "install.sh"), 0o755);

const marketplaceDir = path.join(buildRoot, ".agents", "plugins");
fs.mkdirSync(marketplaceDir, { recursive: true });
fs.writeFileSync(
  path.join(marketplaceDir, "marketplace.json"),
  `${JSON.stringify({
    name: "orbit",
    interface: { displayName: "Orbit MCP" },
    plugins: [{
      name: "orbit",
      source: { source: "local", path: "./plugins/orbit" },
      policy: { installation: "AVAILABLE", authentication: "ON_INSTALL" },
      category: "Productivity",
    }],
  }, null, 2)}\n`,
);

process.stdout.write(`${JSON.stringify({ status: "ok", version: packageVersion, build_dir: buildRoot }, null, 2)}\n`);
