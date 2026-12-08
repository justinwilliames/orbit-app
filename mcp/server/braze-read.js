/**
 * Braze read-only operations for Orbit.
 *
 * Provides: instance audit, canvas/campaign read, segment analysis,
 * content block inventory, data model validation, deliverability health,
 * and test user profile lookup.
 */

import { brazeGet, brazePost, brazePaginateList, buildDashboardUrl, validateBrazeSetup } from "./braze-api.js";
import { MAX_SHORT_ARRAY } from "./input-limits.js";

// ---------------------------------------------------------------------------
// Braze standard user-profile attributes — always available on every user
// record, NOT returned by the /custom_attributes endpoint. Validation and
// inventory tools must surface these alongside custom attributes so callers
// know fields like first_name, country, language, time_zone are usable in
// Liquid without needing to create a custom attribute.
// Source: Braze REST API user attributes object documentation
// (https://www.braze.com/docs/api/objects_filters/user_attributes_object).
// Verified May 2026.
// ---------------------------------------------------------------------------
export const BRAZE_STANDARD_ATTRIBUTES = [
  // Identity
  "external_id",
  "braze_id",
  "alias_name",
  "alias_label",
  // Profile basics
  "first_name",
  "last_name",
  "email",
  "phone",
  "dob",
  "gender",
  "home_city",
  // Localisation
  "country",
  "language",
  "time_zone",
  "current_location",
  // Subscription / consent
  "email_subscribe",
  "push_subscribe",
  "subscription_groups",
  // Tracking flags
  "email_open_tracking_disabled",
  "email_click_tracking_disabled",
  "marked_email_as_spam_at",
  // Push
  "push_tokens",
  // Session
  "date_of_first_session",
  "date_of_last_session",
  // Social
  "facebook",
  "twitter"
];

// ---------------------------------------------------------------------------
// 1. Instance Audit
// ---------------------------------------------------------------------------

export async function auditBrazeInstance({ config, resumeState, shouldYield }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  // Sequential steps — the shared rate limiter only serialises if we
  // await one at a time. After each step completes, callers can pass
  // a shouldYield() predicate that returns true when we're close to
  // the time budget; the function returns a partial response with
  // accumulated step results so orbit_continue_job can resume from
  // exactly where it stopped on the next call. The 7 steps are
  // natural checkpoint boundaries.
  //
  // startedAt is pinned on the first call and threaded through the
  // resume_state so the final audit result carries the ORIGINAL call's
  // timestamp even when produced by a resume — otherwise a resumed
  // audit would be cosmetically distinguishable from an uninterrupted
  // one (deep-equal fails on .timestamp) and users would see the
  // clock-jump-at-continue moment in their output.
  const state = resumeState ?? {
    completed: [],
    results: {},
    startedAt: new Date().toISOString()
  };
  const yieldIf = typeof shouldYield === "function" ? shouldYield : () => false;

  const steps = [
    { name: "canvases",       run: () => safeList(config, "/canvas/list", "canvases") },
    { name: "campaigns",      run: () => safeList(config, "/campaigns/list", "campaigns") },
    { name: "segments",       run: () => safeList(config, "/segments/list", "segments") },
    { name: "content_blocks", run: () => safeList(config, "/content_blocks/list", "content_blocks") },
    { name: "templates",      run: () => safeList(config, "/templates/email/list", "templates") },
    { name: "events",         run: () => safeList(config, "/events/list", "events") },
    { name: "custom_attributes", run: () => safeListAttributes(config) },
    // Additive and permission-tolerant: never sets authFailed, so a key that
    // lacks the CDI or SMS permissions still gets the core audit.
    { name: "data_health",    run: () => auditDataHealth(config, state.startedAt) }
  ];

  for (const step of steps) {
    if (state.completed.includes(step.name)) continue;
    const result = await step.run();
    if (result.authFailed) return authFailedResponse(result);
    state.results[step.name] = result;
    state.completed.push(step.name);
    // Checkpoint boundary — let caller decide whether to bail before
    // the next step. Returning a partial here leaves the 7 steps
    // walkable across multiple resumes.
    if (yieldIf() && state.completed.length < steps.length) {
      // Distinct status from "partial" (which the existing codebase
      // uses to mean "completed but with fetch errors along the way")
      // so the tool handler can tell the two cases apart without
      // shape-sniffing.
      return {
        status: "continuation_required",
        audit_partial: {
          completed_steps: [...state.completed],
          remaining_steps: steps.map((s) => s.name).filter((n) => !state.completed.includes(n)),
          progress: `${state.completed.length}/${steps.length} steps done`
        },
        resume_state: state
      };
    }
  }

  const canvases      = state.results.canvases;
  const campaigns     = state.results.campaigns;
  const segments      = state.results.segments;
  const contentBlocks = state.results.content_blocks;
  const templates     = state.results.templates;
  const events        = state.results.events;
  const customAttributes = state.results.custom_attributes;

  const fetchErrors = [canvases, campaigns, segments, contentBlocks, templates, events, customAttributes]
    .filter((r) => r.error)
    .map((r) => r.error);

  // A page walk that hit its cap is the same class of statement as a fetch
  // error: the number below is a floor, not a total. safeList has reported
  // `truncated` since the pagination fix and nothing read it, so a capped
  // read shipped as `status: "ok"` with a workspace total that was short.
  const truncatedSteps = [
    ["canvases", canvases],
    ["campaigns", campaigns],
    ["segments", segments],
    ["content_blocks", contentBlocks],
    ["email_templates", templates],
    ["custom_events", events],
    ["custom_attributes", customAttributes]
  ]
    .filter(([, r]) => r.truncated)
    .map(([name]) => name);

  const canvasItems = canvases.items;
  const campaignItems = campaigns.items;
  const segmentItems = segments.items;
  const contentBlockItems = contentBlocks.items;
  const templateItems = templates.items;
  const eventItems = events.items;
  const attributeItems = customAttributes.items;

  const canvasBreakdown = categoriseByStatus(canvasItems);
  const campaignBreakdown = categoriseByStatus(campaignItems);

  // Identify potential issues
  const warnings = [];

  // Surface partial-data warnings so callers know this audit isn't complete.
  for (const err of fetchErrors) {
    warnings.push(err);
  }

  // Check for naming convention compliance
  const namingIssues = checkNamingConventions([
    ...canvasItems.map((c) => ({ type: "canvas", name: c.name, id: c.id })),
    ...campaignItems.map((c) => ({ type: "campaign", name: c.name, id: c.id })),
    ...contentBlockItems.map((c) => ({ type: "content_block", name: c.content_block_name ?? c.name, id: c.content_block_id ?? c.id }))
  ]);
  if (namingIssues.length > 0) {
    warnings.push(`${namingIssues.length} items have inconsistent naming conventions.`);
  }

  const dataHealth = state.results.data_health ?? null;
  for (const finding of dataHealth?.cdi?.findings ?? []) {
    warnings.push(finding.detail);
  }

  if (truncatedSteps.length > 0) {
    warnings.push(
      `Page cap reached on: ${truncatedSteps.join(", ")}. Those totals are a FLOOR, not a count — ` +
      "the workspace holds at least this many. Anything below derived from them (naming issues, " +
      "orphan detection) was computed on a subset."
    );
  }

  // A total nobody could complete is labelled at the number itself, so a
  // reader cannot pick the figure out of the summary without the caveat.
  const complete = (name) => !truncatedSteps.includes(name);

  return {
    status: fetchErrors.length > 0 || truncatedSteps.length > 0 ? "partial" : "ok",
    audit: {
      timestamp: state.startedAt,
      truncated_reads: truncatedSteps,
      summary: {
        canvases: { total: canvasItems.length, complete: complete("canvases"), ...canvasBreakdown },
        campaigns: { total: campaignItems.length, complete: complete("campaigns"), ...campaignBreakdown },
        segments: { total: segmentItems.length, complete: complete("segments") },
        content_blocks: { total: contentBlockItems.length, complete: complete("content_blocks") },
        email_templates: { total: templateItems.length, complete: complete("email_templates") },
        custom_events: {
          total: eventItems.length,
          complete: complete("custom_events"),
          names: eventItems.map((e) => e.name).filter(Boolean)
        },
        custom_attributes: {
          total: attributeItems.length,
          complete: complete("custom_attributes"),
          names: attributeItems.map((a) => a.name).filter(Boolean)
        },
        standard_attributes: { total: BRAZE_STANDARD_ATTRIBUTES.length, complete: true, names: BRAZE_STANDARD_ATTRIBUTES }
      },
      naming_issues: namingIssues.slice(0, 20),
      canvases: canvasItems.map((c) => ({
        id: c.id,
        name: c.name,
        draft: c.draft,
        tags: c.tags,
        dashboard_url: buildDashboardUrl(config.brazeRestEndpoint, "canvas", c.id)
      })),
      campaigns: campaignItems.map((c) => ({
        id: c.id,
        name: c.name,
        draft: c.draft ?? c.is_draft,
        tags: c.tags,
        dashboard_url: buildDashboardUrl(config.brazeRestEndpoint, "campaigns", c.id)
      })),
      segments: segmentItems.map((s) => ({
        id: s.id,
        name: s.name,
        analytics_tracking_enabled: s.analytics_tracking_enabled
      })),
      content_blocks: contentBlockItems.map((cb) => ({
        id: cb.content_block_id ?? cb.id,
        name: cb.content_block_name ?? cb.name,
        created_at: cb.created_at,
        last_edited: cb.last_edited
      })),
      email_templates: templateItems.map((t) => ({
        id: t.id ?? t.email_template_id,
        name: t.template_name ?? t.name,
        created_at: t.created_at,
        updated_at: t.updated_at
      })),
      data_health: dataHealth,
      warnings
    }
  };
}

