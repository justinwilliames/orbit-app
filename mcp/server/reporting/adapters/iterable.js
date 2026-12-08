/** Iterable: campaign metrics CSV, workflows as their campaigns, experiment totals. */
import { iterableCsvGet, iterableJson } from "../../esp/iterable-api.js";
import { EspApiError } from "../../esp/errors.js";
import { addDays, num, zonedMidnight } from "../model.js";

const MAX_PAGES = 20;
const IDS_PER_CALL = 100;

// Header names are NOT published. These are exact names after lower-casing and
// removing punctuation; a header that is not here is missing, never guessed.
const HEADERS = {
  email: {
    send: ["totalemailsends", "totalemailssent", "uniqueemailsends"],
    delivered: ["totalemailsdelivered", "uniqueemailsdelivered"],
    bounce: ["totalemailsbounced", "uniqueemailsbounced", "totalbounces"],
    unique_open: ["uniqueemailopens"],
    unique_click: ["uniqueemailclicks", "uniqueemailsclicked"],
    unsubscribe: ["uniqueunsubscribes", "totalunsubscribes"],
    complaint: ["totalcomplaints", "uniquecomplaints"],
    conversion: ["uniquepurchases", "uniquecustomconversions"],
    revenue: ["revenue", "purchaserevenue"],
  },
  push: {
    send: ["totalpushessent", "uniquepushessent"], delivered: ["totalpushesdelivered", "uniquepushesdelivered"],
    bounce: ["totalpushesbounced", "uniquepushesbounced"], unique_open: ["uniquepushesopened"],
    conversion: ["uniquepurchases"], revenue: ["revenue"],
  },
  sms: {
    send: ["totalsmssent", "uniquesmssent"], delivered: ["totalsmsdelivered", "uniquesmsdelivered"],
    bounce: ["totalsmsbounced", "uniquesmsbounced"], unique_click: ["uniquesmsclicks"],
    conversion: ["uniquepurchases"], revenue: ["revenue"],
  },
};
const clean = (s) => String(s).toLowerCase().replace(/[^a-z0-9]/g, "");

/** RFC 4180 rows. */
export function csvRows(text) {
  const out = [];
  let row = [];
  let cell = "";
  let quoted = false;
  for (let i = 0; i < text.length; i += 1) {
    const c = text[i];
    if (quoted) {
      if (c === '"' && text[i + 1] === '"') { cell += '"'; i += 1; }
      else if (c === '"') quoted = false;
      else cell += c;
    } else if (c === '"') quoted = true;
    else if (c === ",") { row.push(cell); cell = ""; }
    else if (c === "\n" || c === "\r") {
      if (c === "\r" && text[i + 1] === "\n") i += 1;
      row.push(cell); cell = "";
      if (row.some((x) => x !== "")) out.push(row);
      row = [];
    } else cell += c;
  }
  row.push(cell);
  if (row.some((x) => x !== "")) out.push(row);
  return out;
}

function pick(record, channel) {
  const map = HEADERS[channel] ?? {};
  const used = {};
  const values = {};
  for (const [m, names] of Object.entries(map)) {
    const hit = names.find((n) => n in record);
    if (hit) { values[m] = num(record[hit]); used[m] = hit; }
  }
  return { values, used };
}

async function campaignsOf(config, predicate, requests) {
  const found = [];
  for (let page = 1; page <= MAX_PAGES; page += 1) {
    const res = await iterableJson({ config, method: "GET", endpoint: "/api/campaigns", params: { page, pageSize: 1000 } });
    requests.push(`GET /api/campaigns page=${page}`);
    const items = Array.isArray(res?.campaigns) ? res.campaigns : [];
    found.push(...items.filter(predicate));
    if (!res?.nextPageUrl || items.length === 0) return { found, truncated: false };
  }
  return { found, truncated: true };
}

export async function pull({ config, type, program, buckets, timezone }) {
  if (!/^\d+(,\d+)*$/.test(String(program.id))) {
    throw new EspApiError({ code: "esp_error", platform: "iterable", detail: "program_id must be a numeric Iterable id." });
  }
  const requests = [];
  const warnings = ["Iterable does not publish the names of these metrics. Every number was matched by name and is unverified."];

  if (type === "experiment") {
    const endpoint = `/api/experiments/${program.id}/totals`;
    const res = await iterableJson({ config, method: "GET", endpoint });
    requests.push(`GET ${endpoint}`);
    const raw = (res?.variants ?? []).map((v) => {
      const record = Object.fromEntries(Object.entries(v.metrics ?? {}).map(([k, x]) => [clean(k), x]));
      return {
        scope: "variant", step: { id: String(program.id), name: null }, channel: "email", bucket: 0,
        variant: { id: String(v.id), name: v.name ?? null, is_control: typeof v.isControl === "boolean" ? v.isControl : null },
        values: pick(record, "email").values,
      };
    });
    warnings.push("Lifetime totals to the time of the pull; the period is not applied.");
    return { raw, requests, warnings, truncated: false, currency: null, timezone };
  }

  const wanted = new Set(String(program.id).split(","));
  const list = await campaignsOf(
    config, (c) => wanted.has(String(type === "workflow" ? c.workflowId : c.id)), requests
  );
  if (list.found.length === 0) {
    throw new EspApiError({ code: "not_found", platform: "iterable", endpoint: "/api/campaigns", detail: "No campaign matches program_id." });
  }
  const meta = new Map(list.found.map((c) => [String(c.id), c]));
  const ids = [...meta.keys()];
  const raw = [];
  for (let b = 0; b < buckets.length; b += 1) {
    for (let i = 0; i < ids.length; i += IDS_PER_CALL) {
      const params = {
        campaignId: ids.slice(i, i + IDS_PER_CALL),
        startDateTime: zonedMidnight(buckets[b].start, timezone).toISOString(),
        // Documented as exclusive.
        endDateTime: zonedMidnight(addDays(buckets[b].end, 1), timezone).toISOString(),
      };
      const text = await iterableCsvGet({ config, endpoint: "/api/campaigns/metrics", params });
      requests.push(`GET /api/campaigns/metrics ${params.startDateTime} to ${params.endDateTime}`);
      const [head = [], ...body] = csvRows(text);
      const keys = head.map(clean);
      if (!keys.includes("id")) warnings.push("The CSV had no id column, so its rows could not be matched.");
      for (const line of body) {
        const record = Object.fromEntries(keys.map((k, n) => [k, line[n]]));
        const c = meta.get(String(record.id));
        if (!c) continue;
        const channel = clean(c.messageMedium ?? "unknown");
        raw.push({
          scope: "step", step: { id: String(c.id), name: c.name ?? null }, channel, bucket: b,
          values: pick(record, channel).values,
        });
      }
    }
  }
  return { raw, requests, warnings: [...new Set(warnings)], truncated: list.truncated, currency: null, timezone };
}
