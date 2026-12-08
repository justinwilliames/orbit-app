/** Braze: /canvas/data_series (14 days a call) and /campaigns/data_series (100 days a call). */
import { brazeGet } from "../../braze-api.js";
import { EspApiError } from "../../esp/errors.js";
import { addDays, daysBetween, num, strictSum, zonedMidnight } from "../model.js";

const CHANNELS = {
  email: "email", sms: "sms", whats_app: "whatsapp", webhook: "webhook",
  content_cards: "content_card", trigger_in_app_message: "in_app_message",
  ios_push: "push", android_push: "push", kindle_push: "push", web_push: "push",
};

function toEspError(err, endpoint) {
  if (err instanceof EspApiError) return err;
  const message = err?.message ?? String(err);
  const status = Number(message.match(/Braze API (\d{3})/)?.[1]) || null;
  const code = { 401: "auth_failed", 403: "permission_denied", 404: "not_found", 429: "rate_limited" }[status]
    ?? (status == null && /timeout|abort|network|fetch failed|circuit/i.test(message) ? "network_error" : "esp_error");
  return new EspApiError({ code, platform: "braze", status, endpoint, detail: message });
}

async function get(config, endpoint, params) {
  try {
    return await brazeGet({ config, endpoint, params });
  } catch (err) {
    throw toEspError(err, endpoint);
  }
}

/** Split an inclusive range into calls of at most `max` days. */
function chunks(start, end, max) {
  const out = [];
  for (let s = start; s <= end; s = addDays(s, max)) {
    const e = addDays(s, max - 1) < end ? addDays(s, max - 1) : end;
    out.push({ start: s, end: e, length: daysBetween(s, e) + 1 });
  }
  return out;
}

/** One message-stats object to normalised values. Absent fields stay undefined. */
function messageValues(channel, m) {
  const v = { send: num(m.sent) };
  if (channel === "email") {
    Object.assign(v, {
      delivered: num(m.delivered), bounce: num(m.bounces), unique_open: num(m.unique_opens),
      unique_click: num(m.unique_clicks), unsubscribe: num(m.unsubscribes), complaint: num(m.reported_spam),
    });
  } else if (channel === "sms") {
    Object.assign(v, {
      delivered: num(m.delivered), bounce: strictSum([num(m.rejected), num(m.delivery_failed)]),
      unsubscribe: num(m.opt_out),
    });
  } else if (channel === "whatsapp") {
    Object.assign(v, { delivered: num(m.delivered), bounce: num(m.failed) });
  } else if (channel === "push") {
    v.bounce = num(m.bounces);
  } else if (channel === "content_card") {
    v.unique_click = num(m.unique_clicks);
  }
  return v;
}

function addValues(list) {
  const keys = new Set(list.flatMap((v) => Object.keys(v)));
  return Object.fromEntries([...keys].map((k) => [k, strictSum(list.map((v) => v[k]))]));
}

function messagesByChannel(messages) {
  const out = new Map();
  for (const [type, arr] of Object.entries(messages ?? {})) {
    const channel = CHANNELS[type] ?? type;
    const list = Array.isArray(arr) ? arr : [arr];
    out.set(channel, [...(out.get(channel) ?? []), ...list.filter((m) => m && typeof m === "object")]);
  }
  return out;
}

export async function pull({ config, type, program, start, end, timezone, now = new Date() }) {
  const endpoint = type === "canvas" ? "/canvas/data_series" : "/campaigns/data_series";
  const raw = [];
  const requests = [];
  const warnings = [];
  let name = null;
  let truncated = false;

  for (const c of chunks(start, end, type === "canvas" ? 14 : 100)) {
    // The last instant of the last local day, as an explicit UTC instant.
    // Never in the future, which Braze rejects.
    const lastSecond = zonedMidnight(addDays(c.end, 1), timezone).getTime() - 1000;
    const endingAt = new Date(Math.min(lastSecond, now.getTime())).toISOString();
    const res = await get(config, endpoint, {
      [type === "canvas" ? "canvas_id" : "campaign_id"]: program.id,
      length: c.length, ending_at: endingAt,
      ...(type === "canvas" ? { include_variant_breakdown: true, include_step_breakdown: true } : {}),
    });
    requests.push(`GET ${endpoint} length=${c.length} ending_at=${endingAt}`);
    const days = type === "canvas" ? res?.data?.stats : res?.data;
    name = res?.data?.name ?? name;
    if (!Array.isArray(days)) {
      throw new EspApiError({ code: "esp_error", platform: "braze", endpoint, detail: "The response had no daily series." });
    }
    const got = new Set(days.map((d) => String(d?.time ?? "").slice(0, 10)));
    const missing = Array.from({ length: c.length }, (_, i) => addDays(c.start, i)).filter((d) => !got.has(d));
    if (missing.length) {
      truncated = true;
      warnings.push(`Braze returned no entry for ${missing.length} day(s) from ${missing[0]}. Totals leave them out.`);
    }
    for (const day of days) {
      const date = String(day?.time ?? "").slice(0, 10);
      if (date < c.start || date > c.end) continue; // never count a day twice across chunks
      if (type === "canvas") {
        const t = day.total_stats;
        if (t) raw.push({ scope: "program", channel: "all", date, values: programValues(t) });
        for (const [id, s] of Object.entries(day.variant_stats ?? {})) {
          raw.push({ scope: "variant", variant: { id, name: s?.name ?? null, is_control: null }, channel: "all", date, values: programValues(s ?? {}) });
        }
        for (const [id, s] of Object.entries(day.step_stats ?? {})) {
          const byChannel = messagesByChannel(s?.messages);
          for (const [channel, list] of byChannel) {
            const values = addValues(list.map((m) => messageValues(channel, m)));
            // Conversions and revenue belong to the step, so they are placed
            // on a channel only when the step has exactly one.
            if (byChannel.size === 1) {
              values.conversion = num(s.conversions_by_entry_time);
              values.revenue = num(s.revenue);
            }
            raw.push({ scope: "step", step: { id, name: s?.name ?? null }, channel, date, values });
          }
        }
      } else {
        raw.push({
          scope: "program", channel: "all", date,
          values: { conversion: num(day.conversions_by_send_time), revenue: num(day.revenue) },
        });
        for (const [channel, list] of messagesByChannel(day.messages)) {
          raw.push({
            scope: "step", step: { id: program.id, name: program.name ?? null }, channel, date,
            values: addValues(list.map((m) => messageValues(channel, m))),
          });
          const byVariant = new Map();
          for (const m of list) {
            const id = m.variation_api_id ?? m.variation_name;
            if (id == null) continue;
            byVariant.set(id, [...(byVariant.get(id) ?? []), m]);
          }
          for (const [id, ms] of byVariant) {
            const values = addValues(ms.map((m) => messageValues(channel, m)));
            if (channel === "in_app_message") {
              values.conversion = strictSum(ms.map((m) => num(m.conversions_by_send_time)));
              values.revenue = strictSum(ms.map((m) => num(m.revenue)));
            }
            raw.push({
              scope: "variant", step: { id: program.id, name: program.name ?? null },
              variant: { id: String(id), name: ms[0].variation_name ?? null, is_control: null },
              channel, date, values,
            });
          }
        }
      }
    }
  }
  if (type === "canvas") warnings.push("Canvas steps are in response order; Braze does not return their position here.");
  return { raw, requests, warnings, truncated, name, currency: "USD", timezone };
}

function programValues(s) {
  return { entries: num(s.entries), conversion: num(s.conversions_by_entry_time), revenue: num(s.revenue) };
}
