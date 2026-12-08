/** The reports themselves: pure functions over normalised rows. */
import { EspApiError } from "../esp/errors.js";
import { METRICS } from "./matrix.js";
import { RATES, commonDenominator, rateOf, strictSum } from "./model.js";
import { HISTORY_MINIMUMS, againstHistory, benjaminiHochberg, holm, isCountPair, newcombe, oneSidedP, trend, wilson } from "./stats.js";

const bad = (detail) => new EspApiError({ code: "esp_error", detail });

const label = (r) => r.step?.name ?? r.step?.id ?? r.program.name ?? r.program.id;
const seriesKey = (r) => JSON.stringify([r.platform, r.program.id, r.scope, r.step?.id ?? null, r.variant?.id ?? null, r.channel]);

export function latestPeriod(rows) {
  const last = rows.reduce((m, r) => (r.period.end > m ? r.period.end : m), "");
  return rows.filter((r) => r.period.end === last);
}

/** Step rows, or program rows where the API has no steps. */
export function stepRows(rows) {
  const steps = rows.filter((r) => r.scope === "step");
  return steps.length ? steps : rows.filter((r) => r.scope === "program");
}

export function stepPerformance(rows) {
  return stepRows(latestPeriod(rows)).map((r) => ({
    platform: r.platform, program: r.program, step: r.step, channel: r.channel, period: r.period, currency: r.currency,
    metrics: r.metrics,
    rates: Object.fromEntries(Object.keys(RATES).map((k) => [k, rateOf(r, k)])),
  }));
}

/** Can this rate be treated as a share of people or messages? */
function testable(row, rate) {
  // Mailchimp publishes orders, which one buyer can place more than once.
  return !(row.platform === "mailchimp" && rate === "conversion_rate");
}

export function stepHistory(rows, rates = ["click_rate", "conversion_rate", "unsubscribe_rate"]) {
  const groups = new Map();
  for (const r of stepRows(rows)) {
    if (r.period.basis === "lifetime") {
      throw bad("Lifetime totals overlap each other, so they cannot be a history. This API has no per-period numbers for a step.");
    }
    groups.set(seriesKey(r), [...(groups.get(seriesKey(r)) ?? []), r]);
  }
  const end = latestPeriod(rows)[0]?.period.end;
  const out = [];
  for (const g of groups.values()) {
    g.sort((a, b) => (a.period.start < b.period.start ? -1 : 1));
    for (let i = 1; i < g.length; i += 1) {
      if (g[i].period.start <= g[i - 1].period.end) throw bad(`Periods overlap for "${label(g[i])}", so they are not separate history.`);
    }
    const current = g.at(-1);
    if (current.period.end !== end) continue; // a step that no longer sends
    for (const rate of rates) {
      const denominator = commonDenominator(rate, g);
      const base = {
        step: current.step, step_label: label(current), channel: current.channel, platform: current.platform,
        rate, numerator: RATES[rate].numerator, denominator, period: current.period,
      };
      if (!denominator) { out.push({ ...base, status: "not_available", reason: "No denominator every period can supply." }); continue; }
      if (!testable(current, rate)) { out.push({ ...base, status: "not_testable", reason: "The numerator can count one person more than once." }); continue; }
      const pair = (r) => ({ x: r.metrics[RATES[rate].numerator]?.value, n: r.metrics[denominator]?.value });
      if (current.metrics[RATES[rate].numerator]?.value == null) {
        out.push({ ...base, status: "not_available", reason: current.metrics[RATES[rate].numerator]?.note ?? "missing" });
        continue;
      }
      out.push({ ...base, ...againstHistory(pair(current), g.slice(0, -1).map(pair)) });
    }
  }
  const tested = out.filter((o) => o.status === "tested");
  benjaminiHochberg(tested.map((o) => o.p_two_sided)).forEach((q, i) => {
    const o = tested[i];
    o.p_adjusted = q;
    const side = o.current_rate > o.history_rate ? "above" : "below";
    const outside = o.current_rate < o.usual_range_95.low || o.current_rate > o.usual_range_95.high;
    o.verdict = q <= 0.05 ? `${side} its usual range`
      : outside ? `outside its usual range alone, but not after correcting for ${tested.length} tests`
      : "within its usual range";
  });
  return {
    method: "Quasi-binomial 95% prediction interval against the step's own earlier periods, Student t, Benjamini–Hochberg adjusted",
    minimum_sample: HISTORY_MINIMUMS, tests: tested.length, results: out,
    reading: "This says whether a period is unusual for the step. It does not say why; earlier periods are not a control.",
  };
}

