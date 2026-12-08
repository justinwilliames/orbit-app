/**
 * The normalised reporting model: time helpers, metric cells, aggregation and
 * rates. Missing is never zero, and a total with a missing part is withheld.
 */
import { METRICS, capability } from "./matrix.js";

export const NOT_AVAILABLE = "not available from this API";

const DAY = 86_400_000;

export function assertDate(value, name) {
  const t = /^\d{4}-\d{2}-\d{2}$/.test(String(value)) ? Date.parse(`${value}T00:00:00Z`) : NaN;
  if (!Number.isFinite(t) || new Date(t).toISOString().slice(0, 10) !== value) {
    throw new RangeError(`${name} must be a real date as YYYY-MM-DD.`);
  }
  return value;
}

export function assertTimezone(tz) {
  try {
    new Intl.DateTimeFormat("en", { timeZone: tz });
  } catch {
    throw new RangeError(`Unknown time zone "${tz}". Use a region name such as Europe/London.`);
  }
  return tz;
}

export const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * DAY).toISOString().slice(0, 10);
export const daysBetween = (a, b) => Math.round((Date.parse(`${b}T00:00:00Z`) - Date.parse(`${a}T00:00:00Z`)) / DAY);

/** The calendar date in a time zone at an instant. */
export function dateIn(tz, instant = new Date()) {
  return new Intl.DateTimeFormat("en-CA", {
    timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit",
  }).format(instant);
}

/** UTC instant of local midnight at the start of a date. */
export function zonedMidnight(date, tz) {
  const wall = Date.parse(`${date}T00:00:00Z`);
  const offsetAt = (ms) => {
    const p = Object.fromEntries(
      new Intl.DateTimeFormat("en-US", {
        timeZone: tz, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit",
        hour: "2-digit", minute: "2-digit", second: "2-digit",
      }).formatToParts(new Date(ms)).map((x) => [x.type, x.value])
    );
    return Date.UTC(+p.year, +p.month - 1, +p.day, +p.hour, +p.minute, +p.second) - ms;
  };
  let guess = wall - offsetAt(wall);
  guess = wall - offsetAt(guess);
  return new Date(guess);
}

/** Equal, contiguous buckets ending at the period given; oldest first. */
export function buildBuckets({ start, end, periods = 1 }) {
  assertDate(start, "start");
  assertDate(end, "end");
  const days = daysBetween(start, end) + 1;
  if (days < 1) throw new RangeError("end is before start.");
  if (days > 366) throw new RangeError("A period can be at most 366 days.");
  return Array.from({ length: periods }, (_, i) => {
    const shift = -(periods - 1 - i) * days;
    return { start: addDays(start, shift), end: addDays(end, shift) };
  });
}

/** Sum that is undefined when any part is missing. */
export function strictSum(values) {
  if (values.length === 0) return undefined;
  let total = 0;
  for (const v of values) {
    if (typeof v !== "number" || !Number.isFinite(v)) return undefined;
    total += v;
  }
  return total;
}

/** A finite number, or undefined. Never coerces null, "" or booleans to 0. */
export function num(v) {
  if (typeof v === "number") return Number.isFinite(v) ? v : undefined;
  if (typeof v === "string" && /^-?\d[\d,]*(\.\d+)?$/.test(v.trim())) {
    return Number(v.replace(/,/g, ""));
  }
  return undefined;
}

export function cell(platform, type, metric, value, { incomplete = false, derived = false } = {}) {
  const cap = capability(platform, type)?.metrics[metric];
  if (!cap) {
    // Rows supplied by the user rather than read through an adapter.
    return value === undefined
      ? { value: null, status: "missing_in_response", field: null, verified: false, note: "Not supplied." }
      : { value, status: "ok", field: null, verified: false };
  }
  const base = { field: cap.field, verified: cap.verified };
  if (cap.support === "unavailable") {
    return { value: null, status: "not_available", ...base, note: `${NOT_AVAILABLE}. ${cap.definition}` };
  }
  if (incomplete) {
    return { value: null, status: "incomplete", ...base, note: "Missing for part of the period, so the total is withheld." };
  }
  if (value === undefined) {
    return {
      value: null, status: "missing_in_response", ...base,
      note: cap.support === "partial"
        ? `${NOT_AVAILABLE} for this row. ${cap.definition}`
        : "The API did not return this field.",
    };
  }
  return { value, status: derived ? "derived" : "ok", ...base };
}

/** Raw adapter rows -> one normalised row per scope, step, variant, channel and bucket. */
export function normalise({ platform, type, program, raw, buckets, timezone, currency, basis, provenance }) {
  const groups = new Map();
  for (const r of raw) {
    const bucket = r.bucket ?? buckets.findIndex((b) => r.date >= b.start && r.date <= b.end);
    if (bucket < 0) continue;
    const key = JSON.stringify([r.scope, r.step?.id, r.variant?.id, r.channel, bucket]);
    if (!groups.has(key)) groups.set(key, { ...r, bucket, parts: [] });
    groups.get(key).parts.push(r.values);
  }
  return [...groups.values()].sort((a, b) => a.bucket - b.bucket).map((g) => {
    const metrics = {};
    for (const m of METRICS) {
      const vals = g.parts.map((p) => p[m]);
      const present = vals.filter((v) => v !== undefined).length;
      metrics[m] = cell(platform, type, m, strictSum(vals), {
        incomplete: present > 0 && present < vals.length,
        derived: platform === "mailchimp" && m === "delivered",
      });
    }
    return {
      platform, scope: g.scope,
      program: { id: program.id, name: program.name ?? null, type },
      step: g.step ?? null, variant: g.variant ?? null, channel: g.channel,
      period: { ...buckets[g.bucket], timezone, basis, days_with_data: g.date ? g.parts.length : null },
      currency: g.currency ?? currency ?? null,
      metrics, provenance,
    };
  });
}

export const RATES = Object.freeze({
  delivery_rate: { numerator: "delivered", denominators: ["send"] },
  bounce_rate: { numerator: "bounce", denominators: ["send"] },
  open_rate: { numerator: "unique_open", denominators: ["delivered", "send"] },
  click_rate: { numerator: "unique_click", denominators: ["delivered", "send"] },
  click_to_open_rate: { numerator: "unique_click", denominators: ["unique_open"] },
  unsubscribe_rate: { numerator: "unsubscribe", denominators: ["delivered", "send"] },
  complaint_rate: { numerator: "complaint", denominators: ["delivered", "send"] },
  conversion_rate: { numerator: "conversion", denominators: ["delivered", "send", "entries"] },
});

const has = (row, m) => row.metrics[m]?.value != null;

/** One denominator every row can supply, or null. */
export function commonDenominator(rate, rows) {
  return RATES[rate].denominators.find((d) => rows.length > 0 && rows.every((r) => has(r, d))) ?? null;
}

export function rateOf(row, rate, denominator = commonDenominator(rate, [row])) {
  const { numerator } = RATES[rate];
  if (!denominator) return { value: null, numerator, denominator: null, reason: "no denominator available from this API" };
  const x = row.metrics[numerator]?.value ?? null;
  const n = row.metrics[denominator]?.value ?? null;
  if (x == null) return { value: null, numerator, denominator, n, reason: row.metrics[numerator]?.note ?? "numerator missing" };
  if (n == null) return { value: null, numerator, denominator, x, reason: "denominator missing" };
  if (n === 0) return { value: null, numerator, denominator, x, n, reason: "the denominator is zero" };
  return { value: x / n, numerator, denominator, x, n };
}
