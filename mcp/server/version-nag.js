/**
 * Version-nag — background check for newer MCPB releases on startup.
 *
 * Runs once per MCPB session (idempotent via module-level flag).
 * Calls `checkOrbitVersion` against the public GitHub manifest, caches
 * the result, and exposes a `getVersionNag()` helper that tools can
 * surface in their response metadata when an update is available.
 *
 * Design constraints:
 *   - Fire-and-forget. Never blocks tool execution.
 *   - Cache-first. One network call per session, result cached in
 *     memory for the life of the process.
 *   - Cache-to-disk. The result is also persisted for 24 hours at
 *     ~/.orbit/version-cache.json so subsequent sessions within the
 *     same day don't re-call GitHub.
 *   - Privacy-neutral. No identifiers sent; only a public GitHub
 *     Releases fetch.
 *   - Opt-in via ORBIT_UPDATE_CHECK=1. Off by default so Orbit makes no
 *     network call of its own unless the user asks for one.
 */

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { checkOrbitVersion, RELEASES_URL } from "./version-check.js";

const CACHE_FILE = join(homedir(), ".orbit", "version-cache.json");
const CACHE_TTL_MS = 24 * 60 * 60 * 1000; // 24 hours

let cached = null;
let checked = false;
// Session-scoped: true after getVersionNag() has surfaced the notice
// once this session. Subsequent calls return null so the update
// notice doesn't attach to every tool response. First tool of the
// session shows the nag; everything after stays clean.
let surfacedThisSession = false;

/** The startup check is opt-in: only ORBIT_UPDATE_CHECK=1 / true / yes / on enables it. */
function updateCheckDisabled() {
  const raw = String(process.env.ORBIT_UPDATE_CHECK ?? "").trim().toLowerCase();
  return !(raw === "1" || raw === "true" || raw === "yes" || raw === "on");
}

function readCache() {
  try {
    if (!existsSync(CACHE_FILE)) return null;
    const raw = JSON.parse(readFileSync(CACHE_FILE, "utf8"));
    if (raw && typeof raw.at === "number" && Date.now() - raw.at < CACHE_TTL_MS) {
      return raw.result ?? null;
    }
  } catch {
    /* cache corrupt — ignore */
  }
  return null;
}

function writeCache(result) {
  try {
    mkdirSync(join(homedir(), ".orbit"), { recursive: true });
    writeFileSync(CACHE_FILE, JSON.stringify({ at: Date.now(), result }), { mode: 0o644 });
  } catch {
    /* disk failure — fine, we'll re-check next session */
  }
}

/**
 * Kick off the version check in the background. Call once during
 * server startup. Safe to call multiple times — idempotent.
 */
export function startVersionNag({ installedVersion } = {}) {
  if (checked) return;
  checked = true;
  // Opt-in only (ORBIT_UPDATE_CHECK=1). Documented in PRIVACY.md.
  if (updateCheckDisabled()) return;
  // Disk cache first
  const cachedResult = readCache();
  if (cachedResult) {
    cached = cachedResult;
    return;
  }
  // Background fetch — never block
  checkOrbitVersion({ installedVersion })
    .then((result) => {
      cached = result;
      writeCache(result);
    })
    .catch(() => {
      /* silent — version nag is best-effort */
    });
}

/**
 * Return a short "update available" message if we've learned a newer
 * version exists, or null otherwise.
 *
 * Surfaces ONCE per session — the first tool call of the session
 * that passes through `attachQualityReport` gets the nag attached.
 * Every subsequent call returns null so the update notice doesn't
 * hijack every tool response for the rest of the session.
 *
 * If the user is already on the latest version, always returns null
 * (no notice, ever). The version check runs on startup; if the cache
 * says "up to date," users see nothing.
 */
export function getVersionNag() {
  if (!cached) return null;
  // Gate on `status`, which is the field checkOrbitVersion actually
  // returns. This read `cached.update_available !== true` from the
  // commit that introduced both halves — a boolean the producer has
  // never set — so the nag could not fire, ever, on any install. Dead
  // for the whole life of the feature, and it's the only channel that
  // reaches somebody who already has Orbit installed.
  //
  // A static sweep for OTHER gates of this shape was run on 2026-08-24
  // and found none: the only two snake_case fields gated-on-but-never-
  // assigned anywhere in server/ are `next_page` (Braze's own pagination
  // field) and `baseline_notes` (user-supplied performance data), both
  // legitimately produced outside this codebase.
  //
  // A regression test for the CLASS was attempted and deliberately NOT
  // shipped, because it could not catch this very bug: `update_available`
  // is assigned in this file — in the object returned below — so any
  // heuristic asking "is this field ever written?" answers yes and passes.
  // Telling the producer from the consumer needs cross-module dataflow,
  // not a grep. A gate that goes green on its own motivating case is
  // worse than no gate, so the sweep stays a manual exercise and this
  // comment is the record of it.
  if (cached.status !== "update_available" || !cached.latest_version) return null;
  // Already surfaced this session — stay silent.
  if (surfacedThisSession) return null;
  surfacedThisSession = true;
  const updateInstructions = process.env.ORBIT_CLIENT === "codex"
    ? "download the Codex ZIP, extract it and run the included installer. Restart the ChatGPT desktop app and open a new Codex task."
    : "download the .mcpb and double-click it — Claude replaces the old version in place, no uninstall needed.";
  return {
    update_available: true,
    installed_version: cached.installed_version,
    latest_version: cached.latest_version,
    download_url: cached.download_url ?? RELEASES_URL,
    notes: `Orbit v${cached.latest_version} is available (you're on v${cached.installed_version}). Open ${RELEASES_URL}, ${updateInstructions}`,
  };
}

/**
 * Test helper — reset the surfaced flag so unit tests can verify
 * both surfaced-once behavior and latest-version-no-notice behavior.
 * Not called in production.
 */
export function _resetVersionNagForTest() {
  surfacedThisSession = false;
}

/**
 * Test helper — seed the in-memory cache directly so a test can assert
 * getVersionNag()'s gate without a network call or a disk write.
 * Not called in production.
 */
export function _seedVersionNagForTest(result) {
  cached = result;
  checked = true;
  surfacedThisSession = false;
}