// Shared helper: turns a safeList/safeCall result that hit 401/403 into
// an explicit "needs_setup" response so the user knows their credentials
// are the problem, not an empty workspace.
function authFailedResponse(result) {
  return {
    status: "auth_failed",
    missing: ["braze_api_key"],
    message:
      result.authMessage ??
      "Braze rejected the API key. Check that braze_api_key is valid and has the required permissions for this workspace.",
    braze_status: result.authStatus ?? null
  };
}

// ---------------------------------------------------------------------------
// Permission-tolerant sub-reads
//
// The checks below sit inside tools whose core read already proved the key
// works. A 401/403 on one of them means the key lacks THAT endpoint's
// permission, not that the key is bad, so it is reported as a skipped
// section naming the permission, never as a whole-tool auth failure.
// ---------------------------------------------------------------------------

/** HTTP status from a thrown Braze error (structural first, then message). */
function brazeErrorStatus(err) {
  if (Number.isInteger(err?.status)) return err.status;
  const match = String(err?.message ?? "").match(/Braze API (\d{3})/);
  return match ? Number(match[1]) : null;
}

function isPermissionRefusal(err) {
  const status = brazeErrorStatus(err);
  return status === 401 || status === 403;
}

function permissionSkipped(permission, endpoint, err) {
  return {
    status: "skipped",
    permission,
    endpoint,
    braze_status: brazeErrorStatus(err),
    reason: `skipped: needs API permission ${permission}`
  };
}

const DAY_MS = 86_400_000;
// A CDI integration whose latest sync is older than this is reported stale.
// Most CDI syncs run hourly or daily; a week without one is worth a look.
const CDI_STALE_DAYS = 7;
// Braze returns /cdi/integrations 10 at a time and signals more through a
// Link header the shared client does not expose. A full first page may not
// be the whole list, and the section says so.
const CDI_LIST_PAGE_SIZE = 10;
// The instance audit takes no window input; this matches the deliverability
// check's default lookback.
const SMS_HYGIENE_WINDOW_DAYS = 30;
// Braze's documented maximum page size for /sms/invalid_phone_numbers.
const SMS_INVALID_PAGE_SIZE = 500;

const CDI_FAILED_STATUSES = new Set(["error", "config_error"]);

/**
 * Data-health section for the instance audit. `asOf` is the audit's pinned
 * start time, so a resumed audit computes the same window and staleness as
 * an uninterrupted one.
 */
async function auditDataHealth(config, asOf) {
  const asOfMs = Number.isFinite(Date.parse(asOf)) ? Date.parse(asOf) : Date.now();
  return {
    cdi: await auditCdiIntegrations(config, asOfMs),
    sms_invalid_numbers: await auditInvalidPhoneNumbers(config, asOfMs)
  };
}

