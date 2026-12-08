/**
 * Duplicate a Braze campaign via POST /campaigns/duplicate.
 *
 * Mirrors the live duplicate path in braze-canvas.js (POST /canvas/duplicate):
 * same 202-async handling, same "permission is separate from read" diagnosis,
 * source dashboard link via buildDashboardUrl. Two deliberate differences:
 *
 *   1. Dry run by default. The write only fires on `confirm: true`. The dry
 *      run still reads the source (GET /campaigns/details) so the user sees
 *      exactly what would be copied before anything is created.
 *   2. No injected "orbit-generated" tag. /campaigns/duplicate rejects any
 *      tag that does not already exist in the workspace (400 "'tag_name' ...
 *      does not exist"), and passing tag_names OVERWRITES the source's tags.
 *      So tag_names is only sent when the caller supplies it.
 *
 * Endpoint facts (braze.com/docs OpenAPI spec for
 * messaging_duplicate_messages_post_duplicate_campaigns, read 2026-10-20):
 *   - permission: campaigns.duplicate (separate from campaigns.details)
 *   - body: campaign_id (req), name (req, <= 256 bytes),
 *     description (opt, <= 250 chars), tag_names (opt, existing tags only)
 *   - success: 202, { message: "success" }, creation is asynchronous and no
 *     id for the copy is returned
 *   - the docs do NOT state what state the copy is created in, or what is
 *     copied beyond "similar to duplicating campaigns in the dashboard"
 *   - rate limit: 100 calls per minute
 */

import { z } from "zod";

import { brazeGet, brazePost, buildDashboardUrl, validateBrazeSetup } from "./braze-api.js";
import { MAX_SHORT_ARRAY, MAX_SHORT_STRING } from "./input-limits.js";

// Braze's own bounds on the duplicate body (from the endpoint's 400 table).
// Tighter than the generic input caps, so checked in the handler.
export const BRAZE_NAME_MAX_BYTES = 256;
export const BRAZE_DESCRIPTION_MAX_CHARS = 250;

export const PERMISSION_DETAILS = "campaigns.details";
export const PERMISSION_DUPLICATE = "campaigns.duplicate";

/** The copy's state, worded exactly as far as Braze's docs go and no further. */
export const COPY_STATE_NOTE =
  "Braze creates the copy asynchronously (HTTP 202) and does not return its campaign id. " +
  "The Braze docs do not state what state the copy starts in, so open it in the dashboard and check " +
  "its status, audience and schedule before launching it.";

function extractHttpStatus(err) {
  if (typeof err?.status === "number") return err.status;
  const match = /Braze API (\d{3})\b/.exec(err?.message ?? String(err ?? ""));
  return match ? Number(match[1]) : null;
}

/**
 * Only a 404, or a 400 whose message explicitly says the campaign was not
 * found. A 400 that merely mentions campaign_id (a missing field, a bad tag)
 * is a validation error, not proof the source does not exist.
 */
export function isNotFoundError(err) {
  const status = extractHttpStatus(err);
  if (status === 404) return true;
  if (status !== 400) return false;
  return /campaign[^.;]{0,40}\bnot found\b|\bno campaign (?:with|found)\b/i.test(err?.message ?? "");
}

/**
 * Time budget. The tool wrapper in index.js races each handler against a
 * deadline (45 s by default) and does NOT cancel it, so a POST that fires
 * after the wrapper reported a timeout would create a copy the model never
 * hears about, and its retry would create a second. The handler therefore
 * tracks its own budget and refuses to start the POST unless a full POST
 * attempt (20 s per-attempt timeout, no retries) still fits.
 */
export const DEFAULT_TIME_BUDGET_MS = 45_000;
export const POST_SAFETY_MARGIN_MS = 25_000;

/** Statuses that prove Braze refused the POST, so nothing was created. */
function isDefiniteRefusal(err) {
  if (err?.code === "circuit_open") return true; // never sent
  const status = extractHttpStatus(err);
  return typeof status === "number" && status >= 400 && status < 500;
}

const READ_BUDGET_EXCEEDED = Symbol("read_budget_exceeded");

/** Resolve with the promise, or READ_BUDGET_EXCEEDED after ms. A late read is harmless and ignored. */
function withinBudget(promise, ms) {
  let timer;
  const deadline = new Promise((resolve) => {
    timer = setTimeout(() => resolve(READ_BUDGET_EXCEEDED), Math.max(0, ms));
    timer.unref?.();
  });
  return Promise.race([promise, deadline]).finally(() => clearTimeout(timer));
}

