/** Run one ESP's reporting read and return normalised rows with provenance. */
import { EspApiError } from "../esp/errors.js";
import { checkSetup } from "../esp/registry.js";
import { CHECKED_ON, DEFAULT_PROGRAM_TYPE, MATRIX, capability } from "./matrix.js";
import { addDays, assertTimezone, buildBuckets, dateIn, normalise } from "./model.js";
import * as braze from "./adapters/braze.js";
import * as klaviyo from "./adapters/klaviyo.js";
import * as customerio from "./adapters/customerio.js";
import * as mailchimp from "./adapters/mailchimp.js";
import * as iterable from "./adapters/iterable.js";
import * as sfmc from "./adapters/sfmc.js";

const ADAPTERS = { braze, klaviyo, customerio, mailchimp, iterable, sfmc };
const MATURE_DAYS = 3;

export function definitionsFor(platform, type) {
  const c = capability(platform, type);
  return c
    ? Object.fromEntries(Object.entries(c.metrics).map(([m, d]) => [m, {
        field: d.field, definition: d.definition, support: d.support, verified: d.verified,
      }]))
    : null;
}

export async function pullReport({
  config, platform, program_type: requestedType, program_id: programId, program_name: programName,
  start, end, periods = 1, timezone = "UTC", conversion_metric_id, now = new Date(),
}) {
  const type = requestedType ?? DEFAULT_PROGRAM_TYPE[platform];
  const cap = capability(platform, type);
  if (!cap) {
    throw new EspApiError({
      code: "esp_error", platform,
      detail: `${platform} has no "${type}" reporting read. Valid: ${Object.keys(MATRIX[platform] ?? {}).join(", ")}.`,
    });
  }
  if (!programId || !start || !end) {
    throw new EspApiError({ code: "esp_error", platform, detail: "A live pull needs program_id, start and end." });
  }
  assertTimezone(timezone);
  const buckets = buildBuckets({ start, end, periods });
  if (end > dateIn(timezone, now)) {
    throw new EspApiError({ code: "esp_error", platform, detail: "The period ends in the future." });
  }
  if (periods > 1 && cap.basis === "lifetime" && !(platform === "mailchimp" && programId === "all")) {
    throw new EspApiError({
      code: "esp_error", platform,
      detail: "This API returns lifetime totals only, so earlier periods of the same step are not available from this API. Save a snapshot each period.",
    });
  }
  const setup = await checkSetup(platform, config);
  if (setup) return { setup };

  const program = { id: String(programId), name: programName ?? null };
  const res = await ADAPTERS[platform].pull({
    config, type, program, buckets, timezone, conversion_metric_id, now,
    start: buckets[0].start, end: buckets.at(-1).end,
  });
  program.name ??= res.name ?? null;
  const pulledAt = now.toISOString();
  const provenance = {
    source: platform, program_type: type, endpoint: cap.endpoint, pulled_at: pulledAt,
    doc_url: cap.doc_url, doc_verified: cap.doc_verified, docs_checked_on: CHECKED_ON,
  };
  const warnings = [...res.warnings, ...cap.notes];
  if (cap.basis === "event_window" && end > addDays(dateIn(timezone, now), -MATURE_DAYS)) {
    warnings.push(`The period ended less than ${MATURE_DAYS} days before the pull. Late opens, clicks and conversions are still arriving.`);
  }
  const rows = normalise({
    platform, type, program, raw: res.raw, buckets, timezone: res.timezone, currency: res.currency,
    basis: cap.basis, provenance,
  });
  if (rows.length === 0) warnings.push("The API returned no rows for this period. That is no data, not zero.");
  return {
    rows, warnings, truncated: Boolean(res.truncated),
    provenance: { ...provenance, requests: res.requests, definitions: definitionsFor(platform, type) },
  };
}