async function auditCdiIntegrations(config, asOfMs) {
  let list;
  try {
    list = await brazeGet({ config, endpoint: "/cdi/integrations" });
  } catch (err) {
    if (isPermissionRefusal(err)) {
      return { ...permissionSkipped("cdi.integration_list", "/cdi/integrations", err), integrations: [], findings: [] };
    }
    if (brazeErrorStatus(err) === 404) {
      return {
        status: "not_configured",
        integrations_checked: 0,
        integrations: [],
        findings: [],
        note: "Braze reports no Cloud Data Ingestion integrations for this workspace."
      };
    }
    return {
      status: "unavailable",
      reason: `Failed to fetch /cdi/integrations: ${err?.message ?? String(err)}`,
      integrations: [],
      findings: []
    };
  }

  const all = Array.isArray(list?.results) ? list.results : [];
  const checked = all.slice(0, MAX_SHORT_ARRAY);
  const integrations = [];
  const findings = [];
  let jobStatusSkip = null;

  for (const integ of checked) {
    const id = integ.integration_id ?? null;
    const row = {
      integration_id: id,
      integration_name: integ.integration_name ?? null,
      integration_type: integ.integration_type ?? null,
      warehouse_type: integ.warehouse_type ?? null,
      integration_status: integ.integration_status ?? null,
      last_job_status: integ.last_job_status ?? null,
      last_job_start_time: integ.last_job_start_time ?? null,
      next_scheduled_run: integ.next_scheduled_run ?? null,
      latest_job: null,
      job_history: "not_read",
      health: "unknown"
    };

    if (jobStatusSkip) {
      row.job_history = "skipped";
    } else if (id) {
      try {
        const response = await brazeGet({
          config,
          endpoint: `/cdi/integrations/${encodeURIComponent(id)}/job_sync_status`
        });
        const jobs = Array.isArray(response?.results) ? response.results : [];
        // Braze does not document the order, so pick the latest by time.
        const latest = [...jobs].sort((a, b) => jobTime(b) - jobTime(a))[0] ?? null;
        row.latest_job = latest
          ? {
              job_status: latest.job_status ?? null,
              sync_start_time: latest.sync_start_time ?? null,
              sync_finish_time: latest.sync_finish_time ?? null,
              rows_synced: latest.rows_synced ?? null,
              rows_failed_with_errors: latest.rows_failed_with_errors ?? null
            }
          : null;
        row.job_history = "read";
      } catch (err) {
        if (isPermissionRefusal(err)) {
          jobStatusSkip = permissionSkipped(
            "cdi.integration_job_status",
            "/cdi/integrations/{integration_id}/job_sync_status",
            err
          );
          row.job_history = "skipped";
        } else {
          row.job_history = "unavailable";
          row.job_history_error = err?.message ?? String(err);
        }
      }
    }

    // The job history is preferred; the list's own last_job_* fields are the
    // fallback when the job-status permission is missing.
    const status = String(row.latest_job?.job_status ?? row.last_job_status ?? "").toLowerCase() || null;
    const lastTime = Date.parse(
      row.latest_job?.sync_finish_time ?? row.latest_job?.sync_start_time ?? row.last_job_start_time ?? ""
    );
    const label = row.integration_name ?? id ?? "unnamed";

    if (status && CDI_FAILED_STATUSES.has(status)) {
      row.health = "failed";
      findings.push({
        integration_id: id,
        issue: "failed_sync",
        detail: `CDI integration "${label}" last sync ended with status ${status}, so no rows from it reached Braze.`
      });
    } else if (Number.isFinite(lastTime) && asOfMs - lastTime > CDI_STALE_DAYS * DAY_MS) {
      row.health = "stale";
      const days = Math.floor((asOfMs - lastTime) / DAY_MS);
      findings.push({
        integration_id: id,
        issue: "stale_sync",
        detail: `CDI integration "${label}" has not synced in ${days} days. Check whether it is paused or failing to start.`
      });
    } else if (status === "partial") {
      row.health = "partial";
      findings.push({
        integration_id: id,
        issue: "partial_sync",
        detail: `CDI integration "${label}" last sync was partial: ${row.latest_job?.rows_failed_with_errors ?? "some"} rows failed with errors.`
      });
    } else if (status) {
      row.health = "ok";
    }

    integrations.push(row);
  }

  const notes = [];
  if (all.length >= CDI_LIST_PAGE_SIZE) {
    notes.push(
      `Braze returned a full page of ${CDI_LIST_PAGE_SIZE} integrations. Braze pages this list through a Link header ` +
        "that Orbit does not follow yet, so there may be more integrations than were checked."
    );
  }
  if (all.length > checked.length) {
    notes.push(`Checked the first ${checked.length} of ${all.length} integrations.`);
  }
  if (integrations.some((r) => r.health === "unknown")) {
    notes.push("An integration with health unknown has no sync on record that Braze reported.");
  }

  return {
    status: "ok",
    integrations_checked: integrations.length,
    list_complete: all.length < CDI_LIST_PAGE_SIZE && all.length === checked.length,
    stale_after_days: CDI_STALE_DAYS,
    job_status_check: jobStatusSkip ?? { status: integrations.length > 0 ? "ok" : "not_needed" },
    integrations,
    findings,
    notes
  };
}

function jobTime(job) {
  const t = Date.parse(job?.sync_start_time ?? job?.sync_finish_time ?? "");
  return Number.isFinite(t) ? t : -Infinity;
}

async function auditInvalidPhoneNumbers(config, asOfMs) {
  const endDate = new Date(asOfMs).toISOString().slice(0, 10);
  const startDate = new Date(Date.parse(endDate) - SMS_HYGIENE_WINDOW_DAYS * DAY_MS).toISOString().slice(0, 10);
  const window = { start_date: startDate, end_date: endDate, days: SMS_HYGIENE_WINDOW_DAYS };

  try {
    const { items, truncated, pages_fetched: pagesFetched } = await brazePaginateList({
      config,
      endpoint: "/sms/invalid_phone_numbers",
      params: { start_date: startDate, end_date: endDate },
      itemsKey: "sms",
      walkOffset: true,
      pageSize: SMS_INVALID_PAGE_SIZE
    });
    const byReason = {};
    for (const item of items) {
      const reason = item?.reason ?? "unspecified";
      byReason[reason] = (byReason[reason] ?? 0) + 1;
    }
    return {
      status: "ok",
      window,
      // Counted, never listed: the numbers themselves are personal data.
      invalid_numbers: items.length,
      complete: !truncated,
      pages_fetched: pagesFetched,
      by_reason: byReason,
      note: truncated
        ? `Stopped after ${pagesFetched} pages, so ${items.length} is a floor, not a total.`
        : null
    };
  } catch (err) {
    if (isPermissionRefusal(err)) {
      return { ...permissionSkipped("sms.invalid_phone_numbers", "/sms/invalid_phone_numbers", err), window };
    }
    return {
      status: "unavailable",
      window,
      reason: `Failed to fetch /sms/invalid_phone_numbers: ${err?.message ?? String(err)}`
    };
  }
}

/**
 * Read each seed's subscription group states from GET /subscription/user/status.
 * One call per seed, because the shared client cannot send repeated
 * `external_id[]` params. Stops at the first permission refusal.
 *
 * Returns { check, byIndex } where byIndex[i] is the per-profile block for
 * users[i].
 */
