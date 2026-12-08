/**
 * Lifecycle reporting. Hermetic: every response is synthetic, and the stdio
 * half preloads the same synthetic fetch into the real server.
 */
import { test, describe, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { spawnMcpClient } from "../harness/mcp-client.mjs";
import { makeTempWorkspace } from "../harness/fixtures.mjs";
import { calls, state, respond, CONFIG, ENV } from "../fixtures/reporting/mock-fetch.mjs";
import * as S from "../../server/reporting/stats.js";
import * as M from "../../server/reporting/model.js";
import * as A from "../../server/reporting/analyse.js";
import { MATRIX, METRICS } from "../../server/reporting/matrix.js";
import { pullReport } from "../../server/reporting/pull.js";
import { csvRows } from "../../server/reporting/adapters/iterable.js";
import { saveSnapshot, readSnapshot, listSnapshots } from "../../server/reporting/snapshots.js";
import { REPORT_TOOL_DEFINITIONS } from "../../server/reporting/tools.js";

const near = (a, b, tol = 1e-3) => assert.ok(Math.abs(a - b) <= tol, `${a} is not near ${b}`);
const REAL = globalThis.fetch;
const pull = (args) => pullReport({ config: CONFIG, now: new Date("2026-04-01T00:00:00Z"), start: "2026-03-02", end: "2026-03-08", ...args });
const step = (d, id) => d.rows.find((r) => r.scope === "step" && r.step.id === id);

/** A normalised row from plain counts. */
function row(x, n, start, { variant = null, id = "s1", metric = "unique_click", lifetime = false, send = null } = {}) {
  const end = M.addDays(start, 6);
  const metrics = Object.fromEntries(METRICS.map((m) => [m, M.cell("t", "t", m, undefined)]));
  metrics[metric] = M.cell("t", "t", metric, x ?? undefined);
  metrics.delivered = M.cell("t", "t", "delivered", n ?? undefined);
  if (send != null) metrics.send = M.cell("t", "t", "send", send);
  return {
    platform: "t", scope: variant ? "variant" : "step", program: { id: "p", name: "p", type: "t" }, step: { id, name: id },
    variant: variant && { id: variant, name: variant, is_control: null }, channel: "email", currency: null,
    period: { start, end, timezone: "UTC", basis: lifetime ? "lifetime" : "event_window" }, metrics, provenance: {},
  };
}
const weeks = (list, id) => list.map(([x, n], i) => row(x, n, M.addDays("2026-01-05", i * 7), { id }));

describe("reporting statistics", () => {
  test("distribution functions match published values", () => {
    near(S.tQuantile(0.975, 4), 2.776445);
    near(S.tQuantile(0.975, 10), 2.228139);
    near(S.normalSf(1.644854), 0.05, 1e-6);
    near(S.normalSf(-1.959964), 0.975, 1e-6);
    near(S.normalSf(6) / 9.8659e-10, 1, 1e-3);
  });
  test("Wilson and Newcombe match Newcombe 1998 (56/70 against 48/80)", () => {
    const n = S.newcombe(56, 70, 48, 80);
    near(n.low, 0.0524, 1e-4);
    near(n.high, 0.3339, 1e-4);
    near(S.wilson(81, 263).low, 0.2553, 1e-4);
    assert.equal(S.wilson(0, 0), null);
  });
  test("one-sided p uses Fisher's exact at small counts", () => {
    const t = S.oneSidedP(3, 4, 1, 4); // the tea-tasting table
    near(t.p, 17 / 70, 1e-9);
    assert.equal(t.method, "Fisher's exact");
    near(S.oneSidedP(60, 1000, 40, 1000).p, 0.0202, 5e-4);
    near(S.oneSidedP(60, 1000, 40, 1000, "less").p, 0.9798, 5e-4);
  });
  test("Holm and Benjamini–Hochberg", () => {
    assert.deepEqual(S.holm([0.01, 0.04]).map((p) => +p.toFixed(3)), [0.02, 0.04]);
    assert.deepEqual(S.benjaminiHochberg([0.01, 0.02, 0.9]).map((p) => +p.toFixed(3)), [0.03, 0.03, 0.9]);
  });
  test("history: noisy periods widen the range a plain test would not", () => {
    const calm = Array(6).fill({ x: 500, n: 10_000 });
    const noisy = [400, 600, 450, 550, 420, 580].map((x) => ({ x, n: 10_000 }));
    const now = { x: 600, n: 10_000 };
    const a = S.againstHistory(now, calm);
    const b = S.againstHistory(now, noisy);
    assert.equal(a.overdispersion, 1);
    assert.ok(b.overdispersion > 5);
    assert.ok(a.p_two_sided < 0.05 && b.p_two_sided > 0.05);
  });
  test("history: every minimum answers not enough data", () => {
    const h = Array(6).fill({ x: 50, n: 1000 });
    assert.match(S.againstHistory({ x: 50, n: 1000 }, h.slice(0, 4)).reason, /4 usable earlier periods/);
    assert.match(S.againstHistory({ x: 2, n: 40 }, h).reason, /denominator is 40/);
    assert.match(S.againstHistory({ x: 0, n: 1000 }, Array(6).fill({ x: 1, n: 1000 })).reason, /events/);
    assert.match(S.againstHistory({ x: 0, n: 1000 }, Array(6).fill({ x: 0, n: 1000 })).reason, /events/);
    assert.match(S.againstHistory({ x: 0, n: 0 }, h).reason, /no usable count/);
    assert.match(S.againstHistory({ x: undefined, n: 100 }, h).reason, /no usable count/);
  });
  test("history test holds its error rate on calm data (seeded simulation)", () => {
    let seed = 12345;
    const rnd = () => ((seed = (seed * 1664525 + 1013904223) >>> 0) / 2 ** 32);
    const draw = () => { let x = 0; for (let i = 0; i < 400; i += 1) if (rnd() < 0.1) x += 1; return { x, n: 400 }; };
    let hits = 0;
    for (let i = 0; i < 600; i += 1) if (S.againstHistory(draw(), Array.from({ length: 7 }, draw)).p_two_sided < 0.05) hits += 1;
    assert.ok(hits / 600 < 0.06, `false alarm rate ${hits / 600}`);
  });
  test("trend needs eight periods and survives ties", () => {
    assert.equal(S.trend([1, 2, 3]).status, "not_enough_data");
    assert.ok(S.trend([1, 2, 3, 4, 5, 6, 7, 8]).p_two_sided < 0.01);
    assert.equal(S.trend(Array(8).fill(1)).p_two_sided, 1);
    assert.equal(S.trend([1, 2, 3, 4, 5, 6, 7, 8]).slope_per_period, 1);
  });
});

describe("reporting model", () => {
  test("missing is never coerced to zero", () => {
    for (const v of [null, undefined, "", " ", false, NaN, "n/a"]) assert.equal(M.num(v), undefined);
    assert.equal(M.num(0), 0);
    assert.equal(M.num("1,000"), 1000);
    assert.equal(M.strictSum([1, undefined]), undefined);
    assert.equal(M.strictSum([]), undefined);
    assert.equal(M.cell("customerio", "campaign", "revenue", 0).value, null);
    assert.match(M.cell("customerio", "campaign", "revenue", undefined).note, /not available from this API/);
  });
  test("a zero denominator gives no rate", () => {
    const r = M.rateOf(row(0, 0, "2026-01-05"), "click_rate");
    assert.equal(r.value, null);
    assert.match(r.reason, /zero/);
  });
  test("the denominator falls back for all rows together", () => {
    const a = row(5, 100, "2026-01-05", { send: 110 });
    const b = row(5, null, "2026-01-12", { send: 110 });
    assert.equal(M.commonDenominator("click_rate", [a]), "delivered");
    assert.equal(M.commonDenominator("click_rate", [a, b]), "send");
  });
  test("local midnight respects daylight saving and unusual offsets", () => {
    assert.equal(M.zonedMidnight("2026-03-30", "Europe/London").toISOString(), "2026-03-29T23:00:00.000Z");
    assert.equal(M.zonedMidnight("2026-01-30", "Europe/London").toISOString(), "2026-01-30T00:00:00.000Z");
    assert.equal(M.zonedMidnight("2026-01-30", "Asia/Kathmandu").toISOString(), "2026-01-29T18:15:00.000Z");
  });
  test("bad dates and zones are refused", () => {
    assert.throws(() => M.buildBuckets({ start: "2026-02-30", end: "2026-03-01" }), RangeError);
    assert.throws(() => M.buildBuckets({ start: "2026-03-02", end: "2026-03-01" }), RangeError);
    assert.throws(() => M.assertTimezone("Nowhere/Town"), RangeError);
  });
  test("every matrix row covers every metric and says where it came from", () => {
    for (const [p, types] of Object.entries(MATRIX)) for (const [t, c] of Object.entries(types)) {
      assert.deepEqual(Object.keys(c.metrics).sort(), [...METRICS].sort(), `${p}.${t}`);
      assert.match(c.doc_url, /^https:/);
      for (const m of Object.values(c.metrics)) assert.equal(typeof m.verified, "boolean");
    }
  });
});

describe("reporting analysis", () => {
  const steady = [[50, 1000], [52, 1000], [48, 1000], [51, 1000], [49, 1000], [50, 1000]];
  test("flags an unusual step and only that step, with no causal words", () => {
    const rows = [...weeks([...steady, [90, 1000]], "odd"), ...weeks([...steady, [51, 1000]], "plain")];
    const h = A.stepHistory(rows, ["click_rate"]);
    assert.equal(h.tests, 2);
    assert.match(h.results.find((r) => r.step.id === "odd").verdict, /^above/);
    assert.match(h.results.find((r) => r.step.id === "plain").verdict, /^within/);
    assert.doesNotMatch(JSON.stringify(h.results), /caus/i);
  });
  test("refuses lifetime and overlapping history", () => {
    assert.throws(() => A.stepHistory([row(1, 2, "2026-01-05", { lifetime: true })]), /Lifetime/);
    assert.throws(() => A.stepHistory([row(1, 200, "2026-01-05"), row(1, 200, "2026-01-07")]), /overlap/);
  });
  const arms = (a, b, n = 1000) => [row(a, n, "2026-01-05", { variant: "a" }), row(b, n, "2026-01-05", { variant: "b" })];
  test("variants: counts, interval, one-sided p; causal wording needs control and randomisation", () => {
    const plain = A.compareVariants(arms(50, 80), { baseline_variant_id: "a" });
    const c = plain.results[0].comparisons[0];
    assert.equal(plain.results[0].arms[1].count, 80);
    assert.ok(c.interval_95.low > 0 && c.p_one_sided < 0.05);
    assert.match(c.verdict, /not a proven effect/);
    assert.equal(A.compareVariants(arms(50, 80), { baseline_variant_id: "a", randomised: true }).causal_reading_allowed, false);
    assert.equal(A.compareVariants(arms(50, 80), { control_variant_id: "a" }).causal_reading_allowed, false);
    assert.match(A.compareVariants(arms(50, 80), { control_variant_id: "a", randomised: true }).results[0].comparisons[0].verdict, /caused/);
  });
  test("variants: no assumed baseline, small arms, missing and impossible counts", () => {
    assert.equal(A.compareVariants(arms(5, 8)).results[0].status, "needs_baseline");
    assert.equal(A.compareVariants(arms(5, 8, 50), { baseline_variant_id: "a" }).results[0].comparisons[0].status, "not_enough_data");
    assert.equal(A.compareVariants(arms(null, 8), { baseline_variant_id: "a" }).results[0].comparisons[0].status, "not_available");
    assert.equal(A.compareVariants(arms(5, 8, 0), { baseline_variant_id: "a" }).results[0].comparisons[0].status, "not_available");
    assert.equal(A.compareVariants(arms(1500, 8), { baseline_variant_id: "a" }).results[0].comparisons[0].status, "not_available");
    assert.throws(() => A.compareVariants(arms(5, 8), { baseline_variant_id: "zz" }), /No variant/);
  });
  test("trend with a gap is not fitted", () => {
    assert.equal(A.trendReport(weeks([...steady, [null, 1000], [50, 1000]])).results[0].status, "not_available");
  });
  test("deliverability: breach, watch, small sample, no volume", () => {
    const b = (x, n) => A.deliverability([row(x, n, "2026-01-05", { metric: "complaint" })]).results.find((r) => r.rate === "complaint_rate").status;
    assert.equal(b(0, 0), "no_volume");
    assert.equal(b(1, 100), "not_enough_data");
    assert.equal(b(0, 10_000), "ok");
    assert.equal(b(13, 10_000), "watch");
    assert.equal(b(30, 10_000), "breach");
    assert.equal(b(90, 10_000), "severe");
  });
  test("channel mix withholds shares and never adds currencies", () => {
    const a = row(10, 100, "2026-01-05", { metric: "revenue" });
    const b = row(10, 100, "2026-01-05", { metric: "revenue", id: "s2" });
    a.currency = "USD"; b.currency = "EUR"; b.channel = "sms";
    assert.equal(A.channelMix([a, b]).channels[0].metrics.revenue.value, null);
    b.metrics.delivered = M.cell("t", "t", "delivered", undefined);
    assert.equal(A.channelMix([a, b]).channels[0].metrics.delivered.share, null);
  });
});

describe("reporting adapters", () => {
  before(() => { globalThis.fetch = async (u, i) => respond(String(u), i); });
  after(() => { globalThis.fetch = REAL; });
  beforeEach(() => { calls.length = 0; state.handler = null; });

  test("Braze canvas: 14-day chunks, no day twice, missing step fields stay missing", async () => {
    const d = await pull({ platform: "braze", program_id: "x", start: "2026-02-01", end: "2026-03-08" });
    assert.equal(calls.length, 3);
    assert.equal(step(d, "step-1").metrics.send.value, 420 * 36);
    assert.equal(step(d, "step-2").metrics.bounce.value, 4 * 36);
    const bare = step(d, "step-3").metrics;
    assert.equal(bare.delivered.value, null);
    assert.equal(bare.unique_click.value, null, "total clicks must not stand in for unique clicks");
    assert.equal(bare.conversion.value, null);
    assert.equal(step(d, "step-1").metrics.delivered.verified, false);
    assert.equal(step(d, "step-1").currency, "USD");
    assert.equal(d.rows.find((r) => r.variant?.id === "variant-b").metrics.entries.value, 230 * 36);
  });
  test("Braze: a field missing on one day withholds the total", async () => {
    state.handler = (u, i, json) => u.pathname === "/campaigns/data_series" && json({ data: [
      { time: "2026-03-02", messages: { email: [{ variation_api_id: "v", sent: 5, delivered: 5 }] } },
      { time: "2026-03-03", messages: { email: [{ variation_api_id: "v", sent: 5 }] } },
    ] });
    const d = await pull({ platform: "braze", program_type: "campaign", program_id: "c" });
    assert.equal(step(d, "c").metrics.delivered.status, "incomplete");
    assert.equal(step(d, "c").metrics.send.value, 10);
    assert.equal(d.truncated, true, "five days never arrived");
  });
  test("Braze: a period ending today never asks for the future", async () => {
    await pull({ platform: "braze", program_id: "x", end: "2026-03-08", now: new Date("2026-03-08T10:00:00Z") });
    assert.ok(calls[0].url.includes("2026-03-08T10%3A00%3A00"));
  });
  test("Braze 429 surfaces as rate_limited", async () => {
    state.handler = (u, i, json) => json({ message: "slow down" }, 429);
    await assert.rejects(pull({ platform: "braze", program_id: "x" }), (e) => e.code === "rate_limited");
  });
  test("Klaviyo: pages to the end, splits variations, uses the account zone and currency", async () => {
    const d = await pull({ platform: "klaviyo", program_id: "PROG1", conversion_metric_id: "M1" });
    assert.equal(step(d, "MSG1").metrics.send.value, 1000);
    assert.equal(step(d, "MSG2").metrics.send.value, 2000);
    assert.equal(d.rows.filter((r) => r.scope === "variant").length, 2);
    assert.equal(d.rows[0].period.timezone, "Europe/London");
    assert.equal(d.rows[0].currency, "GBP");
    assert.equal(calls.filter((c) => c.method === "POST").length, 2);
  });
  test("Klaviyo: metric id required; campaigns have no history; a short Retry-After is honoured", async () => {
    await assert.rejects(pull({ platform: "klaviyo", program_id: "PROG1" }), /conversion_metric_id/);
    await assert.rejects(pull({ platform: "klaviyo", program_type: "campaign", program_id: "PROG1", conversion_metric_id: "M", periods: 3 }), /no campaign series/);
    let hit = 0;
    state.handler = (u, i, json) => u.pathname.includes("values") && hit++ === 0 && json({ errors: [] }, 429, { "retry-after": "1" });
    const d = await pull({ platform: "klaviyo", program_type: "campaign", program_id: "PROG1", conversion_metric_id: "M" });
    assert.equal(step(d, "MSG1").metrics.send.value, 1000);
  });
  test("Klaviyo: a long Retry-After is returned, not slept through", async () => {
    state.handler = (u, i, json) => u.pathname.includes("values") && json({ errors: [] }, 429, { "retry-after": "600" });
    await assert.rejects(pull({ platform: "klaviyo", program_id: "PROG1", conversion_metric_id: "M" }), (e) => e.code === "rate_limited" && e.retryAfter === 600);
  });
  test("Klaviyo flow history from the daily series, 60 days a call", async () => {
    const d = await pull({ platform: "klaviyo", program_id: "PROG1", conversion_metric_id: "M", periods: 10 });
    assert.equal(calls.filter((c) => c.url.includes("series")).length, 2);
    assert.equal(d.rows.filter((r) => r.scope === "step").length, 10);
    assert.equal(d.rows[0].metrics.send.value, 7000);
  });
  test("Customer.io: pages actions, skips webhooks, revenue not available, daylight-saving week", async () => {
    const d = await pull({ platform: "customerio", program_id: "7", timezone: "Europe/London", start: "2026-03-02", end: "2026-03-08" });
    assert.deepEqual(d.rows.map((r) => r.channel).sort(), ["email", "sms"]);
    assert.equal(step(d, "11").metrics.unique_click.value, 42);
    assert.equal(step(d, "11").metrics.revenue.status, "not_available");
    assert.ok(calls.some((c) => c.url.includes("version=2") && c.url.includes("tz=Europe%2FLondon")));
  });
  test("Customer.io: series that cannot be matched to days are refused", async () => {
    state.handler = (u, i, json) => u.pathname.endsWith("/metrics") && json({ metric: { series: { sent: [1, 2] } } });
    await assert.rejects(pull({ platform: "customerio", program_id: "7" }), /cannot be matched/);
  });
  test("Customer.io newsletter: 45-day reach", async () => {
    const d = await pull({ platform: "customerio", program_type: "newsletter", program_id: "9", start: "2026-03-20", end: "2026-03-26" });
    assert.equal(step(d, "9").metrics.send.value, 140);
    assert.equal(step(d, "9").metrics.unique_open.value, null);
    assert.equal(step(d, "9").period.timezone, "America/New_York");
    await assert.rejects(pull({ platform: "customerio", program_type: "newsletter", program_id: "9", start: "2026-01-01", end: "2026-01-07" }), /not available from this API/);
  });
  test("Mailchimp: derived delivered, subscriber clicks, store data only when present", async () => {
    const d = await pull({ platform: "mailchimp", program_id: "c1", start: "2026-02-01", end: "2026-02-28" });
    const m = step(d, "c1").metrics;
    assert.equal(m.delivered.value, 4950);
    assert.equal(m.delivered.status, "derived");
    assert.equal(m.unique_click.value, 250);
    assert.equal(step(d, "c1").currency, "EUR");
    assert.equal(d.rows.find((r) => r.variant?.id === "a").metrics.send.value, null);
    await assert.rejects(pull({ platform: "mailchimp", program_id: "c1", periods: 8 }), /lifetime totals only/);
  });
  test("Mailchimp: pages every report; no store is not zero revenue", async () => {
    const d = await pull({ platform: "mailchimp", program_id: "all", start: "2026-02-01", end: "2026-02-28" });
    assert.equal(d.rows.length, 250);
    assert.equal(calls.length, 2);
    assert.equal(d.rows[0].metrics.revenue.value, null);
    assert.equal(d.truncated, false);
  });
  test("Iterable: pages campaigns, parses quoted CSV, unknown headers are missing, all unverified", async () => {
    const d = await pull({ platform: "iterable", program_type: "workflow", program_id: "77" });
    assert.equal(step(d, "501").metrics.send.value, 1000);
    assert.equal(step(d, "501").metrics.unique_click.value, null);
    assert.equal(step(d, "502").metrics.send.value, null);
    assert.equal(step(d, "502").metrics.delivered.value, 0, "a reported zero is a zero");
    assert.ok(Object.values(step(d, "501").metrics).every((c) => c.verified === false));
    assert.deepEqual(csvRows('a,"b ""q"", c"\r\n\r\n1,"x\ny"'), [["a", 'b "q", c'], ["1", "x\ny"]]);
  });
  test("Iterable experiment marks the control", async () => {
    const d = await pull({ platform: "iterable", program_type: "experiment", program_id: "33" });
    assert.deepEqual(d.rows.map((r) => r.variant.is_control), [true, false]);
  });
  test("SFMC: entries and goal only, message metrics not available", async () => {
    const d = await pull({ platform: "sfmc", program_id: "journey-1" });
    assert.equal(d.rows[0].metrics.entries.value, 500);
    assert.equal(d.rows[0].metrics.unique_open.status, "not_available");
    assert.equal(d.rows[0].metrics.conversion.verified, false);
    await assert.rejects(pull({ platform: "sfmc", program_id: "other" }), (e) => e.code === "not_found");
  });
  test("missing credentials are a setup message, and the future is refused", async () => {
    assert.equal((await pull({ platform: "klaviyo", config: {}, program_id: "P", conversion_metric_id: "M" })).setup.needs_setup, true);
    await assert.rejects(pull({ platform: "braze", program_id: "x", start: "2026-05-01", end: "2026-05-07" }), /future/);
  });
  test("no adapter sends a write", () => {
    const dir = fileURLToPath(new URL("../../server/reporting", import.meta.url));
    const src = fs.readdirSync(dir, { recursive: true }).filter((f) => f.endsWith(".js")).map((f) => fs.readFileSync(path.join(dir, f), "utf8")).join("\n");
    assert.doesNotMatch(src, /brazePost|sfmcPost|method: "(PUT|PATCH|DELETE)"/);
    assert.equal(src.match(/method: "POST"/g).length, 1, "only Klaviyo's report queries are POSTs");
  });
});

describe("reporting snapshots", () => {
  const cfg = { defaultOutputDir: fs.mkdtempSync(path.join(os.tmpdir(), "orbit-report-")) };
  const data = (x) => ({ rows: [row(x, 100, "2026-01-05")], provenance: {}, warnings: [], truncated: false });
  test("same numbers keep the version; a restatement adds one and says what moved", () => {
    const one = saveSnapshot(cfg, data(5));
    assert.equal(one.created, true);
    const bytes = fs.readFileSync(one.file, "utf8");
    assert.equal(saveSnapshot(cfg, data(5), new Date("2027-01-01")).created, false);
    const two = saveSnapshot(cfg, data(6));
    assert.equal(two.version, 2);
    assert.equal(two.restates, one.id);
    assert.deepEqual([two.changes[0].metric, two.changes[0].before, two.changes[0].after], ["unique_click", 5, 6]);
    assert.equal(fs.readFileSync(one.file, "utf8"), bytes);
    assert.equal(saveSnapshot(cfg, data(5)).version, 3, "going back to old numbers is still a restatement");
    assert.equal(listSnapshots(cfg).length, 3);
  });
  test("an altered file is refused, and an id cannot leave the folder", () => {
    const { id, file } = saveSnapshot(cfg, data(9));
    fs.chmodSync(file, 0o644);
    fs.writeFileSync(file, fs.readFileSync(file, "utf8").replace('"value": 9', '"value": 99'));
    assert.throws(() => readSnapshot(cfg, id), /altered/);
    assert.throws(() => readSnapshot(cfg, "../../etc/passwd"), /Not a snapshot id/);
  });
  test("partial and mixed data are not saved", () => {
    assert.throws(() => saveSnapshot(cfg, { ...data(1), truncated: true }), /cut short/);
    assert.throws(() => saveSnapshot(cfg, { ...data(1), rows: [row(1, 2, "2026-01-05"), row(1, 2, "2026-01-12")] }), /one program and one period/);
  });
});

describe("reporting over stdio", () => {
  let client;
  let home;
  let log;
  const called = new Set();
  const call = async (name, args) => {
    const res = await client.callTool(name, args);
    called.add(name);
    const text = res.content.map((c) => c.text).join("");
    let body;
    try { body = JSON.parse(text); } catch { assert.fail(`${name}: ${text.slice(0, 300)}`); }
    return { res, body };
  };
  const braze = { platform: "braze", program_id: "canvas-x", start: "2026-03-02", end: "2026-03-08" };

  before(async () => {
    home = makeTempWorkspace();
    log = path.join(home, "calls.log");
    const preload = pathToFileURL(fileURLToPath(new URL("../fixtures/reporting/mock-fetch.mjs", import.meta.url))).href;
    client = await spawnMcpClient({
      timeoutMs: 60_000,
      env: { ...ENV, ORBIT_HOME_ROOT: home, ORBIT_DEFAULT_OUTPUT_DIR: path.join(home, "out"), ORBIT_REPORT_MOCK: "1", ORBIT_REPORT_CALL_LOG: log, NODE_OPTIONS: `--import ${preload}` },
    });
  });
  after(async () => { if (client) await client.close(); });

  test("all ten tools are listed", async () => {
    const names = (await client.listTools()).map((t) => t.name);
    for (const d of REPORT_TOOL_DEFINITIONS) assert.ok(names.includes(d.name), d.name);
    assert.equal(names.filter((n) => n.startsWith("orbit_report_")).length, 10);
  });
  test("capabilities", async () => {
    const { body } = await call("orbit_report_capabilities", {});
    assert.equal(Object.keys(body.platforms).length, 6);
  });
  for (const [name, args, key] of [
    ["orbit_report_step_performance", {}, "steps"],
    ["orbit_report_variants", { program_type: "campaign", program_id: "c", baseline_variant_id: "v1" }, "results"],
    ["orbit_report_deliverability", { bounce_threshold: 0.03 }, "results"],
    ["orbit_report_channel_mix", {}, "channels"],
    ["orbit_report_trend", { periods: 8 }, "results"],
  ]) {
    test(`${name} answers with provenance, definitions and denominators`, async () => {
      const { body, res } = await call(name, { ...braze, ...args });
      assert.notEqual(res.isError, true, JSON.stringify(body));
      assert.ok(body[key].length > 0);
      const p = body.provenance[0];
      assert.ok(p.source && p.endpoint && p.pulled_at && p.definitions);
      assert.ok(body.rate_definitions.click_rate);
    });
  }
  test("step history finds the planted change", async () => {
    const { body } = await call("orbit_report_step_history", { ...braze, rates: ["click_rate"], periods: 8 });
    const r = body.results.find((x) => x.step.id === "step-1");
    assert.equal(r.status, "tested");
    assert.match(r.verdict, /^above/);
    assert.notEqual(body.results.find((x) => x.step.id === "step-3").status, "tested");
  });
  test("snapshot saves, lists, reads and feeds another tool", async () => {
    const { body: s } = await call("orbit_report_snapshot", { action: "save", ...braze });
    assert.equal(s.version, 1);
    assert.equal((await call("orbit_report_snapshot", { action: "list" })).body.snapshots.length, 1);
    assert.equal((await call("orbit_report_snapshot", { action: "get", snapshot_id: s.id })).body.sha256, s.sha256);
    const { body } = await call("orbit_report_step_performance", { snapshot_ids: [s.id] });
    assert.equal(body.provenance[0].snapshot_id, s.id);
  });
  test("summary gives markdown and JSON", async () => {
    const { body } = await call("orbit_report_summary", { ...braze, periods: 8, title: "Synthetic report" });
    assert.match(body.markdown, /## Definitions/);
    assert.match(body.markdown, /not available from this API/);
    assert.equal(body.json.title, "Synthetic report");
  });
  test("HTML is self-contained and escaped", async () => {
    const { body } = await call("orbit_report_html", { ...braze, periods: 8, title: "Synthetic report" });
    const html = fs.readFileSync(body.file, "utf8");
    assert.doesNotMatch(html, /<script|<link|<img|@import|url\(/i);
    assert.doesNotMatch(html, /Hello <b>/);
    assert.match(html, /Hello &lt;b&gt;/);
    if (process.env.ORBIT_TEST_RUN_DIR) fs.copyFileSync(body.file, path.join(process.env.ORBIT_TEST_RUN_DIR, "lifecycle-report.html"));
  });
  test("own rows work; bad input is a clear error", async () => {
    const mine = { program: "P", step: "S", channel: "email", start: "2026-03-02", end: "2026-03-08", metrics: { send: 10 } };
    const { body } = await call("orbit_report_step_performance", { rows: [mine] });
    assert.equal(body.steps[0].metrics.unique_click.value, null);
    assert.equal((await call("orbit_report_step_performance", { rows: [mine, mine] })).res.isError, true);
    assert.equal((await call("orbit_report_step_performance", {})).res.isError, true);
    assert.equal((await call("orbit_report_step_performance", { rows: [mine], ...braze })).res.isError, true);
  });
  test("every tool was called, and the server only read", () => {
    assert.deepEqual([...called].sort(), REPORT_TOOL_DEFINITIONS.map((d) => d.name).sort());
    assert.deepEqual([...new Set(fs.readFileSync(log, "utf8").trim().split("\n"))].filter((l) => !l.startsWith("GET rest.iad-01.braze.com/")), []);
  });
});