function skippedFinding(step, permission, status) {
  return {
    step,
    status: "skipped",
    needs_permission: permission,
    braze_status: status,
    message:
      `Skipped: needs API permission ${permission}. Braze answered ${status}. ` +
      `In Braze, open Settings, then API Keys, then the key Orbit uses, tick ${permission}, save, and retry.`
  };
}

/** Pull the facts worth stating about the source out of /campaigns/details. */
export function summariseSource(details = {}) {
  const messages = details?.messages && typeof details.messages === "object" ? details.messages : {};
  const channelsFromMessages = Object.values(messages)
    .map((m) => m?.channel)
    .filter((c) => typeof c === "string" && c !== "");
  const channels = Array.isArray(details?.channels) && details.channels.length > 0
    ? details.channels
    : [...new Set(channelsFromMessages)];
  return {
    name: details?.name ?? null,
    description: details?.description ?? null,
    schedule_type: details?.schedule_type ?? null,
    channels,
    message_variation_count: Object.keys(messages).length,
    tags: Array.isArray(details?.tags) ? details.tags : [],
    teams: Array.isArray(details?.teams) ? details.teams : [],
    enabled: typeof details?.enabled === "boolean" ? details.enabled : null,
    draft: typeof details?.draft === "boolean" ? details.draft : null,
    archived: typeof details?.archived === "boolean" ? details.archived : null,
    has_post_launch_draft:
      typeof details?.has_post_launch_draft === "boolean" ? details.has_post_launch_draft : null,
    last_sent: details?.last_sent ?? null
  };
}

/** Warnings a person should read before a copy of this source exists. */
export function sourceWarnings(source) {
  const warnings = [];
  if (typeof source.schedule_type === "string" && /api/i.test(source.schedule_type)) {
    warnings.push(
      `The source is API-triggered (schedule_type "${source.schedule_type}"). The copy has its own campaign id, ` +
        "so nothing your systems already send to the source will reach the copy until you point them at it."
    );
  }
  if (source.enabled === true && source.archived !== true && source.draft !== true) {
    warnings.push(
      "The source campaign is currently active. Duplicating does not change the source, but check the copy's " +
        "audience and schedule before launching it so the same users are not messaged twice."
    );
  }
  if (source.archived === true) {
    warnings.push("The source campaign is archived.");
  }
  if (source.has_post_launch_draft === true) {
    warnings.push(
      "The source has unpublished post-launch draft changes. The docs do not say whether a duplicate includes them."
    );
  }
  return warnings;
}

/**
 * Read the source, then (only on confirm) duplicate it.
 * Never throws for a Braze failure: every outcome is a returned status.
 */