async function readSeedSubscriptionStates(config, users) {
  const permission = "subscription.groups.get";
  const endpoint = "/subscription/user/status";
  const byIndex = new Array(users.length).fill(null);
  const flagged = [];
  let skip = null;
  let checkedCount = 0;
  let errorCount = 0;

  for (let i = 0; i < users.length; i += 1) {
    const user = users[i];
    const emailGloballyUnsubscribed = String(user?.email_subscribe ?? "").toLowerCase() === "unsubscribed";
    const base = { email_globally_unsubscribed: emailGloballyUnsubscribed };

    if (skip) {
      byIndex[i] = { status: "skipped", ...base, reason: skip.reason };
      continue;
    }
    if (i >= MAX_SHORT_ARRAY) {
      byIndex[i] = { status: "not_checked", ...base, reason: `Only the first ${MAX_SHORT_ARRAY} seeds are checked per call.` };
      continue;
    }
    const params = user?.external_id ? { external_id: user.external_id } : user?.email ? { email: user.email } : null;
    if (!params) {
      byIndex[i] = { status: "not_checked", ...base, reason: "No external_id or email to look up." };
      continue;
    }

    try {
      const response = await brazeGet({ config, endpoint, params: { ...params, limit: 100 } });
      const returned = Array.isArray(response?.users) ? response.users : [];
      // Match the seed exactly. A response that names a different user is
      // not this seed's state, and borrowing it would be a guess.
      const match = params.external_id
        ? returned.find((u) => u?.external_id === params.external_id)
        : returned.find((u) => u?.email === params.email) ?? (returned.length === 1 ? returned[0] : null);
      const groups = (Array.isArray(match?.subscription_groups) ? match.subscription_groups : []).map((g) => ({
        id: g?.id ?? null,
        name: g?.name ?? null,
        channel: g?.channel ?? null,
        status: g?.status ?? null
      }));
      const unsubscribed = groups.filter((g) => String(g.status ?? "").toLowerCase() === "unsubscribed");
      byIndex[i] = {
        status: "checked",
        ...base,
        groups,
        unsubscribed_groups: unsubscribed,
        possibly_truncated: groups.length >= 100
      };
      checkedCount += 1;
      for (const g of unsubscribed) {
        flagged.push({
          external_id: user.external_id ?? null,
          email: user.email ?? null,
          group_id: g.id,
          group_name: g.name,
          channel: g.channel,
          issue: "unsubscribed_from_group"
        });
      }
      if (emailGloballyUnsubscribed) {
        flagged.push({
          external_id: user.external_id ?? null,
          email: user.email ?? null,
          group_id: null,
          group_name: null,
          channel: "email",
          issue: "globally_unsubscribed_from_email"
        });
      }
    } catch (err) {
      if (isPermissionRefusal(err)) {
        skip = permissionSkipped(permission, endpoint, err);
        byIndex[i] = { status: "skipped", ...base, reason: skip.reason };
      } else {
        errorCount += 1;
        byIndex[i] = { status: "unavailable", ...base, reason: `Failed to fetch ${endpoint}: ${err?.message ?? String(err)}` };
      }
    }
  }

  const check = skip
    ? { ...skip, users_checked: 0, flagged_seeds: [] }
    : {
        status: errorCount > 0 ? "partial" : "ok",
        permission,
        users_checked: checkedCount,
        users_not_checked: users.length - checkedCount,
        flagged_seeds: flagged,
        note:
          "Braze lists only the groups with a status change in a user's history, so a group missing from a " +
          "seed's list has no recorded state for that seed, which is not the same as unsubscribed. A seed " +
          "globally unsubscribed from email gets no email from any group, whatever the group state says."
      };

  // "ready" is a claim about every seed, so it needs every seed read in
  // full: no lookup error, no seed dropped by the cap or for lack of an
  // identifier, and no group list that may have been cut at 100. A known
  // negative still wins on partial coverage; otherwise a partial read says
  // so rather than passing.
  const truncatedLists = byIndex.some((row) => row?.possibly_truncated === true);
  const fullCoverage = !skip && errorCount === 0 && checkedCount === users.length && !truncatedLists;
  let readiness = "not_checked";
  if (!skip && flagged.length > 0) readiness = "needs_attention";
  else if (fullCoverage && checkedCount > 0) readiness = "ready";
  else if (!skip && checkedCount > 0) readiness = "incomplete";

  return { check, byIndex, readiness };
}

// ---------------------------------------------------------------------------
// 2. Canvas / Campaign Deep Read
// ---------------------------------------------------------------------------

export async function readBrazeCanvas({ config, canvasId }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  if (!canvasId) {
    return { status: "needs_inputs", missing: ["canvas_id"], message: "Provide a Canvas ID." };
  }

  const details = await brazeGet({
    config,
    endpoint: "/canvas/details",
    params: { canvas_id: canvasId }
  });

  // Map to Orbit program model
  const orbitPlan = reverseMapCanvasToOrbit(details);

  return {
    status: "ok",
    canvas: {
      id: canvasId,
      name: details.name,
      description: details.description,
      draft: details.draft,
      tags: details.tags ?? [],
      created_at: details.created_at,
      updated_at: details.updated_at,
      archived: details.archived,
      steps: details.steps ?? [],
      variants: details.variants ?? [],
      entry_schedule: details.schedule_type,
      first_entry: details.first_entry,
      last_entry: details.last_entry,
      dashboard_url: buildDashboardUrl(config.brazeRestEndpoint, "canvas", canvasId)
    },
    orbit_message_plan: orbitPlan
  };
}

export async function readBrazeCampaign({ config, campaignId }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  if (!campaignId) {
    return { status: "needs_inputs", missing: ["campaign_id"], message: "Provide a Campaign ID." };
  }

  const details = await brazeGet({
    config,
    endpoint: "/campaigns/details",
    params: { campaign_id: campaignId }
  });

  return {
    status: "ok",
    campaign: {
      id: campaignId,
      name: details.name,
      description: details.description,
      draft: details.draft ?? details.is_draft,
      tags: details.tags ?? [],
      channels: details.channels ?? [],
      created_at: details.created_at,
      updated_at: details.updated_at,
      archived: details.archived,
      schedule_type: details.schedule_type,
      messages: details.messages ?? {},
      conversion_behaviors: details.conversion_behaviors ?? [],
      dashboard_url: buildDashboardUrl(config.brazeRestEndpoint, "campaigns", campaignId)
    }
  };
}

// ---------------------------------------------------------------------------
// 3. Segment Analysis
// ---------------------------------------------------------------------------

export async function analyseSegments({ config, includeDataSeries = false, days = 30 }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  const segments = await safeList(config, "/segments/list", "segments");
  if (segments.authFailed) return authFailedResponse(segments);
  const segmentItems = segments.items;

  const enriched = [];
  for (const seg of segmentItems) {
    const entry = {
      id: seg.id,
      name: seg.name,
      analytics_tracking_enabled: seg.analytics_tracking_enabled
    };

    // Get details for each segment
    try {
      const details = await brazeGet({
        config,
        endpoint: "/segments/details",
        params: { segment_id: seg.id }
      });
      entry.description = details.description;
      entry.tags = details.tags;
      entry.created_at = details.created_at;
      entry.updated_at = details.updated_at;
    } catch {
      entry._error = "Could not fetch details";
    }

    // Optionally get data series for size trends
    if (includeDataSeries && seg.analytics_tracking_enabled) {
      try {
        const endingAt = new Date().toISOString();
        const series = await brazeGet({
          config,
          endpoint: "/segments/data_series",
          params: { segment_id: seg.id, length: days, ending_at: endingAt }
        });
        const data = series.data ?? [];
        entry.size_current = data.length > 0 ? data[data.length - 1].size : null;
        entry.size_trend = data.map((d) => ({ date: d.time, size: d.size }));
      } catch {
        entry._error_data_series = "Could not fetch data series";
      }
    }

    enriched.push(entry);
  }

  // Analysis
  const warnings = [];
  const noTracking = enriched.filter((s) => !s.analytics_tracking_enabled);
  if (noTracking.length > 0) {
    warnings.push(`${noTracking.length} segment(s) have analytics tracking disabled — size data unavailable.`);
  }

  return {
    status: "ok",
    total_segments: segmentItems.length,
    segments: enriched,
    warnings
  };
}

// ---------------------------------------------------------------------------
// 4. Content Block Inventory & Dedup
// ---------------------------------------------------------------------------