export function compareVariants(rows, { rate = "click_rate", baseline_variant_id, control_variant_id, randomised = false, direction = "greater" } = {}) {
  const all = latestPeriod(rows).filter((r) => r.scope === "variant");
  if (!all.length) throw bad("There are no variant rows. Variants are not available from this API for this program.");
  const groups = new Map();
  for (const r of all) {
    const k = JSON.stringify([r.platform, r.program.id, r.step?.id ?? null, r.channel]);
    groups.set(k, [...(groups.get(k) ?? []), r]);
  }
  const wanted = control_variant_id ?? baseline_variant_id;
  if (wanted && !all.some((r) => r.variant.id === wanted)) throw bad(`No variant "${wanted}". Found: ${all.map((r) => r.variant.id).join(", ")}.`);
  const causal = Boolean(control_variant_id && randomised);
  const out = [];
  for (const g of groups.values()) {
    const denominator = commonDenominator(rate, g);
    const arms = g.map((r) => {
      const v = rateOf(r, rate, denominator);
      const ci = isCountPair(v.x, v.n) ? wilson(v.x, v.n) : null;
      return {
        variant: r.variant, count: v.x ?? null, denominator_count: v.n ?? null, rate: v.value,
        interval_95: ci, ...(v.reason ? { reason: v.reason } : {}),
      };
    });
    const base = arms.find((a) => a.variant.id === wanted) ?? arms.find((a) => a.variant.is_control === true) ?? null;
    const entry = { step: g[0].step, channel: g[0].channel, period: g[0].period, rate, numerator: RATES[rate].numerator, denominator, arms, comparisons: [] };
    out.push(entry);
    if (g.length < 2) { entry.status = "not_enough_data"; entry.reason = "Only one arm."; continue; }
    if (!base) { entry.status = "needs_baseline"; entry.reason = "Name baseline_variant_id. None is assumed."; continue; }
    if (!denominator) { entry.status = "not_available"; entry.reason = "No denominator every arm can supply."; continue; }
    if (!testable(g[0], rate)) { entry.status = "not_testable"; entry.reason = "The numerator can count one person more than once."; continue; }
    entry.baseline = base.variant.id;
    for (const a of arms) {
      if (a === base) continue;
      const c = { variant: a.variant, baseline: base.variant };
      entry.comparisons.push(c);
      if (!isCountPair(a.count, a.denominator_count) || !isCountPair(base.count, base.denominator_count)) {
        Object.assign(c, { status: "not_available", reason: a.reason ?? base.reason ?? "The count is not a share of the denominator." });
        continue;
      }
      c.difference = a.rate - base.rate;
      c.interval_95 = newcombe(a.count, a.denominator_count, base.count, base.denominator_count);
      if (Math.min(a.denominator_count, base.denominator_count) < 100) {
        Object.assign(c, { status: "not_enough_data", reason: "Each arm needs a denominator of at least 100." });
        continue;
      }
      const t = oneSidedP(a.count, a.denominator_count, base.count, base.denominator_count, direction);
      Object.assign(c, { status: "tested", p_one_sided: t.p, test: t.method, direction });
    }
    const tested = entry.comparisons.filter((c) => c.status === "tested");
    holm(tested.map((c) => c.p_one_sided)).forEach((p, i) => {
      const c = tested[i];
      c.p_adjusted = p;
      const word = direction === "less" ? "lower" : "higher";
      c.verdict = p < 0.05
        ? causal ? `${word}: the change caused a ${word} ${rate} in this test, at p < 0.05 one-sided`
          : `${word} than the baseline at p < 0.05 one-sided. This is a difference, not a proven effect`
        : `no evidence at p < 0.05 that it is ${word}`;
    });
    entry.status = tested.length ? "tested" : "not_enough_data";
  }
  return {
    method: "Newcombe 95% interval for the difference; one-sided pooled z, or Fisher's exact when an expected cell is under 5; Holm adjusted",
    causal_reading_allowed: causal,
    reading: causal
      ? "A control arm was named and a random split was confirmed by the user, so a difference can be read as an effect."
      : "No causal claim: that needs control_variant_id and randomised: true.",
    caution: "Assumes independent people. Message counts with repeat recipients overstate certainty.",
    results: out,
  };
}