export async function duplicateBrazeCampaign({
  config,
  campaignId,
  name = null,
  description = null,
  tagNames = null,
  confirm = false,
  timeBudgetMs = DEFAULT_TIME_BUDGET_MS,
  postSafetyMarginMs = POST_SAFETY_MARGIN_MS
}) {
  const startedAt = Date.now();
  const remainingMs = () => timeBudgetMs - (Date.now() - startedAt);
  const setupError = validateBrazeSetup(config ?? {});
  if (setupError) return setupError;

  if (typeof campaignId !== "string" || campaignId.trim() === "") {
    return {
      status: "needs_inputs",
      missing: ["campaign_id"],
      message: "Pass the source campaign's API identifier as campaign_id."
    };
  }
  const sourceId = campaignId.trim();
  const findings = [];
  const sourceDashboardUrl = buildDashboardUrl(config.brazeRestEndpoint, "campaigns", sourceId);

  // --- Step 1: read the source. ---
  let source = null;
  const budgetResult = (stage) => ({
    status: "timeout",
    duplicated: false,
    safe_to_retry: true,
    source_campaign_id: sourceId,
    findings,
    message:
      `Not duplicated. Nothing was created. ${stage} took too long to leave time for the duplicate ` +
      "request within this call, so Orbit did not send it. It is safe to retry."
  });
  try {
    const read = brazeGet({ config, endpoint: "/campaigns/details", params: { campaign_id: sourceId } });
    // On confirm, the read may only use the time that leaves a full POST
    // attempt inside the budget. A dry run has no write to protect.
    const details = confirm === true ? await withinBudget(read, remainingMs() - postSafetyMarginMs) : await read;
    if (details === READ_BUDGET_EXCEEDED) {
      read.catch(() => {});
      findings.push({ step: "read_source", status: "timeout" });
      return budgetResult("Reading the source campaign");
    }
    source = summariseSource(details);
    findings.push({ step: "read_source", status: "ok" });
  } catch (err) {
    const status = extractHttpStatus(err);
    if (status === 401 || status === 403) {
      findings.push(skippedFinding("read_source", PERMISSION_DETAILS, status));
    } else if (isNotFoundError(err)) {
      return {
        status: "not_found",
        source_campaign_id: sourceId,
        findings: [{ step: "read_source", status: "not_found", braze_status: status }],
        message:
          `Braze has no campaign with id ${sourceId} in this workspace. Nothing was duplicated. ` +
          "Check the id on the campaign's details page, or list campaigns with orbit_read_braze_campaign."
      };
    } else {
      findings.push({
        step: "read_source",
        status: "error",
        braze_status: status,
        message: `Could not read the source campaign: ${err.message}`
      });
    }
  }

  const warnings = source ? sourceWarnings(source) : [];
  if (!source) {
    warnings.push(
      "The source campaign could not be read, so this result cannot say what will be copied or whether the source is active or API-triggered."
    );
  }

  // --- Resolve and check the body. ---
  const resolvedName =
    typeof name === "string" && name.trim() !== ""
      ? name.trim()
      : source?.name
        ? `${source.name} (copy)`
        : null;
  if (!resolvedName) {
    return {
      status: "needs_inputs",
      missing: ["name"],
      source_campaign_id: sourceId,
      findings,
      warnings,
      message: "The source name could not be read, so pass a name for the copy."
    };
  }
  const errors = [];
  if (Buffer.byteLength(resolvedName, "utf8") > BRAZE_NAME_MAX_BYTES) {
    errors.push(`name must be ${BRAZE_NAME_MAX_BYTES} bytes or fewer (Braze's limit).`);
  }
  if (typeof description === "string" && description.length > BRAZE_DESCRIPTION_MAX_CHARS) {
    errors.push(`description must be ${BRAZE_DESCRIPTION_MAX_CHARS} characters or fewer (Braze's limit).`);
  }
  if (errors.length > 0) {
    return { status: "validation_failed", source_campaign_id: sourceId, errors, findings, warnings };
  }

  const body = { campaign_id: sourceId, name: resolvedName };
  if (typeof description === "string" && description.trim() !== "") body.description = description.trim();
  const tags = Array.isArray(tagNames) ? [...new Set(tagNames.filter((t) => typeof t === "string" && t.trim() !== ""))] : null;
  if (tags && tags.length > 0) body.tag_names = tags;

  const tagNote = body.tag_names
    ? "tag_names replaces the source's tags on the copy, and every tag must already exist in the workspace."
    : "No tag_names sent, so Braze decides the copy's tags as it does for a dashboard duplicate.";

  const base = {
    source_campaign_id: sourceId,
    source,
    source_dashboard_url: sourceDashboardUrl,
    request: { method: "POST", endpoint: "/campaigns/duplicate", body },
    tag_note: tagNote,
    warnings,
    findings
  };

  // --- Step 2: dry run unless confirmed. ---
  if (confirm !== true) {
    return {
      status: "dry_run",
      ...base,
      copy_state: COPY_STATE_NOTE,
      message:
        `Dry run. Nothing was created. Call again with confirm: true to create "${resolvedName}" as a copy of ` +
        `${source?.name ? `"${source.name}"` : sourceId}.`
    };
  }

  if (remainingMs() < postSafetyMarginMs) {
    return { ...budgetResult("Reading the source campaign"), ...base, duplicated: false };
  }

  let apiResponse;
  try {
    // Not idempotent: a replay after a committed-but-timed-out request would
    // create a second copy, and Braze allows duplicate names.
    apiResponse = await brazePost({ config, endpoint: "/campaigns/duplicate", body, idempotent: false });
  } catch (err) {
    const status = extractHttpStatus(err);
    if (status === 401 || status === 403) {
      // Braze checks the permission before the body, so a 403 here is the
      // missing checkbox, never the campaign id.
      findings.push(skippedFinding("duplicate", PERMISSION_DUPLICATE, status));
      return {
        status: "skipped",
        ...base,
        message:
          `Nothing was created. Skipped: needs API permission ${PERMISSION_DUPLICATE}, which Braze grants separately ` +
          `from ${PERMISSION_DETAILS}. Add it to the key Orbit uses and retry.`
      };
    }
    if (isNotFoundError(err)) {
      findings.push({ step: "duplicate", status: "not_found", braze_status: status });
      return {
        status: "not_found",
        ...base,
        message: `Braze has no campaign with id ${sourceId} in this workspace. Nothing was duplicated.`
      };
    }
    if (isDefiniteRefusal(err)) {
      findings.push({ step: "duplicate", status: "error", braze_status: status, message: err.message });
      return {
        status: "error",
        code: "braze_api_error",
        ...base,
        duplicated: false,
        message: `Braze refused the duplicate request, so nothing was created. ${err.message}`
      };
    }
    // Timeout, dropped connection or 5xx: Braze may have committed the copy
    // before the response was lost. Never call this safe to retry.
    findings.push({ step: "duplicate", status: "outcome_unknown", braze_status: status, message: err.message });
    return {
      status: "outcome_unknown",
      ...base,
      duplicated: null,
      safe_to_retry: false,
      error: err.message,
      message:
        `Unknown outcome. The duplicate request was sent but Braze's answer was lost (${status ? `HTTP ${status}` : "no response"}), ` +
        `so the copy may or may not exist. Before retrying, open Campaigns in the Braze dashboard and search for "${resolvedName}". ` +
        "Retry only if no copy is there, otherwise you will end up with two."
    };
  }

  findings.push({ step: "duplicate", status: "ok" });
  return {
    status: "duplicated",
    duplicated: true,
    ...base,
    name: resolvedName,
    copied_from: source
      ? { name: source.name, channels: source.channels, schedule_type: source.schedule_type }
      : null,
    copy_state: COPY_STATE_NOTE,
    copy_campaign_id: null,
    api_response: apiResponse,
    message:
      `Braze accepted the duplicate request. Find "${resolvedName}" in the dashboard by name ` +
      "(or list campaigns with orbit_read_braze_campaign) to get the copy's id. " +
      COPY_STATE_NOTE
  };
}