export async function auditContentBlocks({ config, fetchContent = false, resumeState, shouldYield }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  const yieldIf = typeof shouldYield === "function" ? shouldYield : () => false;

  // Resume scaffolding — the expensive part is per-block content
  // fetches (N × 1 API call each). Checkpoint after each enrichment
  // iteration so a large workspace can resume mid-audit.
  let blockItems;
  let enriched;
  let nextIndex;

  if (resumeState) {
    blockItems = resumeState.block_items;
    enriched = resumeState.enriched;
    nextIndex = resumeState.next_index;
  } else {
    const blocks = await safeList(config, "/content_blocks/list", "content_blocks");
    if (blocks.authFailed) return authFailedResponse(blocks);
    blockItems = blocks.items;
    enriched = [];
    nextIndex = 0;
  }

  for (let i = nextIndex; i < blockItems.length; i += 1) {
    const block = blockItems[i];
    const entry = {
      id: block.content_block_id ?? block.id,
      name: block.content_block_name ?? block.name,
      content_type: block.content_type,
      created_at: block.created_at,
      last_edited: block.last_edited,
      tags: block.tags ?? []
    };

    if (fetchContent) {
      try {
        const info = await brazeGet({
          config,
          endpoint: "/content_blocks/info",
          params: { content_block_id: entry.id }
        });
        entry.content = info.content;
        entry.content_length = info.content?.length ?? 0;
        entry.liquid_tag = info.liquid_tag;
        entry.issues = analyseContentBlockContent(info.content);
      } catch {
        entry._error = "Could not fetch content";
      }
    }

    enriched.push(entry);

    // Yield check after each block so we stay inside the budget.
    if (i + 1 < blockItems.length && yieldIf()) {
      return {
        status: "continuation_required",
        audit_partial: {
          progress: `${enriched.length}/${blockItems.length} blocks audited`,
          enriched_count: enriched.length,
          total: blockItems.length
        },
        resume_state: {
          block_items: blockItems,
          enriched,
          next_index: i + 1
        }
      };
    }
  }

  // Find potential duplicates by name similarity
  const duplicates = findDuplicateNames(enriched.map((b) => b.name));

  // Find stale blocks (not edited in 180+ days)
  const staleThreshold = Date.now() - 180 * 24 * 60 * 60 * 1000;
  const stale = enriched.filter((b) => {
    const edited = b.last_edited ? new Date(b.last_edited).getTime() : 0;
    return edited > 0 && edited < staleThreshold;
  });

  return {
    status: "ok",
    total_blocks: blockItems.length,
    content_blocks: enriched,
    potential_duplicates: duplicates,
    stale_blocks: stale.map((b) => ({ id: b.id, name: b.name, last_edited: b.last_edited })),
    summary: {
      total: blockItems.length,
      stale_count: stale.length,
      duplicate_groups: duplicates.length
    }
  };
}

// ---------------------------------------------------------------------------
// 5. Data Model Validation
// ---------------------------------------------------------------------------

export async function validateBrazeData({ config, requiredAttributes = [], requiredEvents = [] }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  // Serial to share rate limiter; propagate auth failures.
  const events = await safeList(config, "/events/list", "events");
  if (events.authFailed) return authFailedResponse(events);
  const attributes = await safeListAttributes(config);
  if (attributes.authFailed) return authFailedResponse(attributes);

  const eventItems = events.items;
  const attributeItems = attributes.items;
  const eventNames = new Set(eventItems.map((e) => e.name ?? e));
  const customAttributeNames = new Set(attributeItems.map((a) => a.name ?? a));
  const standardAttributeNames = new Set(BRAZE_STANDARD_ATTRIBUTES);

  const missingEvents = requiredEvents.filter((e) => !eventNames.has(e));
  const missingAttributes = requiredAttributes.filter(
    (a) => !customAttributeNames.has(a) && !standardAttributeNames.has(a)
  );

  const foundEvents = requiredEvents.filter((e) => eventNames.has(e));
  const foundAttributes = requiredAttributes
    .filter((a) => customAttributeNames.has(a) || standardAttributeNames.has(a))
    .map((a) => ({
      name: a,
      type: customAttributeNames.has(a) ? "custom" : "standard",
      liquid: customAttributeNames.has(a)
        ? `{{custom_attribute.\${${a}}}}`
        : `{{\${${a}}}}`
    }));

  return {
    status: missingEvents.length === 0 && missingAttributes.length === 0 ? "ok" : "warnings",
    available: {
      custom_events: eventItems.map((e) => e.name ?? e),
      custom_attributes: attributeItems.map((a) => a.name ?? a),
      standard_attributes: BRAZE_STANDARD_ATTRIBUTES
    },
    validation: {
      required_events: requiredEvents,
      found_events: foundEvents,
      missing_events: missingEvents,
      required_attributes: requiredAttributes,
      found_attributes: foundAttributes,
      missing_attributes: missingAttributes
    },
    message: missingEvents.length > 0 || missingAttributes.length > 0
      ? `Missing: ${[...missingEvents.map((e) => `event "${e}"`), ...missingAttributes.map((a) => `attribute "${a}"`)].join(", ")}. Verify these exist in Braze before launch. (Standard Braze profile fields like first_name, country, time_zone are now included in this check; if still listed missing, they're not standard either.)`
      : "All required events and attributes are present in Braze (custom + standard checked)."
  };
}

// ---------------------------------------------------------------------------
// 6. Deliverability Health Check
// ---------------------------------------------------------------------------

// Braze's /email/hard_bounces and /email/unsubscribes default to limit=100 and
// max out at 500 per request, with `offset` for the rest. Asking for neither
// silently returns the first 100 and no indication there are more. A capped list read as a
// count is worse than no count: it understates, plausibly, and forever.
const EMAIL_EVENT_PAGE_SIZE = 500;
const EMAIL_EVENT_MAX_PAGES = 40; // 20,000 records, then we say so rather than lie

async function fetchAllEmailEvents({ config, endpoint, startDate, endDate }) {
  const emails = [];
  let truncated = false;
  let pages = 0;

  for (; pages < EMAIL_EVENT_MAX_PAGES; pages += 1) {
    const page = await safeCall(() => brazeGet({
      config,
      endpoint,
      params: {
        start_date: startDate,
        end_date: endDate,
        limit: EMAIL_EVENT_PAGE_SIZE,
        offset: pages * EMAIL_EVENT_PAGE_SIZE
      }
    }));
    if (page.authFailed) return { authFailed: true, page };

    const batch = page.value?.emails ?? [];
    emails.push(...batch);
    // A short page is the last page. Braze gives no total and no cursor.
    if (batch.length < EMAIL_EVENT_PAGE_SIZE) return { emails, truncated, pages: pages + 1 };
  }

  truncated = true;
  return { emails, truncated, pages };
}