export function trendReport(rows, metric = "click_rate") {
  const isRate = metric in RATES;
  const groups = new Map();
  for (const r of stepRows(rows)) {
    if (r.period.basis === "lifetime") throw bad("Lifetime totals for one step are not a trend. This is not available from this API; use saved event-window periods.");
    groups.set(seriesKey(r), [...(groups.get(seriesKey(r)) ?? []), r]);
  }
  const results = [...groups.values()].map((g) => {
    g.sort((a, b) => (a.period.start < b.period.start ? -1 : 1));
    const denominator = isRate ? commonDenominator(metric, g) : null;
    const points = g.map((r) => {
      if (isRate) {
        const v = rateOf(r, metric, denominator);
        return { start: r.period.start, end: r.period.end, value: v.value, count: v.x ?? null, denominator_count: v.n ?? null, ...(v.reason ? { reason: v.reason } : {}) };
      }
      const c = r.metrics[metric];
      return { start: r.period.start, end: r.period.end, value: c.value, ...(c.value == null ? { reason: c.note } : {}) };
    });
    const gaps = points.some((p) => p.value == null);
    const lengths = new Set(g.map((r) => Date.parse(r.period.end) - Date.parse(r.period.start)));
    const t = gaps ? { status: "not_available", reason: "Some periods have no value, so spacing is uneven and no trend is fitted." }
      : !isRate && lengths.size > 1 ? { status: "not_available", reason: "Periods differ in length, so counts are not comparable." }
      : trend(points.map((p) => p.value));
    return { step: g[0].step, step_label: label(g[0]), channel: g[0].channel, metric, denominator, points, ...t };
  });
  return {
    method: "Mann–Kendall two-sided, Theil–Sen slope per period, at least 8 periods",
    caution: "Periods next to each other are rarely independent, so the p value is optimistic. A trend is not a cause.",
    results,
  };
}

export const THRESHOLDS = Object.freeze({
  bounce_rate: 0.02, complaint_rate: 0.001, complaint_rate_severe: 0.003, unsubscribe_rate: 0.005,
});

export function deliverability(rows, overrides = {}) {
  const limits = { ...THRESHOLDS, ...overrides };
  const results = [];
  for (const r of stepRows(latestPeriod(rows))) {
    for (const rate of ["delivery_rate", "bounce_rate", "complaint_rate", "unsubscribe_rate"]) {
      const v = rateOf(r, rate);
      const o = { step: r.step, step_label: label(r), channel: r.channel, period: r.period, rate, ...v };
      results.push(o);
      if (v.value == null) { o.status = v.n === 0 ? "no_volume" : "not_available"; continue; }
      if (!isCountPair(v.x, v.n)) { o.status = "not_usable"; o.reason = "The count is larger than the denominator."; continue; }
      o.interval_95 = wilson(v.x, v.n);
      if (rate === "delivery_rate") { o.status = "reported"; continue; }
      const limit = limits[rate];
      o.threshold = limit;
      if (v.n < 1000) { o.status = "not_enough_data"; o.reason = `Denominator ${v.n}; 1,000 needed.`; continue; }
      o.status = o.interval_95.low > limit ? "breach" : v.value > limit ? "watch" : "ok";
      if (rate === "complaint_rate" && o.interval_95.low > limits.complaint_rate_severe) o.status = "severe";
    }
  }
  return {
    thresholds: limits,
    threshold_source: "Complaint 0.1% and 0.3%: Google sender guidelines, defined on Gmail's own spam rate. Bounce 2% and unsubscribe 0.5%: editable defaults, not published limits.",
    caution: "Gmail does not report complaints to ESPs, so an ESP complaint rate can be low while Gmail's is high. Check Postmaster Tools.",
    results,
  };
}

export function channelMix(rows) {
  const current = stepRows(latestPeriod(rows));
  const groups = new Map();
  for (const r of current) groups.set(r.channel, [...(groups.get(r.channel) ?? []), r]);
  const currencies = new Set(current.filter((r) => r.metrics.revenue?.value != null).map((r) => r.currency));
  const channels = [...groups].map(([channel, g]) => ({
    channel, rows: g.length,
    metrics: Object.fromEntries(METRICS.filter((m) => m !== "entries").map((m) => {
      if (m === "revenue" && currencies.size > 1) return [m, { value: null, reason: "Several currencies, not added." }];
      const total = strictSum(g.map((r) => r.metrics[m]?.value));
      return [m, total === undefined ? { value: null, reason: g[0].metrics[m]?.note ?? "Missing for at least one step, so the total is withheld." } : { value: total }];
    })),
  }));
  for (const m of ["send", "delivered", "conversion", "revenue"]) {
    const total = strictSum(channels.map((c) => c.metrics[m].value ?? undefined));
    for (const c of channels) {
      c.metrics[m].share = total ? c.metrics[m].value / total : null;
      if (total === undefined) c.metrics[m].share_reason = "Not every channel reports this, so no share.";
      else if (total === 0) c.metrics[m].share_reason = "The total is zero.";
    }
  }
  return { channels, reading: "Shares of messages and attributed results. They do not show what a channel caused." };
}

export function unavailableIn(rows) {
  const out = {};
  for (const r of rows) {
    for (const [m, c] of Object.entries(r.metrics)) {
      if (c.value == null) (out[`${r.scope}.${m}`] ??= { status: c.status, note: c.note, rows: 0 }).rows += 1;
    }
  }
  return out;
}
