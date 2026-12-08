/** Period snapshots. Written once, hashed, never changed; a restatement is a new version. */
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { EspApiError } from "../esp/errors.js";

const ID = /^[a-z0-9-]{1,160}-[0-9a-f]{10}-v\d{1,6}$/;

function dirOf(config) {
  if (!config?.defaultOutputDir) throw new EspApiError({ code: "esp_error", detail: "No output folder is configured." });
  return path.join(config.defaultOutputDir, "reports", "snapshots");
}

function canonical(v) {
  if (Array.isArray(v)) return `[${v.map(canonical).join(",")}]`;
  if (v && typeof v === "object") {
    return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonical(v[k])}`).join(",")}}`;
  }
  return JSON.stringify(v ?? null);
}
const sha = (v) => createHash("sha256").update(canonical(v)).digest("hex");

const rowKey = (r) => JSON.stringify([
  r.scope, r.step?.id ?? null, r.variant?.id ?? null, r.channel, r.period.start, r.period.end, r.currency,
]);

/** Numbers and identity only: when it was pulled is not part of what it says. */
function numbersOf(rows) {
  return rows.map((r) => ({
    key: rowKey(r),
    metrics: Object.fromEntries(Object.entries(r.metrics).map(([m, c]) => [m, [c.value, c.status]])),
  })).sort((a, b) => (a.key < b.key ? -1 : 1));
}

function changes(before, after) {
  const was = new Map(numbersOf(before).map((r) => [r.key, r.metrics]));
  const is = new Map(numbersOf(after).map((r) => [r.key, r.metrics]));
  const out = [];
  for (const [key, metrics] of is) {
    if (!was.has(key)) { out.push({ row: JSON.parse(key), change: "row added" }); continue; }
    for (const [m, [value]] of Object.entries(metrics)) {
      const [old] = was.get(key)[m] ?? [null];
      if (old !== value) out.push({ row: JSON.parse(key), metric: m, before: old, after: value });
    }
  }
  for (const key of was.keys()) if (!is.has(key)) out.push({ row: JSON.parse(key), change: "row removed" });
  return out;
}

export function readSnapshot(config, id) {
  if (!ID.test(String(id))) throw new EspApiError({ code: "not_found", detail: "Not a snapshot id." });
  const file = path.join(dirOf(config), `${id}.json`);
  if (!fs.existsSync(file)) throw new EspApiError({ code: "not_found", detail: `No snapshot ${id}.` });
  const { sha256, ...body } = JSON.parse(fs.readFileSync(file, "utf8"));
  if (sha(body) !== sha256) {
    throw new EspApiError({ code: "esp_error", detail: `Snapshot ${id} was altered after it was saved. Its hash does not match, so it is not used.` });
  }
  return { ...body, sha256, file };
}

export function listSnapshots(config) {
  const dir = dirOf(config);
  if (!fs.existsSync(dir)) return [];
  return fs.readdirSync(dir).map((f) => f.replace(/\.json$/, "")).filter((id) => ID.test(id)).sort().map((id) => {
    try {
      const s = readSnapshot(config, id);
      return { id, version: s.version, saved_at: s.saved_at, identity: s.identity, rows: s.rows.length, changes: s.changes.length };
    } catch (err) {
      return { id, error: err.message };
    }
  });
}

export function saveSnapshot(config, { rows, provenance, warnings, truncated }, now = new Date()) {
  if (!rows.length) throw new EspApiError({ code: "esp_error", detail: "There are no rows to save." });
  if (truncated) throw new EspApiError({ code: "esp_error", detail: "The read was cut short, so it is not saved as a period record." });
  const one = (f) => {
    const set = new Set(rows.map(f));
    if (set.size > 1) throw new EspApiError({ code: "esp_error", detail: "A snapshot holds one program and one period." });
    return [...set][0];
  };
  const identity = {
    platform: one((r) => r.platform), program_type: one((r) => r.program.type), program_id: one((r) => r.program.id),
    start: one((r) => r.period.start), end: one((r) => r.period.end), timezone: one((r) => r.period.timezone),
  };
  const slug = [identity.platform, identity.program_type, identity.start, identity.end].join("-")
    .toLowerCase().replace(/[^a-z0-9]+/g, "-").slice(0, 120);
  const stem = `${slug}-${sha(identity).slice(0, 10)}`;
  const dir = dirOf(config);
  fs.mkdirSync(dir, { recursive: true });

  for (let version = 1; version < 1_000_000; version += 1) {
    const id = `${stem}-v${version}`;
    if (fs.existsSync(path.join(dir, `${id}.json`))) {
      const prior = readSnapshot(config, id);
      const isLatest = !fs.existsSync(path.join(dir, `${stem}-v${version + 1}.json`));
      if (isLatest && sha(numbersOf(prior.rows)) === sha(numbersOf(rows))) {
        return { ...prior, id, created: false };
      }
      continue;
    }
    const prior = version > 1 ? readSnapshot(config, `${stem}-v${version - 1}`) : null;
    const body = JSON.parse(JSON.stringify({
      id, version, identity, saved_at: now.toISOString(), restates: prior?.id ?? null,
      changes: prior ? changes(prior.rows, rows) : [], rows, provenance, warnings,
    }));
    const file = path.join(dir, `${id}.json`);
    try {
      fs.writeFileSync(file, JSON.stringify({ ...body, sha256: sha(body) }, null, 2), { flag: "wx", mode: 0o400 });
    } catch (err) {
      if (err.code === "EEXIST") { version -= 1; continue; } // another writer won; look again
      throw err;
    }
    return { ...readSnapshot(config, id), created: true };
  }
  throw new EspApiError({ code: "esp_error", detail: "Too many versions." });
}