// ---------------------------------------------------------------------------
// Tool descriptor
// ---------------------------------------------------------------------------

export const TOOL = {
  name: "orbit_duplicate_braze_campaign",
  description:
    "Duplicate a Braze campaign. Reads the source first and states what would be copied: name, channels, " +
    "schedule type, and warnings if the source is active or API-triggered. Dry run by default; the copy is only " +
    "created when confirm is true. Needs the campaigns.duplicate API permission (campaigns.details to read the source).",
  inputSchema: {
    campaign_id: z.string().max(MAX_SHORT_STRING).describe("API identifier of the campaign to duplicate."),
    name: z
      .string()
      .max(MAX_SHORT_STRING)
      .optional()
      .describe(`Name for the copy (Braze limit: ${BRAZE_NAME_MAX_BYTES} bytes). Defaults to "<source name> (copy)".`),
    description: z
      .string()
      .max(MAX_SHORT_STRING)
      .optional()
      .describe(`Description for the copy (Braze limit: ${BRAZE_DESCRIPTION_MAX_CHARS} characters).`),
    tag_names: z
      .array(z.string().max(MAX_SHORT_STRING))
      .max(MAX_SHORT_ARRAY)
      .optional()
      .describe("Tags for the copy. Replaces the source's tags, and each tag must already exist in the workspace."),
    confirm: z
      .boolean()
      .optional()
      .describe("Set true to create the copy. Omit or false for a dry run that creates nothing.")
  }
};

export async function handle(args = {}, ctx = {}) {
  return duplicateBrazeCampaign({
    config: ctx.config,
    campaignId: args.campaign_id,
    name: args.name ?? null,
    description: args.description ?? null,
    tagNames: args.tag_names ?? null,
    confirm: args.confirm === true
  });
}

export function registerBrazeCampaignDuplicateTools({ registerToolSafe, makeResponse, config }) {
  registerToolSafe(
    TOOL.name,
    { title: "Duplicate Braze Campaign", description: TOOL.description, inputSchema: TOOL.inputSchema },
    async (args) => makeResponse(await handle(args, { config }))
  );
}
