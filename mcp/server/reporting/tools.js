/** orbit_report_* — lifecycle reporting over any supported ESP. Read only against ESPs. */
import fs from "node:fs";
import path from "node:path";
import { z } from "zod";
import { MAX_SHORT_STRING, MAX_SHORT_ARRAY, MAX_LONG_ARRAY } from "../input-limits.js";
import { EspApiError } from "../esp/errors.js";
import { REGISTERED_PLATFORMS, resolvePlatform } from "../esp/registry.js";
import { CHECKED_ON, MATRIX, METRICS } from "./matrix.js";
import { RATES, assertDate, assertTimezone, cell } from "./model.js";
import { pullReport } from "./pull.js";
import { listSnapshots, readSnapshot, saveSnapshot } from "./snapshots.js";
import * as A from "./analyse.js";
import { toHtml, toMarkdown } from "./render.js";

let provider = null;
export function setReportRuntimeConfig(getter) {
  provider = getter;
}
function runtime() {
  if (!provider) throw new EspApiError({ code: "esp_error", detail: "Reporting is not wired to runtime config." });
  return provider();
}

const str = () => z.string().max(MAX_SHORT_STRING);
const RATE_NAMES = Object.keys(RATES);
const PROGRAM_TYPES = [...new Set(Object.values(MATRIX).flatMap((m) => Object.keys(m)))];

const source = {
  platform: z.enum(REGISTERED_PLATFORMS).optional(),
  program_id: str().optional().describe("Canvas, flow, campaign, newsletter or journey id. Mailchimp also takes \"all\"."),
  program_type: z.enum(PROGRAM_TYPES).optional(),
  program_name: str().optional(),
  start: str().optional().describe("First day, YYYY-MM-DD."),
  end: str().optional().describe("Last day, inclusive."),
  timezone: str().optional().describe("Region name; default UTC."),
  conversion_metric_id: str().optional().describe("Klaviyo: required."),
  snapshot_ids: z.array(str()).max(MAX_SHORT_ARRAY).optional().describe("Use saved snapshots instead of a live pull."),
  rows: z.array(z.object({
    platform: str().optional(), program: str(), step: str().optional(), variant: str().optional(), channel: str(),
    start: str(), end: str(), currency: str().optional(), metrics: z.record(z.string(), z.number().nonnegative()),
  })).max(MAX_LONG_ARRAY).optional().describe("Or your own rows. Leave out a metric you do not have; never send 0 for it."),
};
const periods = z.number().int().min(1).max(26).optional().describe("Equal periods ending at the one given; default 8.");

function ownRows(list, timezone) {
  const seen = new Set();
  return list.map((r) => {
    assertDate(r.start, "start");
    assertDate(r.end, "end");
    if (r.end < r.start) throw new RangeError("A row ends before it starts.");
    const unknown = Object.keys(r.metrics).filter((m) => !METRICS.includes(m));
    if (unknown.length) throw new RangeError(`Unknown metric ${unknown.join(", ")}. Valid: ${METRICS.join(", ")}.`);
    const key = JSON.stringify([r.platform, r.program, r.step, r.variant, r.channel, r.start, r.end]);
    if (seen.has(key)) throw new RangeError("Two rows describe the same step, variant, channel and period.");
    seen.add(key);
    return {
      platform: r.platform ?? "supplied", scope: r.variant ? "variant" : r.step ? "step" : "program",
      program: { id: r.program, name: r.program, type: "supplied" },
      step: r.step ? { id: r.step, name: r.step } : null,
      variant: r.variant ? { id: r.variant, name: r.variant, is_control: null } : null,
      channel: r.channel, currency: r.currency ?? null,
      period: { start: r.start, end: r.end, timezone, basis: "event_window", days_with_data: null },
      metrics: Object.fromEntries(METRICS.map((m) => [m, cell("supplied", "supplied", m, r.metrics[m])])),
      provenance: { source: "supplied", endpoint: null, pulled_at: null },
    };
  });
}

async function load(args, periodCount = 1) {
  const config = runtime();
  const picked = [args.rows?.length, args.snapshot_ids?.length, args.program_id].filter(Boolean).length;
  if (picked !== 1) {
    throw new EspApiError({ code: "esp_error", detail: "Give exactly one source: program_id with start and end, snapshot_ids, or rows." });
  }
  if (args.rows?.length) {
    const tz = assertTimezone(args.timezone ?? "UTC");
    return {
      rows: ownRows(args.rows, tz), truncated: false,
      warnings: ["Numbers were supplied by the user and were not checked against an ESP."],
      provenance: [{ source: "supplied rows", endpoint: null, pulled_at: null, definitions: null }],
    };
  }
  if (args.snapshot_ids?.length) {
    const snaps = [...new Set(args.snapshot_ids)].map((id) => readSnapshot(config, id));
    const seen = new Set();
    for (const s of snaps) {
      const key = JSON.stringify(s.identity);
      if (seen.has(key)) throw new EspApiError({ code: "esp_error", detail: "Two versions of the same period were given. Choose one." });
      seen.add(key);
    }
    return {
      rows: snaps.flatMap((s) => s.rows), truncated: false,
      warnings: [...new Set(snaps.flatMap((s) => s.warnings))],
      provenance: snaps.map((s) => ({ ...s.provenance, snapshot_id: s.id, sha256: s.sha256 })),
    };
  }
  const platform = resolvePlatform(args.platform, config);
  const res = await pullReport({ ...args, platform, config, periods: periodCount });
  if (res.setup) return res;
  return { ...res, provenance: [res.provenance] };
}

