/** Customer.io App API: campaign action metrics (v2) and newsletter content metrics (v1). */
import { cioRequest } from "../../esp/customerio-api.js";
import { EspApiError } from "../../esp/errors.js";
import { addDays, dateIn, daysBetween, num, zonedMidnight } from "../model.js";

const SERIES = {
  send: "sent", delivered: "delivered", bounce: "bounced", unique_open: "opened", unique_click: "clicked",
  unsubscribe: "unsubscribed", complaint: "spammed", conversion: "converted",
};
const CHANNELS = { twilio: "sms", in_app: "in_app_message", web_push: "push" };
const MAX_PAGES = 20;
const NEWSLETTER_TZ = "America/New_York";

const fail = (endpoint, detail) => new EspApiError({ code: "esp_error", platform: "customerio", endpoint, detail });

async function page(config, endpoint, key, requests) {
  const items = [];
  let start = "";
  for (let i = 0; i < MAX_PAGES; i += 1) {
    const res = await cioRequest({ config, endpoint, params: start ? { start } : {} });
    requests.push(`GET ${endpoint}${start ? " (next page)" : ""}`);
    items.push(...(Array.isArray(res?.[key]) ? res[key] : []));
    start = res?.next ?? "";
    if (!start) return { items, truncated: false };
  }
  return { items, truncated: true };
}

function seriesOf(res, endpoint) {
  // The v2 schema names `metric.series`; `series` at the top is also accepted.
  const s = res?.metric?.series ?? res?.series;
  if (!s || typeof s !== "object") throw fail(endpoint, "The response had no metric series.");
  return s;
}

/** Daily rows out of parallel arrays. A wrong length is refused, not guessed at. */
function rows({ series, dates, endpoint, shape, keep }) {
  for (const k of Object.values(SERIES)) {
    if (Array.isArray(series[k]) && series[k].length !== dates.length) {
      throw fail(endpoint, `Series "${k}" has ${series[k].length} points for ${dates.length} days, so days cannot be matched.`);
    }
  }
  return dates.flatMap((date, i) =>
    keep(date)
      ? shape.map((s) => ({
          ...s, date,
          values: Object.fromEntries(
            Object.entries(SERIES).map(([m, k]) => [m, Array.isArray(series[k]) ? num(series[k][i]) : undefined])
          ),
        }))
      : []
  );
}

export async function pull({ config, type, program, start, end, timezone, now = new Date() }) {
  if (!/^\d+$/.test(String(program.id))) throw fail(null, "program_id must be a Customer.io numeric id.");
  const requests = [];
  const raw = [];
  const warnings = [];

  if (type === "campaign") {
    const list = await page(config, `/v1/campaigns/${program.id}/actions`, "actions", requests);
    const dates = Array.from({ length: daysBetween(start, end) + 1 }, (_, i) => addDays(start, i));
    for (const a of list.items) {
      if (a?.type === "webhook" || a?.id == null) continue;
      const endpoint = `/v1/campaigns/${program.id}/actions/${encodeURIComponent(a.id)}/metrics`;
      const res = await cioRequest({
        config, endpoint,
        params: {
          version: "2", res: "days", tz: timezone,
          start: zonedMidnight(start, timezone).getTime() / 1000,
          end: zonedMidnight(addDays(end, 1), timezone).getTime() / 1000 - 1,
        },
      });
      requests.push(`GET ${endpoint}?version=2&res=days&tz=${timezone}`);
      raw.push(...rows({
        series: seriesOf(res, endpoint), dates, endpoint, keep: () => true,
        shape: [{ scope: "step", step: { id: String(a.id), name: a.name ?? a.subject ?? null }, channel: CHANNELS[a.type] ?? a.type ?? "unknown" }],
      }));
    }
    return { raw, requests, warnings, truncated: list.truncated, name: null, currency: null, timezone };
  }

  // Newsletter metrics are version 1: the last N days up to now, Eastern time.
  const today = dateIn(NEWSLETTER_TZ, now);
  const steps = Math.max(2, daysBetween(start, today) + 1);
  if (steps > 45) {
    throw fail(null, "Customer.io's newsletter metrics reach back 45 days. This period starts earlier, so it is not available from this API.");
  }
  if (end > today) throw fail(null, "The period ends in the future.");
  const dates = Array.from({ length: steps }, (_, i) => addDays(today, i - steps + 1));
  const list = await page(config, `/v1/newsletters/${program.id}/contents`, "contents", requests);
  const step = { id: String(program.id), name: program.name ?? null };
  for (const c of list.items) {
    if (c?.id == null) continue;
    const endpoint = `/v1/newsletters/${program.id}/contents/${encodeURIComponent(c.id)}/metrics`;
    const res = await cioRequest({ config, endpoint, params: { period: "days", steps } });
    requests.push(`GET ${endpoint}?period=days&steps=${steps}`);
    const channel = CHANNELS[c.type] ?? c.type ?? "unknown";
    raw.push(...rows({
      series: seriesOf(res, endpoint), dates, endpoint, keep: (d) => d >= start && d <= end,
      shape: [
        { scope: "variant", step, variant: { id: String(c.id), name: c.name ?? c.language ?? null, is_control: null }, channel },
      ],
    }));
  }
  // Step rows add the contents, day by day.
  const groups = new Map();
  for (const r of raw) {
    const k = `${r.channel}|${r.date}`;
    groups.set(k, [...(groups.get(k) ?? []), r]);
  }
  for (const g of groups.values()) {
    const v = {};
    for (const m of Object.keys(SERIES)) {
      v[m] = g.some((r) => r.values[m] === undefined) ? undefined : g.reduce((t, r) => t + r.values[m], 0);
    }
    raw.push({ scope: "step", step, channel: g[0].channel, date: g[0].date, values: v });
  }
  warnings.push("Newsletter days are Eastern time; the requested time zone is not applied, and day alignment is unverified.");
  return { raw, requests, warnings, truncated: list.truncated, name: null, currency: null, timezone: NEWSLETTER_TZ };
}