export async function checkDeliverability({ config, days = 30 }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  const endDate = new Date().toISOString().split("T")[0];
  const startDate = new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString().split("T")[0];

  // Serial to share rate limiter; propagate auth failures.
  const bounces = await fetchAllEmailEvents({
    config,
    endpoint: "/email/hard_bounces",
    startDate,
    endDate
  });
  if (bounces.authFailed) return authFailedResponse(bounces.page);

  const unsubscribes = await fetchAllEmailEvents({
    config,
    endpoint: "/email/unsubscribes",
    startDate,
    endDate
  });
  if (unsubscribes.authFailed) return authFailedResponse(unsubscribes.page);

  const bounceEmails = bounces.emails;
  const unsubEmails = unsubscribes.emails;

  // Thresholds are expressed per day so they mean the same thing at days=7 and
  // days=90. The old fixed numbers were written for a 30-day window and applied
  // to every window, so a long lookback always read "needs_attention" and a
  // short one always read "healthy".
  const perDay = (n) => n / Math.max(days, 1);
  const bouncesPerDay = perDay(bounceEmails.length);
  const unsubsPerDay = perDay(unsubEmails.length);

  const warnings = [];
  if (bouncesPerDay > 50 / 30) {
    warnings.push(`High bounce volume: ${bounceEmails.length} hard bounces in the last ${days} days (${bouncesPerDay.toFixed(1)}/day). Review list hygiene.`);
  }
  if (unsubsPerDay > 100 / 30) {
    warnings.push(`High unsubscribe volume: ${unsubEmails.length} unsubscribes in the last ${days} days (${unsubsPerDay.toFixed(1)}/day). Review frequency and content relevance.`);
  }
  if (bounces.truncated || unsubscribes.truncated) {
    warnings.push(`Counts are TRUNCATED at ${EMAIL_EVENT_MAX_PAGES * EMAIL_EVENT_PAGE_SIZE} records and are a floor, not a total. Narrow the window with a smaller "days".`);
  }

  return {
    status: "ok",
    period: { start: startDate, end: endDate, days },
    hard_bounces: {
      count: bounceEmails.length,
      count_is_exact: !bounces.truncated,
      per_day: Number(bouncesPerDay.toFixed(2)),
      recent: bounceEmails.slice(0, 10)
    },
    unsubscribes: {
      count: unsubEmails.length,
      count_is_exact: !unsubscribes.truncated,
      per_day: Number(unsubsPerDay.toFixed(2)),
      recent: unsubEmails.slice(0, 10)
    },
    health: bouncesPerDay < 10 / 30 && unsubsPerDay < 50 / 30 ? "healthy" : "needs_attention",
    health_basis:
      "VOLUME, not rate. These endpoints carry no send total, so this cannot tell a healthy 0.2% bounce rate from an alarming 5% one — a busy account will read 'needs_attention' purely for sending more. Divide by sends (canvas/campaign data series) before acting, and read spam complaints in Google Postmaster Tools, which is what Gmail and Yahoo actually enforce on.",
    warnings,
    recommendations: buildDeliverabilityRecommendations(bounceEmails.length, unsubEmails.length, days)
  };
}

// ---------------------------------------------------------------------------
// 7. Test User Profile Lookup
// ---------------------------------------------------------------------------

export async function validateTestUsers({ config, userIds = [], emails = [] }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  if (userIds.length === 0 && emails.length === 0) {
    return {
      status: "needs_inputs",
      missing: ["user_ids or emails"],
      message: "Provide at least one external_id or email address to look up."
    };
  }

  // Braze /users/export/ids accepts external_ids as an array, but
  // email_address as a single string per request — so loop emails serially.
  // Previously the code passed emails as an array, which Braze rejected with
  // 400 "email_address must be a string". Fixed May 2026.
  const allUsers = [];

  if (userIds.length > 0) {
    const response = await brazePost({
      config,
      endpoint: "/users/export/ids",
      body: { external_ids: userIds }
    });
    if (response.users) allUsers.push(...response.users);
  }

  for (const email of emails) {
    const response = await brazePost({
      config,
      endpoint: "/users/export/ids",
      body: { email_address: email }
    });
    if (response.users) allUsers.push(...response.users);
  }

  const isPopulated = (value) => {
    if (value == null) return false;
    if (value === "") return false;
    if (Array.isArray(value) && value.length === 0) return false;
    if (typeof value === "object" && Object.keys(value).length === 0) return false;
    return true;
  };

  const profiles = allUsers.map((user) => {
    const attributes = user.custom_attributes ?? {};
    const populatedCustomAttributes = Object.keys(attributes).filter((k) => isPopulated(attributes[k]));
    const emptyCustomAttributes = Object.keys(attributes).filter((k) => !isPopulated(attributes[k]));

    // Surface ALL Braze standard fields with their actual values so callers
    // can see populated vs empty status across every standard field, not just
    // a hand-picked subset of identity fields.
    const standardFields = {};
    for (const field of BRAZE_STANDARD_ATTRIBUTES) {
      standardFields[field] = user[field] ?? null;
    }
    const populatedStandardFields = BRAZE_STANDARD_ATTRIBUTES.filter((f) => isPopulated(standardFields[f]));
    const emptyStandardFields = BRAZE_STANDARD_ATTRIBUTES.filter((f) => !isPopulated(standardFields[f]));

    return {
      external_id: user.external_id,
      email: user.email,
      standard_fields: standardFields,
      custom_attributes: attributes,
      populated_standard_fields: populatedStandardFields,
      empty_standard_fields: emptyStandardFields,
      populated_custom_attributes: populatedCustomAttributes,
      empty_custom_attributes: emptyCustomAttributes,
      counts: {
        standard_fields_total: BRAZE_STANDARD_ATTRIBUTES.length,
        standard_fields_populated: populatedStandardFields.length,
        custom_attributes_total: Object.keys(attributes).length,
        custom_attributes_populated: populatedCustomAttributes.length
      },
      missing_common_fields: findMissingCommonFields(user),
      subscription_groups: user.subscription_groups ?? []
    };
  });

  const warnings = [];
  const usersWithMissingFields = profiles.filter((p) => p.missing_common_fields.length > 0);
  if (usersWithMissingFields.length > 0) {
    warnings.push(`${usersWithMissingFields.length} test user(s) have missing common personalisation fields.`);
  }

  // Subscription group states per seed. Additive: a seed that is
  // unsubscribed from a group will not receive that group's sends, which a
  // populated profile alone cannot show.
  const subscription = await readSeedSubscriptionStates(config, allUsers);
  profiles.forEach((profile, i) => {
    profile.subscription_group_states = subscription.byIndex[i];
  });
  const flaggedSeeds = new Set(
    (subscription.check.flagged_seeds ?? []).map((f) => f.external_id ?? f.email)
  );
  if (flaggedSeeds.size > 0) {
    warnings.push(
      `${flaggedSeeds.size} test user(s) are unsubscribed from a subscription group or from email globally, so some sends will not reach them.`
    );
  }

  return {
    status: "ok",
    profiles,
    warnings,
    qa_readiness: profiles.every((p) => p.missing_common_fields.length === 0) ? "ready" : "needs_attention",
    subscription_check: subscription.check,
    subscription_readiness: subscription.readiness
  };
}

// ---------------------------------------------------------------------------
// 8. Template Collision Detection (enhanced sync)
// ---------------------------------------------------------------------------