const reply = (payload) => ({ content: [{ type: "text", text: JSON.stringify(payload, null, 2) }] });

function tool(fn) {
  return async (args = {}) => {
    try {
      return reply(await fn(args));
    } catch (err) {
      if (err instanceof EspApiError) return { ...reply(err.toResponse()), isError: true };
      if (err instanceof RangeError) return { ...reply({ error: true, code: "invalid_input", detail: err.message }), isError: true };
      throw err;
    }
  };
}

const NO_CAUSE = "Comparisons here describe differences. Nothing here shows cause, because no control is part of this report.";

const DENOMINATORS = Object.fromEntries(Object.entries(RATES).map(([k, r]) => [k, `${r.numerator} / first of ${r.denominators.join(", ")} that every compared row has`]));

function wrap(data, body) {
  return {
    ...body,
    provenance: data.provenance, rate_definitions: DENOMINATORS,
    unavailable: A.unavailableIn(data.rows), truncated: data.truncated, notes: data.warnings,
  };
}

/** Load, then report; a needs_setup object passes straight through. */
const report = (fn, count = () => 1) => tool(async (args) => {
  const data = await load(args, count(args));
  return data.setup ?? wrap(data, fn(data, args));
});

async function buildSummary(args) {
  const count = args.periods ?? 1;
  const data = await load(args, count);
  if (data.setup) return data;
  const current = A.stepRows(A.latestPeriod(data.rows));
  const first = current[0] ?? data.rows[0];
  if (!first) throw new EspApiError({ code: "esp_error", detail: "The API returned no rows for this period. That is no data, not zero." });
  const several = new Set(A.stepRows(data.rows).map((r) => r.period.start)).size > 1 && first.period.basis !== "lifetime";
  const name = args.title ?? args.program_name ?? first.program.name ?? first.program.id;
  return {
    summary: {
      title: args.title ?? `Lifecycle report: ${name}`,
      generated_at: new Date().toISOString(), period: first.period, causality: NO_CAUSE,
      steps: A.stepPerformance(data.rows),
      history: several ? A.stepHistory(data.rows) : null,
      deliverability: A.deliverability(data.rows), channel_mix: A.channelMix(data.rows),
      unavailable: A.unavailableIn(data.rows), rate_definitions: DENOMINATORS,
      provenance: data.provenance, truncated: data.truncated, warnings: [...new Set(data.warnings)],
    },
  };
}

const tag = "Every output shows source, endpoint, pulled-at, definitions and denominators.";

