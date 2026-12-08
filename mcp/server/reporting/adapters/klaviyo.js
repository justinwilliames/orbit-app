/** Klaviyo reporting: values for a window, daily flow series for history. */
import { klaviyoRequest, guardDailyReportCap } from "../../esp/klaviyo-api.js";
import { EspApiError } from "../../esp/errors.js";
import { addDays, assertDate, num, strictSum } from "../model.js";

const STATS = {
  send: "recipients", delivered: "delivered", bounce: "bounced_or_failed", unique_open: "opens_unique",
  unique_click: "clicks_unique", unsubscribe: "unsubscribe_uniques", complaint: "spam_complaints",
  conversion: "conversion_uniques", revenue: "conversion_value",
};
const CHANNELS = { "push-notification": "push", email: "email", sms: "sms", whatsapp: "whatsapp" };
const MAX_PAGES = 20;

function cursorOf(links) {
  try {
    const u = new URL(links?.next);
    return u.searchParams.get("page_cursor") ?? u.searchParams.get("page[cursor]");
  } catch {
    return null;
  }
}

async function report({ config, path, type, attributes, requests }) {
  const results = [];
  let dateTimes = null;
  let cursor = null;
  for (let page = 0; page < MAX_PAGES; page += 1) {
    guardDailyReportCap(path);
    const res = await klaviyoRequest({
      config, method: "POST", path, idempotent: true,
      query: cursor ? { page_cursor: cursor } : undefined,
      body: { data: { type, attributes } },
    });
    requests.push(`POST /api${path}${cursor ? " (next page)" : ""}`);
    const a = res?.data?.attributes;
    if (!Array.isArray(a?.results)) {
      throw new EspApiError({ code: "esp_error", platform: "klaviyo", endpoint: path, detail: "The report had no results array." });
    }
    results.push(...a.results);
    dateTimes ??= a.date_times ?? null;
    cursor = cursorOf(res.links);
    if (!cursor) return { results, dateTimes, truncated: false };
  }
  return { results, dateTimes, truncated: true };
}

const values = (s, at = null) =>
  Object.fromEntries(
    Object.entries(STATS).map(([m, k]) => [m, num(at == null ? s?.[k] : s?.[k]?.[at])])
  );

/** A result row per variation, plus the step row they add up to. */
function emit(results, type, { date, bucket, at = null }) {
  const raw = [];
  const steps = new Map();
  for (const r of results) {
    const g = r?.groupings ?? {};
    const id = type === "flow" ? g.flow_message_id : g.campaign_message_id;
    if (id == null) continue;
    const step = { id: String(id), name: g.flow_message_name ?? g.campaign_message_name ?? null };
    const channel = CHANNELS[g.send_channel] ?? g.send_channel ?? "unknown";
    const v = values(r.statistics, at);
    const key = `${id}|${channel}`;
    if (!steps.has(key)) steps.set(key, { step, channel, parts: [] });
    steps.get(key).parts.push(v);
    if (g.variation != null && g.variation !== "") {
      raw.push({ scope: "variant", step, variant: { id: String(g.variation), name: g.variation_name ?? null, is_control: null }, channel, date, bucket, values: v });
    }
  }
  for (const { step, channel, parts } of steps.values()) {
    raw.push({
      scope: "step", step, channel, date, bucket,
      values: Object.fromEntries(Object.keys(STATS).map((m) => [m, strictSum(parts.map((p) => p[m]))])),
    });
  }
  return raw;
}

export async function pull({ config, type, program, start, end, buckets, conversion_metric_id: metricId }) {
  if (!metricId) {
    throw new EspApiError({
      code: "esp_error", platform: "klaviyo",
      detail: "Klaviyo's reports need conversion_metric_id. Find it in Klaviyo under Analytics, Metrics, or in GET /api/metrics.",
    });
  }
  if (!/^[\w-]+$/.test(String(program.id))) {
    throw new EspApiError({ code: "esp_error", platform: "klaviyo", detail: "program_id is not a Klaviyo id." });
  }
  const requests = [];
  const warnings = [];
  let timezone = null;
  let currency = null;
  try {
    const acct = await klaviyoRequest({ config, method: "GET", path: "/accounts" });
    requests.push("GET /api/accounts");
    timezone = acct?.data?.[0]?.attributes?.timezone ?? null;
    currency = acct?.data?.[0]?.attributes?.preferred_currency ?? null;
  } catch (err) {
    if (err?.code === "rate_limited") throw err;
    warnings.push("The account time zone and currency could not be read (accounts:read). They are unknown, not assumed.");
  }

  const prefix = type === "flow" ? "flow" : "campaign";
  const base = {
    statistics: Object.values(STATS),
    conversion_metric_id: metricId,
    group_by: [
      `${prefix}_id`, `${prefix}_message_id`, `${prefix}_message_name`, "send_channel", "variation", "variation_name",
    ],
    filter: `equals(${prefix}_id,"${program.id}")`,
  };
  const frame = (s, e) => ({ start: `${s}T00:00:00+00:00`, end: `${e}T23:59:59+00:00` });
  const raw = [];
  let truncated = false;

  if (buckets.length === 1) {
    const r = await report({
      config, requests, path: `/${prefix}-values-reports`, type: `${prefix}-values-report`,
      attributes: { ...base, timeframe: frame(start, end) },
    });
    truncated = r.truncated;
    raw.push(...emit(r.results, type, { bucket: 0 }));
  } else {
    if (type !== "flow") {
      throw new EspApiError({
        code: "esp_error", platform: "klaviyo",
        detail: "Klaviyo publishes no campaign series report, so one campaign has no history. Use a flow, or saved snapshots.",
      });
    }
    for (let s = start; s <= end; s = addDays(s, 60)) {
      const e = addDays(s, 59) < end ? addDays(s, 59) : end;
      const r = await report({
        config, requests, path: "/flow-series-reports", type: "flow-series-report",
        attributes: { ...base, interval: "daily", timeframe: frame(s, e) },
      });
      truncated ||= r.truncated;
      if (!Array.isArray(r.dateTimes)) {
        throw new EspApiError({ code: "esp_error", platform: "klaviyo", endpoint: "/flow-series-reports", detail: "The series had no date_times." });
      }
      r.dateTimes.forEach((dt, i) => {
        const date = assertDate(String(dt).slice(0, 10), "date_times");
        if (date >= s && date <= e) raw.push(...emit(r.results, type, { date, at: i }));
      });
    }
    warnings.push("Unique opens, clicks, unsubscribes and conversions are daily counts added together, so one person can count more than once.");
  }
  return { raw, requests, warnings, truncated, name: null, currency, timezone: timezone ?? "account time zone (unknown)" };
}
