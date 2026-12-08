import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";

const configPath = process.env.ORBIT_CONFIG_PATH
  ? path.resolve(process.env.ORBIT_CONFIG_PATH)
  : path.join(os.homedir(), ".orbit", "config.json");

try {
  const raw = fs.readFileSync(configPath, "utf8");
  const config = JSON.parse(raw);
  if (config && typeof config === "object" && !Array.isArray(config)) {
    for (const [key, value] of Object.entries(config)) {
      if (!key.startsWith("ORBIT_") || process.env[key] !== undefined) continue;
      if (["string", "number", "boolean"].includes(typeof value)) {
        process.env[key] = String(value);
      }
    }
  }
} catch (error) {
  if (error?.code !== "ENOENT") {
    process.stderr.write(`[Orbit] Could not read ${configPath}: ${error.message}\n`);
  }
}

process.env.ORBIT_CLIENT = "codex";

const serverEntry = path.resolve(import.meta.dirname, "..", "server", "index.js");
await import(pathToFileURL(serverEntry).href);