export const REPORT_TOOL_DEFINITIONS = [
  {
    name: "orbit_report_capabilities",
    inputSchema: {
      title: "Report Capabilities",
      description: "Which reporting metrics each ESP's API publishes: full, partial or unavailable, the field, its definition, and whether it was confirmed in public docs. No network, no credentials.",
      inputSchema: { platform: source.platform },
    },
    handler: tool(async ({ platform } = {}) => ({
      checked_on: CHECKED_ON, metrics: METRICS, rates: DENOMINATORS,
      platforms: platform ? { [platform]: MATRIX[platform] } : MATRIX,
    })),
  },
  {
    name: "orbit_report_step_performance",
    inputSchema: {
      title: "Report: Performance by Step",
      description: `Counts and rates for each step of a canvas, flow or campaign over one period. A metric the API does not publish is "not available from this API", never zero. ${tag}`,
      inputSchema: source,
    },
    handler: report((d) => ({ steps: A.stepPerformance(d.rows) })),
  },
  {
    name: "orbit_report_step_history",
    inputSchema: {
      title: "Report: Step Against Its Own History",
      description: `Is this period unusual for this step? Tests each step against its own earlier periods with a quasi-binomial prediction interval, adjusted for the number of tests, with a minimum sample. Says "not enough data" below it. Describes; does not explain. ${tag}`,
      inputSchema: { ...source, periods, rates: z.array(z.enum(RATE_NAMES)).max(MAX_SHORT_ARRAY).optional() },
    },
    handler: report((d, a) => A.stepHistory(d.rows, a.rates), (a) => a.periods ?? 8),
  },
  {
    name: "orbit_report_variants",
    inputSchema: {
      title: "Report: Variant Comparison",
      description: `Compare variants: counts, rates, a 95% interval for the difference and a one-sided p. Name the baseline. Causal wording only with control_variant_id and randomised: true. ${tag}`,
      inputSchema: {
        ...source, rate: z.enum(RATE_NAMES).optional(), baseline_variant_id: str().optional(),
        control_variant_id: str().optional().describe("A held-out or unchanged arm."),
        randomised: z.boolean().optional().describe("True only if the user confirmed a random split."),
        direction: z.enum(["greater", "less"]).optional().describe("Chosen before looking; default greater."),
      },
    },
    handler: report((d, a) => A.compareVariants(d.rows, a)),
  },
  {
    name: "orbit_report_trend",
    inputSchema: {
      title: "Report: Trend",
      description: `One metric or rate per step over equal periods, with a Mann–Kendall test and Theil–Sen slope from 8 periods. ${tag}`,
      inputSchema: { ...source, periods, metric: z.enum([...RATE_NAMES, ...METRICS]).optional() },
    },
    handler: report((d, a) => A.trendReport(d.rows, a.metric), (a) => a.periods ?? 8),
  },
  {
    name: "orbit_report_snapshot",
    inputSchema: {
      title: "Report: Period Snapshot",
      description: "Save, get or list period snapshots on this machine. A saved snapshot never changes; different numbers for the same period become a new version that lists what moved.",
      inputSchema: { action: z.enum(["save", "get", "list"]), snapshot_id: str().optional(), ...source },
    },
    handler: tool(async (args) => {
      const config = runtime();
      if (args.action === "list") return { snapshots: listSnapshots(config) };
      if (args.action === "get") return readSnapshot(config, args.snapshot_id);
      if (args.snapshot_ids?.length) throw new RangeError("Save takes a live source or rows.");
      const data = await load(args);
      if (data.setup) return data.setup;
      return saveSnapshot(config, { ...data, provenance: data.provenance[0] });
    }),
  },
  {
    name: "orbit_report_deliverability",
    inputSchema: {
      title: "Report: Deliverability Watch",
      description: `Bounce, complaint and unsubscribe rates per step with 95% intervals against thresholds you can change. ${tag}`,
      inputSchema: {
        ...source,
        bounce_threshold: z.number().min(0).max(1).optional(), complaint_threshold: z.number().min(0).max(1).optional(),
        unsubscribe_threshold: z.number().min(0).max(1).optional(),
      },
    },
    handler: report((d, a) => A.deliverability(d.rows, Object.fromEntries(Object.entries({
      bounce_rate: a.bounce_threshold, complaint_rate: a.complaint_threshold, unsubscribe_rate: a.unsubscribe_threshold,
    }).filter(([, v]) => v !== undefined)))),
  },
  {
    name: "orbit_report_channel_mix",
    inputSchema: {
      title: "Report: Channel Mix",
      description: `Messages and attributed results by channel, with shares only where every channel reports the metric. Currencies are never added together. ${tag}`,
      inputSchema: source,
    },
    handler: report((d) => A.channelMix(d.rows)),
  },
  {
    name: "orbit_report_summary",
    inputSchema: {
      title: "Report: Summary",
      description: `One period as markdown plus JSON: steps, history when periods is over 1, deliverability, channel mix and what is missing. ${tag}`,
      inputSchema: { ...source, periods: periods.describe("Default 1."), title: str().optional() },
    },
    handler: tool(async (args) => {
      const r = await buildSummary(args);
      return r.setup ?? { markdown: toMarkdown(r.summary), json: r.summary };
    }),
  },
  {
    name: "orbit_report_html",
    inputSchema: {
      title: "Report: HTML File",
      description: `Write the summary as one self-contained HTML file in the output folder. No scripts, no remote assets, never uploaded. ${tag}`,
      inputSchema: { ...source, periods: periods.describe("Default 1."), title: str().optional() },
    },
    handler: tool(async (args) => {
      const r = await buildSummary(args);
      if (r.setup) return r.setup;
      const config = runtime();
      if (!config.defaultOutputDir) throw new EspApiError({ code: "esp_error", detail: "No output folder is configured." });
      const dir = path.join(config.defaultOutputDir, "reports");
      fs.mkdirSync(dir, { recursive: true });
      const stamp = r.summary.generated_at.replace(/[:.]/g, "-");
      const slug = r.summary.title.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "report";
      const file = path.join(dir, `${slug}-${stamp}.html`);
      const html = toHtml(r.summary);
      fs.writeFileSync(file, html, { flag: "wx", mode: 0o600 });
      return {
        file, bytes: Buffer.byteLength(html), period: r.summary.period, causality: r.summary.causality,
        provenance: r.summary.provenance, rate_definitions: DENOMINATORS, unavailable: r.summary.unavailable,
        truncated: r.summary.truncated, notes: r.summary.warnings,
      };
    }),
  },
];
