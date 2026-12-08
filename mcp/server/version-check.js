/**
 * Orbit version check — compares the installed version against the latest
 * published release.
 *
 * ONE SOURCE: GitHub Releases for this public repo. Orbit is free and open
 * source and has no server of its own, so the only place a release is
 * published is https://github.com/justinwilliames/orbit-mcp/releases.
 * The check sends nothing beyond an unauthenticated GET to the public GitHub
 * API, and it only runs when the user asks (orbit_check_version) or has
 * opted in to the startup check (ORBIT_UPDATE_CHECK=1).
 *
 * THE RULE: highest reachable version wins, disagreement is reported rather
 * than hidden, an unreachable source is one fewer vote, and every source
 * unreachable is the only hard failure.
 */

import { fetchWithRetry, getBreaker } from "./orbit-resilience.js";

export const RELEASES_URL = "https://github.com/justinwilliames/orbit-mcp/releases/latest";

function installSteps() {
  if (process.env.ORBIT_CLIENT === "codex") {
    return [
      `Open ${RELEASES_URL}.`,
      "Download the latest Codex ZIP, extract it, and run bash install.sh (macOS/Linux) or .\\install.ps1 (Windows).",
      "Restart the ChatGPT desktop app and open a new Codex task."
    ];
  }
  return [
    `Open ${RELEASES_URL}.`,
    "Download the latest .mcpb and double-click it. Claude Desktop replaces the old version in place — no uninstall required.",
    "Restart Claude Desktop after install to load the updated skills and tools."
  ];
}

const SOURCES = [
  {
    id: "github_releases",
    label: "GitHub Releases",
    url: "https://api.github.com/repos/justinwilliames/orbit-mcp/releases/latest",
    breaker: getBreaker("github-releases"),
    extract: (d) => (typeof d?.tag_name === "string" ? d.tag_name.replace(/^v/, "") : null)
  }
];

function compareVersions(a, b) {
  const [am, an, ap] = String(a).split(".").map((x) => Number.parseInt(x, 10) || 0);
  const [bm, bn, bp] = String(b).split(".").map((x) => Number.parseInt(x, 10) || 0);
  if (am !== bm) return am - bm;
  if (an !== bn) return an - bn;
  return ap - bp;
}

/** Ask one source. Never throws — an unreachable source is a missing vote. */
async function askSource(source) {
  try {
    const res = await fetchWithRetry(
      source.url,
      { method: "GET", headers: { Accept: "application/json" } },
      { timeoutMs: 10_000, retries: 1, breaker: source.breaker }
    );
    if (!res.ok) {
      return { ...source, version: null, error: `HTTP ${res.status}`, notFound: res.status === 404 };
    }
    const version = source.extract(await res.json());
    return {
      ...source,
      version,
      error: version ? null : "no version in response"
    };
  } catch (err) {
    return { ...source, version: null, error: err.message };
  }
}

/**
 * The decision, separated from the network so it can be tested against real
 * code rather than a copy of it. Takes votes, returns the verdict.
 *
 * Exported for tests/suites/32-version-nag.test.mjs. An earlier draft of that
 * suite re-implemented this reduce inline and asserted against the copy —
 * which would have passed while this function did anything at all.
 */
export function decideVersion(installedVersion, votes) {
  const reachable = votes.filter((r) => r.version);
  if (reachable.length === 0) return { status: "error", latest: null, stale: [] };
  const latest = reachable
    .map((r) => r.version)
    .reduce((best, v) => (compareVersions(v, best) > 0 ? v : best));
  const comparison = compareVersions(installedVersion, latest);
  return {
    status:
      comparison === 0 ? "up_to_date" : comparison > 0 ? "ahead" : "update_available",
    latest,
    comparison,
    agreeing: reachable.filter((r) => r.version === latest),
    disagreeing: reachable.filter((r) => r.version !== latest),
    stale: reachable.filter((r) => r.version !== latest).map((r) => r.id)
  };
}

export async function checkOrbitVersion({ installedVersion }) {
  const results = await Promise.all(SOURCES.map(askSource));
  const reachable = results.filter((r) => r.version);

  const sources_checked = results.map((r) => ({
    source: r.id,
    version: r.version,
    error: r.error
  }));

  if (reachable.length === 0 && results.every((r) => r.notFound)) {
    // The source answered, and there is simply no published release yet
    // (a fresh repo, or one not yet public). That is an answer, not a failure.
    return {
      status: "no_release_published",
      installed_version: installedVersion,
      latest_version: null,
      sources_checked,
      message: `No published Orbit release was found on GitHub. You're running ${installedVersion}.`,
      download_url: RELEASES_URL,
      suggested_next_steps: []
    };
  }

  if (reachable.length === 0) {
    return {
      status: "error",
      code: "version_check_failed",
      message:
        "Could not reach the version source: " +
        results.map((r) => `${r.label} (${r.error})`).join(", "),
      installed_version: installedVersion,
      sources_checked,
      suggested_next_steps: [
        "Check your internet connection.",
        `Visit ${RELEASES_URL} and download the latest package for your app.`
      ]
    };
  }

  // Highest wins. A stale source cannot drag the answer down.
  const { latest, comparison, agreeing, disagreeing } = decideVersion(
    installedVersion,
    reachable
  );
  let status;
  let message;
  if (comparison === 0) {
    status = "up_to_date";
    message = `You're running the latest Orbit (${installedVersion}).`;
  } else if (comparison > 0) {
    // Only reachable when the install is genuinely newer than EVERY source —
    // a local build. The old single-source version reached this for a
    // correctly-installed release whenever the one endpoint lagged.
    status = "ahead";
    message = `Your local Orbit (${installedVersion}) is ahead of every published release (newest seen: ${latest}). This usually means you're running a dev build.`;
  } else {
    status = "update_available";
    message = `A newer Orbit is available: ${latest} (you're on ${installedVersion}).`;
  }

  // Surfaced, not swallowed. A lagging source is the early warning that a
  // publish step or a deploy has stopped, and it is exactly what nobody saw
  // for eight days in September 2026.
  const stale_sources = disagreeing.map((r) => ({
    source: r.id,
    reports: r.version,
    behind_by: `${latest} is newer`
  }));
  if (disagreeing.length > 0) {
    message +=
      ` (Sources disagree: ${agreeing.map((r) => r.label).join(" and ")} ` +
      `report ${latest}, while ${disagreeing
        .map((r) => `${r.label} reports ${r.version}`)
        .join(" and ")}. Taking the newest.)`;
  }

  return {
    status,
    installed_version: installedVersion,
    latest_version: latest,
    source: agreeing.map((r) => r.id).join("+"),
    sources_checked,
    ...(stale_sources.length > 0 ? { stale_sources } : {}),
    message,
    download_url: RELEASES_URL,
    suggested_next_steps:
      comparison < 0 ? installSteps() : []
  };
}