export async function checkTemplateCollision({ config, templateName }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  const templates = await safeList(config, "/templates/email/list", "templates");
  if (templates.authFailed) return authFailedResponse(templates);
  const existing = templates.items.find(
    (t) => (t.template_name ?? t.name)?.toLowerCase() === templateName?.toLowerCase()
  );

  if (!existing) {
    // "no_collision" is the green light to CREATE. It must never be said off
    // a partial read: the whole point of this tool is to stop a duplicate,
    // and a name that sits past the last page read is exactly the name that
    // duplicates. A capped walk is an unknown, not an absence.
    if (templates.truncated) {
      return {
        status: "not_found_in_partial_list",
        template_name: templateName,
        templates_read: templates.items.length,
        message:
          `Read ${templates.items.length} template(s) before hitting the page cap and did not find ` +
          `"${templateName}" among them. That is NOT a clear name — the rest of the library was ` +
          "not read. Narrow the search in the Braze dashboard, or raise the page cap, before creating."
      };
    }
    return { status: "no_collision", template_name: templateName };
  }

  // Fetch full content for diff
  const templateId = existing.id ?? existing.email_template_id;
  let existingContent = null;
  try {
    const info = await brazeGet({
      config,
      endpoint: "/templates/email/info",
      params: { email_template_id: templateId }
    });
    existingContent = {
      subject: info.subject,
      preheader: info.preheader,
      body_length: info.body?.length ?? 0,
      updated_at: info.updated_at ?? info.created_at
    };
  } catch {
    // Content fetch is best-effort
  }

  return {
    status: "collision_found",
    template_name: templateName,
    existing_template: {
      id: templateId,
      name: existing.template_name ?? existing.name,
      created_at: existing.created_at,
      ...existingContent
    },
    message: `Template "${templateName}" already exists in Braze (ID: ${templateId}). Use orbit_sync_to_braze with target:"email_template" to update it, or choose a different name.`
  };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/**
 * Wrap a Braze list call. Returns one of:
 *  - { items: [...], error: null, authFailed: false } on success
 *  - { items: [], error: "...", authFailed: true, authStatus: 401 } on 401/403
 *  - { items: [], error: "...", authFailed: false } on any other error
 *
 * Auth failures ARE propagated so callers can distinguish "workspace is
 * empty" from "credentials are rejected". Other errors are captured but
 * non-fatal: a missing endpoint won't blow up the whole audit.
 */
/**
 * The 0-indexed `?page=` list endpoints. None of them advertises a
 * continuation token, so a single call returns page 0 and is indistinguishable
 * from a complete read — which is how an audit came to accuse a live
 * conversion event of not existing, and to report `truncated: false` after
 * auditing 100 of 300 campaigns.
 */
const WALK_PAGES_ENDPOINTS = new Set([
  "/campaigns/list",
  "/canvas/list",
  "/segments/list",
  "/events/list"
]);

/**
 * The `limit` / `offset` list endpoints. Same failure as the `?page=` set
 * above and one step worse: they cap at 100 per call by DEFAULT, so a bare
 * call returns a round number that looks like a complete small workspace.
 */
const WALK_OFFSET_ENDPOINTS = new Set([
  "/templates/email/list",
  "/content_blocks/list"
]);

async function safeList(config, endpoint, itemsKey, { maxPages = 20 } = {}) {
  try {
    if (WALK_PAGES_ENDPOINTS.has(endpoint)) {
      const { items, truncated } = await brazePaginateList({
        config,
        endpoint,
        itemsKey,
        walkPages: true,
        maxPages
      });
      return { items, truncated, error: null, authFailed: false };
    }
    if (WALK_OFFSET_ENDPOINTS.has(endpoint)) {
      const { items, truncated } = await brazePaginateList({
        config,
        endpoint,
        itemsKey,
        walkOffset: true,
        maxPages
      });
      return { items, truncated, error: null, authFailed: false };
    }
    const response = await brazeGet({ config, endpoint });
    return { items: response[itemsKey] ?? [], truncated: false, error: null, authFailed: false };
  } catch (err) {
    return classifyBrazeError(err, endpoint);
  }
}

async function safeListAttributes(config) {
  // /custom_attributes is cursor-paginated: each page returns up to 50 items
  // plus a `next_cursor` field when more pages exist. A single brazeGet call
  // only retrieves the first page (50 attrs), silently dropping the rest.
  // brazePaginateList follows next_cursor until exhausted (or maxPages).
  try {
    const { items, truncated } = await brazePaginateList({
      config,
      endpoint: "/custom_attributes",
      itemsKey: "attributes",
      maxPages: 20  // 20 × 50 = 1,000 attrs — well beyond any real workspace
    });
    return { items, truncated, error: null, authFailed: false };
  } catch (err) {
    return classifyBrazeError(err, "/custom_attributes");
  }
}

async function safeCall(fn) {
  try {
    const value = await fn();
    return { value, error: null, authFailed: false };
  } catch (err) {
    const classified = classifyBrazeError(err, "safeCall");
    return { value: null, error: classified.error, authFailed: classified.authFailed, authStatus: classified.authStatus };
  }
}

/**
 * Classify a thrown Braze error into the safeList shape.
 * `brazeGet` throws "Braze API <status> on <METHOD> <endpoint>: <msg>"
 * so we extract the status code from the message if present.
 */
function classifyBrazeError(err, endpoint) {
  const message = err?.message ?? String(err);
  const statusMatch = message.match(/Braze API (\d{3})/);
  const status = statusMatch ? Number(statusMatch[1]) : null;
  const authFailed = status === 401 || status === 403;
  return {
    items: [],
    error: `Failed to fetch ${endpoint}: ${message}`,
    authFailed,
    authStatus: status,
    authMessage: authFailed
      ? `Braze returned ${status} on ${endpoint}. Verify braze_api_key is correct and has the required endpoint permissions.`
      : null
  };
}

function categoriseByStatus(items) {
  const active = items.filter((i) => !i.draft && !i.archived);
  const draft = items.filter((i) => i.draft);
  const archived = items.filter((i) => i.archived);
  return { active: active.length, draft: draft.length, archived: archived.length };
}

function checkNamingConventions(items) {
  const issues = [];

  for (const item of items) {
    const name = item.name ?? "";
    if (!name) {
      issues.push({ type: item.type, id: item.id, name, issue: "Empty name" });
    } else if (name.length > 100) {
      issues.push({ type: item.type, id: item.id, name, issue: "Name exceeds 100 characters" });
    } else if (/^\s|\s$/.test(name)) {
      issues.push({ type: item.type, id: item.id, name, issue: "Leading or trailing whitespace" });
    }
  }

  return issues;
}

function analyseContentBlockContent(content) {
  if (!content) return [];
  const issues = [];

  // Check for Liquid output tags ({{ ... }}) that render user data without
  // a default fallback. Covers all common Braze Liquid patterns:
  //   {{first_name}}                             — direct attribute
  //   {{ ${first_name} }}                        — Braze ${} syntax
  //   {{custom_attribute.${some_field}}}         — nested Braze
  //   {{ event_properties.${x} }}                — event properties
  //
  // Excludes {% ... %} logic tags, which don't output user data directly.
  // A variable is considered safe if it contains `default:` or `| default:`.
  const liquidOutputs = content.match(/\{\{(?!%)[^}]+\}\}/g) ?? [];
  const noFallback = liquidOutputs.filter((v) => {
    // Skip tags that are purely static (hardcoded strings, numeric, boolean)
    if (/^\{\{\s*["'].*["']\s*\}\}$/.test(v)) return false;
    if (/^\{\{\s*-?\d+(\.\d+)?\s*\}\}$/.test(v)) return false;
    // Require a default filter
    return !/\|\s*default\s*:/i.test(v);
  });
  if (noFallback.length > 0) {
    issues.push(`${noFallback.length} Liquid variable(s) without fallback defaults`);
  }

  // Check for broken image references
  if (content.includes('src=""') || content.includes("src=''")) {
    issues.push("Empty image src attribute detected");
  }

  // Check for http:// (should be https://)
  if (/src=["']http:\/\//i.test(content)) {
    issues.push("Non-HTTPS image URL detected — may be blocked by email clients");
  }

  return issues;
}

function findDuplicateNames(names) {
  const normalised = new Map();
  for (const name of names) {
    const key = name?.toLowerCase().replace(/[\s_-]+/g, "").trim() ?? "";
    if (!normalised.has(key)) normalised.set(key, []);
    normalised.get(key).push(name);
  }
  return [...normalised.values()].filter((group) => group.length > 1);
}

function findMissingCommonFields(user) {
  const common = ["first_name", "email"];
  const missing = [];
  for (const field of common) {
    if (!user[field] && !user.custom_attributes?.[field]) {
      missing.push(field);
    }
  }
  return missing;
}

function buildDeliverabilityRecommendations(bounceCount, unsubCount, days) {
  const recs = [];
  const perDay = (n) => n / Math.max(days, 1);

  if (perDay(bounceCount) > 50 / 30) {
    // NOT "build a bounce suppression segment". Braze already flags a
    // hard-bounced address on the profile and stops sending to it, so that
    // advice is a no-op here and reads as a prerequisite it is not. The
    // actionable half is upstream: bad addresses keep arriving.
    recs.push("Fix email validation at the source — signup forms and imports are admitting invalid addresses. Braze already auto-suppresses hard bounces, so suppression is not the gap; intake is.");
  }
  if (perDay(unsubCount) > 100 / 30) {
    recs.push("Review send frequency — high unsubscribes often signal over-messaging.");
    recs.push("Audit email content relevance and personalisation quality.");
    recs.push("Consider implementing a preference center if not already in place.");
  }
  if (perDay(bounceCount) < 10 / 30 && perDay(unsubCount) < 50 / 30) {
    recs.push("Bounce and unsubscribe volume look healthy. Continue monitoring.");
  }

  // Always true, and the thing this tool cannot see for itself.
  recs.push("Divide these counts by actual sends before judging them — volume is not a rate. Spam complaints, not bounces, are what Gmail and Yahoo enforce on; read those in Google Postmaster Tools.");
  return recs;
}

function reverseMapCanvasToOrbit(canvasDetails) {
  const steps = canvasDetails.steps ?? [];
  const messages = [];
  let order = 0;

  for (const step of steps) {
    if (step.type === "message" || step.messages) {
      order++;
      const channels = [];
      if (step.messages) {
        for (const [channel] of Object.entries(step.messages)) {
          channels.push(channel);
        }
      }

      messages.push({
        id: step.id ?? `step-${order}`,
        sequence_order: order,
        channel: channels[0] ?? "email",
        name: step.name ?? `Step ${order}`,
        timing: step.delay ? `${step.delay.delay} ${step.delay.unit ?? "seconds"}` : (order === 1 ? "immediately" : "TBD"),
        goal: `Mapped from Braze Canvas step "${step.name ?? step.id}"`,
        cta: "TBD — review in Orbit"
      });
    }
  }

  return {
    version: "1.0.0",
    type: "message_plan",
    program_name: canvasDetails.name ?? "Imported Canvas",
    platform: "braze",
    objective: canvasDetails.description ?? "Imported from existing Braze Canvas",
    audience: "TBD — review entry criteria in Braze",
    messages,
    _source: "braze_canvas_import",
    _canvas_id: canvasDetails.id
  };
}

// ---------------------------------------------------------------------------
// 9. User Profile Export (audit / drift detection)
// ---------------------------------------------------------------------------

/**
 * Read raw Braze profiles by external_id for audit / drift-detection use
 * cases. Pass-through wrapper around POST /users/export/ids — returns the
 * profile payloads as Braze stores them, with no QA-style filtering layered
 * on top (for QA-flavoured "are test users populated" checks, use
 * validateTestUsers instead).
 *
 * Braze accepts up to 50 external_ids per call; callers must batch larger
 * sets themselves.
 */
export async function exportUserById({ config, externalIds = [], fieldsToExport = null }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  if (!Array.isArray(externalIds) || externalIds.length === 0) {
    return {
      status: "needs_inputs",
      missing: ["external_ids"],
      message: "Provide at least one external_id."
    };
  }
  if (externalIds.length > 50) {
    return {
      status: "needs_inputs",
      missing: ["external_ids"],
      message: `Braze accepts a maximum of 50 external_ids per call. Got ${externalIds.length}. Batch the request.`
    };
  }

  const body = { external_ids: externalIds };
  if (Array.isArray(fieldsToExport) && fieldsToExport.length > 0) {
    body.fields_to_export = fieldsToExport;
  }

  const response = await brazePost({
    config,
    endpoint: "/users/export/ids",
    body
  });

  const users = response.users ?? [];
  const foundIds = new Set(users.map((u) => u.external_id));
  const notFound = externalIds.filter((id) => !foundIds.has(id));

  return {
    status: "ok",
    requested: externalIds.length,
    found: users.length,
    not_found: notFound,
    users
  };
}

// ---------------------------------------------------------------------------
// 10. Segment Filter Read (audit segment targeting logic)
// ---------------------------------------------------------------------------

/**
 * Read a single Braze segment's full definition — name, description,
 * filter logic, tags, timestamps, and analytics-tracking status. Used
 * for segment-filter audits where you need to confirm a segment's
 * targeting logic against canonical attribute names and expected values,
 * or for importing an existing segment definition into Orbit's program
 * model.
 */
export async function readBrazeSegment({ config, segmentId }) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  if (!segmentId) {
    return {
      status: "needs_inputs",
      missing: ["segment_id"],
      message: "Provide a Segment ID."
    };
  }

  const details = await brazeGet({
    config,
    endpoint: "/segments/details",
    params: { segment_id: segmentId }
  });

  return {
    status: "ok",
    segment: {
      id: segmentId,
      name: details.name,
      description: details.description,
      text_description: details.text_description,
      tags: details.tags ?? [],
      created_at: details.created_at,
      updated_at: details.updated_at,
      analytics_tracking_enabled: details.analytics_tracking_enabled,
      filter: details.filter ?? null,
      dashboard_url: buildDashboardUrl(config.brazeRestEndpoint, "segments", segmentId)
    }
  };
}

// ---------------------------------------------------------------------------
// Shared with sibling read-only audit modules.
//
// `server/braze-conversion-audit.js` and `server/braze-send-calendar.js`
// follow this file's shape and must classify errors identically — an audit
// that reports "no conversions" when the truth is "Braze returned 429" is
// the exact confident-wrong-answer this codebase keeps having to fix. Rather
// than copy three near-identical helpers into each module, they are exported
// from their one home here.
// ---------------------------------------------------------------------------
export { safeList, classifyBrazeError, authFailedResponse, isPermissionRefusal, permissionSkipped };
