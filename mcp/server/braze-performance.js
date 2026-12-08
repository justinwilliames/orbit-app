/**
 * Braze performance/analytics data operations for Orbit.
 *
 * Pulls time-series data from Canvas, Campaign, Segment, and KPI endpoints
 * to build lifecycle performance reports.
 */

import { brazeGet, validateBrazeSetup } from "./braze-api.js";

export async function pullBrazePerformance({
  config,
  canvasIds = [],
  campaignIds = [],
  segmentIds = [],
  includeKpis = true,
  days = 30,
  // Optional [{ campaign_id, send_id }] pairs for API-campaign send stats,
  // passed from the tool's optional `sends` param (server/index.js). When it
  // is empty the result carries no `sends` key at all.
  sends = [],
  resumeState,
  shouldYield
}) {
  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  const yieldIf = typeof shouldYield === "function" ? shouldYield : () => false;

  // Stable ending_at across resumes so the data is internally
  // consistent even if the resume lands minutes later than the
  // original call.
  const endingAt = resumeState?.ending_at ?? new Date().toISOString();

  // Serialise per-ID pulls so we can checkpoint between IDs. The
  // original parallel-everything pattern was fast for small
  // workspaces but couldn't yield mid-way, so a 30-Canvas report
  // would either complete or fail whole. Now it walks IDs one at a
  // time; if the budget runs out, we save what we have and resume
  // on the next call.
  const canvasData   = resumeState?.canvases   ? [...resumeState.canvases]   : [];
  const campaignData = resumeState?.campaigns  ? [...resumeState.campaigns]  : [];
  const segmentData  = resumeState?.segments   ? [...resumeState.segments]   : [];
  const sendPairs    = Array.isArray(sends) ? sends : [];
  const sendData     = resumeState?.sends      ? [...resumeState.sends]      : [];
  let kpiData        = resumeState?.kpis      ?? undefined;

  const canvasStart   = canvasData.length;
  const campaignStart = campaignData.length;
  const segmentStart  = segmentData.length;
  const sendStart     = sendData.length;

  const yieldPartial = () => ({
    status: "continuation_required",
    perf_partial: {
      progress: `${canvasData.length}/${canvasIds.length} canvases · ${campaignData.length}/${campaignIds.length} campaigns · ${segmentData.length}/${segmentIds.length} segments${kpiData === undefined && includeKpis ? " · KPIs pending" : ""}`,
      canvases_done: canvasData.length,
      campaigns_done: campaignData.length,
      segments_done: segmentData.length,
      kpis_done: kpiData !== undefined
    },
    resume_state: {
      ending_at: endingAt,
      canvases: canvasData,
      campaigns: campaignData,
      segments: segmentData,
      ...(sendPairs.length > 0 ? { sends: sendData } : {}),
      kpis: kpiData
    }
  });

  // Batch-parallel so small requests stay fast while large ones can
  // still checkpoint. Batch size of 5 keeps us under typical Braze
  // API rate limits AND preserves sub-second response for common
  // cases (5–10 IDs complete in one batch each). Larger workspaces
  // trigger the yield check between batches and checkpoint cleanly.
  const BATCH_SIZE = 5;

  const runBatch = async (ids, startIdx, puller, accumulator) => {
    for (let i = startIdx; i < ids.length; i += BATCH_SIZE) {
      const batch = ids.slice(i, i + BATCH_SIZE);
      const batchResults = await Promise.all(batch.map((id) => puller(config, id, days, endingAt)));
      accumulator.push(...batchResults);
      if (i + BATCH_SIZE < ids.length && yieldIf()) return false;
    }
    return true;
  };

  if (!(await runBatch(canvasIds, canvasStart, pullCanvasPerformance, canvasData))) return yieldPartial();
  if (!(await runBatch(campaignIds, campaignStart, pullCampaignPerformance, campaignData))) return yieldPartial();
  if (!(await runBatch(segmentIds, segmentStart, pullSegmentPerformance, segmentData))) return yieldPartial();
  const pullSendPair = (cfg, pair, d, end) =>
    pullSendPerformance(cfg, { campaignId: pair?.campaign_id, sendId: pair?.send_id, days: d, endingAt: end });
  if (!(await runBatch(sendPairs, sendStart, pullSendPair, sendData))) return yieldPartial();
  if (includeKpis && kpiData === undefined) {
    kpiData = await pullKpiData(config, days, endingAt);
  } else if (!includeKpis) {
    kpiData = null;
  }

  const summary = buildPerformanceSummary(canvasData, campaignData, segmentData, kpiData);
  // An unread send (error or permission skip) has null metrics, so it makes
  // the result partial just as an unread programme does.
  const unreadSends = sendData.filter((r) => r?.error || r?.skipped).length;

  return {
    status: summary.unreadable > 0 || unreadSends > 0 ? "partial" : "ok",
    period: { days, ending_at: endingAt },
    // Without this the caller sees status ok, no error, and a pile of
    // absent numbers it has no reason to distrust.
    ...(summary.unreadable > 0
      ? {
          message:
            `${summary.unreadable} of ${canvasData.length + campaignData.length + segmentData.length} programmes could not be read — see the error field on each row. Their metrics are unknown, not zero, and are excluded from every total below. A permissions gap on the analytics endpoints (campaigns.data_series, canvas.data_summary) is the usual cause.`
        }
      : {}),
    ...(unreadSends > 0
      ? {
          sends_message:
            `${unreadSends} of ${sendData.length} sends could not be read. See the error or skipped field on each row. Their metrics are unknown, not zero.`
        }
      : {}),
    canvases: canvasData,
    campaigns: campaignData,
    segments: segmentData,
    ...(sendPairs.length > 0 ? { sends: sendData } : {}),
    kpis: kpiData,
    summary
  };
}

// ---------------------------------------------------------------------------
// Canvas Performance
// ---------------------------------------------------------------------------

async function pullCanvasPerformance(config, canvasId, days, endingAt) {
  try {
    const [details, series, summary] = await Promise.all([
      safeGet(config, "/canvas/details", { canvas_id: canvasId }),
      safeGet(config, "/canvas/data_series", {
        canvas_id: canvasId,
        length: days,
        ending_at: endingAt,
        include_variant_breakdown: true
      }),
      safeGet(config, "/canvas/data_summary", {
        canvas_id: canvasId,
        length: days,
        ending_at: endingAt,
        include_variant_breakdown: true
      })
    ]);

    // Braze returns aggregate counters under data.total_stats; older /canvas
    // payloads put them at data.* directly, so fall back if total_stats is
    // missing. Either way these are entries/conversions counted at the entry
    // step — for scheduled-blast canvases entries can be 0 even when message
    // steps successfully sent, which is why we no longer treat entries as the
    // headline metric.
    const name = details.value?.name ?? canvasId;
    const scheduleType = details.value?.schedule_type ?? null;
    const status = details.error
      ? null
      : details.value?.draft ? "draft" : details.value?.archived ? "archived" : "active";

    // data_summary is where every headline number comes from. If that read
    // failed we know nothing about this canvas's performance — reporting
    // zeros would assert it sent nothing, and the scheduled-blast warning
    // below would invent a reason for a zero that is really a 403.
    if (summary.error) {
      return {
        canvas_id: canvasId,
        name,
        status,
        schedule_type: scheduleType,
        error: `/canvas/data_summary: ${summary.error}`,
        metrics: unreadCanvasMetrics(),
        warnings: [],
        step_metrics: [],
        daily_series: []
      };
    }

    const summaryData = summary.value?.data ?? {};
    const totalStats = summaryData.total_stats ?? summaryData;
    const totalEntries = totalStats.entries ?? 0;
    const totalConversions = totalStats.conversions ?? 0;
    const totalRevenue = totalStats.revenue ?? 0;

    const stepMetrics = extractStepMetrics(summary.value);
    const stepRollup = aggregateStepMetrics(stepMetrics);

    const messageStepCount = countMessageSteps(details.value);
    const warnings = [];
    // Only reachable when data_summary actually answered, so an empty
    // step_stats really is a property of the canvas and not of the read.
    if (messageStepCount > 0 && stepMetrics.length === 0) {
      warnings.push(
        "Canvas has message steps but API returned no step metrics — likely scheduled-blast canvas, falling back to data_summary"
      );
    }
    if (details.error) {
      warnings.push(`/canvas/details read failed (${details.error}) — name, status and message-step count unavailable`);
    }
    if (series.error) {
      warnings.push(`/canvas/data_series read failed (${series.error}) — daily_series omitted; headline metrics are from data_summary only`);
    }

    const delivered = stepRollup.delivered;
    const sent = stepRollup.sent;
    const bouncesTotal = stepRollup.hard_bounces + stepRollup.soft_bounces;

    return {
      canvas_id: canvasId,
      name,
      status,
      schedule_type: scheduleType,
      metrics: {
        sent,
        delivered,
        unique_opens: stepRollup.unique_opens,
        open_rate: rate(stepRollup.unique_opens, delivered),
        unique_clicks: stepRollup.unique_clicks,
        click_rate: rate(stepRollup.unique_clicks, delivered),
        unsubscribes: stepRollup.unsubscribes,
        bounces: bouncesTotal,
        hard_bounces: stepRollup.hard_bounces,
        soft_bounces: stepRollup.soft_bounces,
        conversions: totalConversions,
        conversion_rate: totalEntries > 0
          ? (totalConversions / totalEntries * 100).toFixed(2) + "%"
          : "N/A",
        total_revenue: totalRevenue
      },
      debug: {
        total_entries: totalEntries,
        message_step_count: messageStepCount
      },
      warnings,
      step_metrics: stepMetrics,
      daily_series: extractCanvasDailySeries(series.value)
    };
  } catch (err) {
    return { canvas_id: canvasId, error: err.message };
  }
}

function rate(numerator, denominator) {
  if (!denominator || denominator <= 0) return "N/A";
  return ((numerator / denominator) * 100).toFixed(2) + "%";
}

function countMessageSteps(details) {
  if (!Array.isArray(details?.steps)) return 0;
  return details.steps.filter((s) => s?.type === "message").length;
}

function extractCanvasDailySeries(series) {
  // Braze's /canvas/data_series returns { data: { name, stats: [...] } } —
  // the per-day rows live under data.stats, not data itself. Some legacy
  // payloads put the array directly at data, so accept either.
  const rows = Array.isArray(series?.data?.stats)
    ? series.data.stats
    : Array.isArray(series?.data) ? series.data : [];
  return rows.map((d) => ({
    date: d.time,
    entries: d.total_stats?.entries ?? d.entries ?? 0,
    conversions: d.total_stats?.conversions ?? d.conversions ?? 0
  }));
}

// ---------------------------------------------------------------------------
// Campaign Performance
// ---------------------------------------------------------------------------

async function pullCampaignPerformance(config, campaignId, days, endingAt) {
  try {
    const [details, series] = await Promise.all([
      safeGet(config, "/campaigns/details", { campaign_id: campaignId }),
      safeGet(config, "/campaigns/data_series", {
        campaign_id: campaignId,
        length: days,
        ending_at: endingAt
      })
    ]);

    const name = details.value?.name ?? campaignId;
    const channels = details.value?.channels ?? [];

    // Every campaign metric comes from data_series. A failed read is not a
    // campaign that sent nothing.
    if (series.error) {
      return {
        campaign_id: campaignId,
        name,
        channels,
        error: `/campaigns/data_series: ${series.error}`,
        metrics: unreadCampaignMetrics(),
        daily_series: []
      };
    }

    const data = series.value?.data ?? [];
    const totals = aggregateTimeSeries(data);

    return {
      campaign_id: campaignId,
      name,
      channels,
      metrics: {
        total_sent: totals.sent,
        total_delivered: totals.delivered,
        total_opens: totals.unique_opens,
        total_clicks: totals.unique_clicks,
        open_rate: totals.delivered > 0
          ? ((totals.unique_opens / totals.delivered) * 100).toFixed(2) + "%"
          : "N/A",
        click_rate: totals.delivered > 0
          ? ((totals.unique_clicks / totals.delivered) * 100).toFixed(2) + "%"
          : "N/A"
      },
      daily_series: data.map((d) => ({
        date: d.time,
        sent: d.sent ?? 0,
        delivered: d.delivered ?? 0,
        unique_opens: d.unique_opens ?? 0,
        unique_clicks: d.unique_clicks ?? 0
      }))
    };
  } catch (err) {
    return { campaign_id: campaignId, error: err.message };
  }
}

// ---------------------------------------------------------------------------
// Segment Performance
// ---------------------------------------------------------------------------

async function pullSegmentPerformance(config, segmentId, days, endingAt) {
  try {
    const [details, series] = await Promise.all([
      safeGet(config, "/segments/details", { segment_id: segmentId }),
      safeGet(config, "/segments/data_series", {
        segment_id: segmentId,
        length: days,
        ending_at: endingAt
      })
    ]);

    const name = details.value?.name ?? segmentId;

    // Sizes were already null-on-failure here, but the row still read as a
    // successful analysis. Mark it so the summary can leave it out.
    if (series.error) {
      return {
        segment_id: segmentId,
        name,
        error: `/segments/data_series: ${series.error}`,
        metrics: { current_size: null, start_size: null, net_growth: null, growth_rate: "N/A" },
        daily_series: []
      };
    }

    const data = series.value?.data ?? [];
    const currentSize = data.length > 0 ? data[data.length - 1].size : null;
    const startSize = data.length > 0 ? data[0].size : null;
    const growth = startSize && currentSize ? currentSize - startSize : null;

    return {
      segment_id: segmentId,
      name,
      metrics: {
        current_size: currentSize,
        start_size: startSize,
        net_growth: growth,
        growth_rate: startSize > 0
          ? ((growth / startSize) * 100).toFixed(2) + "%"
          : "N/A"
      },
      daily_series: data.map((d) => ({
        date: d.time,
        size: d.size
      }))
    };
  } catch (err) {
    return { segment_id: segmentId, error: err.message };
  }
}

// ---------------------------------------------------------------------------
// KPI Data
// ---------------------------------------------------------------------------

async function pullKpiData(config, days, endingAt) {
  const [mau, dau, newUsers, sessions] = await Promise.all([
    safeGet(config, "/kpi/mau/data_series", { length: days, ending_at: endingAt }),
    safeGet(config, "/kpi/dau/data_series", { length: days, ending_at: endingAt }),
    safeGet(config, "/kpi/new_users/data_series", { length: days, ending_at: endingAt }),
    safeGet(config, "/sessions/data_series", { length: days, ending_at: endingAt })
  ]);

  const unread = [
    ["/kpi/mau/data_series", mau],
    ["/kpi/dau/data_series", dau],
    ["/kpi/new_users/data_series", newUsers],
    ["/sessions/data_series", sessions]
  ]
    .filter(([, r]) => r.error)
    .map(([endpoint, r]) => `${endpoint}: ${r.error}`);

  // Reads added after the original four. Each stands alone: a key without
  // the permission gets a skipped finding for that metric and nothing else
  // changes.
  const [uninstalls, purchases] = await Promise.all([
    pullUninstallSeries(config, days, endingAt),
    pullPurchaseMetrics(config, days, endingAt)
  ]);
  const skipped = [...uninstalls.skipped, ...purchases.skipped];
  unread.push(...uninstalls.errors, ...purchases.errors);

  return {
    mau: (mau.value?.data ?? []).map((d) => ({ date: d.time, mau: d.mau })),
    dau: (dau.value?.data ?? []).map((d) => ({ date: d.time, dau: d.dau })),
    new_users: (newUsers.value?.data ?? []).map((d) => ({ date: d.time, new_users: d.new_users })),
    sessions: (sessions.value?.data ?? []).map((d) => ({ date: d.time, sessions: d.sessions })),
    // null, not [], when the read failed or was skipped: unknown is not zero.
    uninstalls: uninstalls.series,
    purchases: purchases.value,
    ...(skipped.length > 0 ? { skipped } : {}),
    // An empty series and an unreadable series look identical downstream.
    ...(unread.length > 0 ? { errors: unread } : {})
  };
}

/** Braze API permission for each endpoint this module added. */
export const PERFORMANCE_PERMISSIONS = Object.freeze({
  "/kpi/uninstalls/data_series": "kpi.uninstalls.data_series",
  "/purchases/product_list": "purchases.product_list",
  "/purchases/quantity_series": "purchases.quantity_series",
  "/sends/data_series": "sends.data_series"
});

// Bound on the product list walk; same default as brazePaginateList.
const PRODUCT_LIST_MAX_PAGES = 10;
// The Braze docs example for /purchases/product_list requests page=1.
const PRODUCT_LIST_FIRST_PAGE = 1;

/** 401 and 403 are the key's permissions, not the workspace's data. */
function authStatusOf(message) {
  const m = String(message ?? "").match(/Braze API (\d{3})/);
  const status = m ? Number(m[1]) : null;
  return status === 401 || status === 403 ? status : null;
}

function skippedFinding(metric, endpoint, status) {
  const permission = PERFORMANCE_PERMISSIONS[endpoint];
  return {
    metric,
    endpoint,
    permission,
    http_status: status,
    reason: `skipped: needs API permission ${permission}`
  };
}

/** Sort a failed read into skipped (a permission gap) or errors (anything else). */
function classifyFailure(metric, endpoint, error, sink) {
  const status = authStatusOf(error);
  if (status) sink.skipped.push(skippedFinding(metric, endpoint, status));
  else sink.errors.push(`${endpoint}: ${error}`);
}

/** Daily app uninstalls. `series` is null when the read failed or was skipped. */
export async function pullUninstallSeries(config, days, endingAt) {
  const endpoint = "/kpi/uninstalls/data_series";
  const out = { series: null, skipped: [], errors: [] };
  const res = await safeGet(config, endpoint, { length: days, ending_at: endingAt });
  if (res.error) {
    classifyFailure("uninstalls", endpoint, res.error, out);
    return out;
  }
  out.series = (res.value?.data ?? []).map((d) => ({ date: d.time, uninstalls: d.uninstalls ?? null }));
  return out;
}

/**
 * App-level purchase volume: the products Braze has seen and the daily
 * purchase count. Revenue for a window already lives in
 * orbit_audit_attributed_revenue (braze-revenue.js), which needs it as a
 * denominator; this is the volume side, so it sits with the other app KPIs.
 */
export async function pullPurchaseMetrics(config, days, endingAt) {
  const out = { value: null, skipped: [], errors: [] };
  const [products, quantity] = await Promise.all([
    pullProductList(config),
    safeGet(config, "/purchases/quantity_series", { length: days, ending_at: endingAt, unit: "day" })
  ]);

  if (products.error) classifyFailure("purchase_products", "/purchases/product_list", products.error, out);
  if (quantity.error) classifyFailure("purchase_quantity", "/purchases/quantity_series", quantity.error, out);

  const quantitySeries = quantity.error
    ? null
    : (quantity.value?.data ?? []).map((d) => ({ date: d.time, purchase_quantity: d.purchase_quantity ?? null }));

  out.value = {
    products: products.error ? null : products.items,
    products_truncated: products.error ? null : products.truncated,
    ...(products.note ? { products_note: products.note } : {}),
    quantity_series: quantitySeries,
    total_quantity: quantitySeries
      ? quantitySeries.reduce((sum, d) => sum + (d.purchase_quantity ?? 0), 0)
      : null
  };
  return out;
}

/**
 * Walk /purchases/product_list. Braze's docs example requests `page=1`, so
 * the walk starts there. It stops on an empty page or on a page that adds no
 * unseen product, and never double counts. A page identical to the one
 * before it means the API ignored the page number, so the list may be cut
 * short: that is reported as truncated with a note, not as complete.
 */
async function pullProductList(config) {
  const seen = new Set();
  let previous = null;
  const lastPage = PRODUCT_LIST_FIRST_PAGE + PRODUCT_LIST_MAX_PAGES;
  for (let page = PRODUCT_LIST_FIRST_PAGE; page < lastPage; page += 1) {
    const res = await safeGet(config, "/purchases/product_list", { page });
    if (res.error) {
      if (seen.size === 0) return { items: null, truncated: null, error: res.error };
      // A failure after a good page leaves a partial list; say so.
      return { items: [...seen], truncated: true, error: null };
    }
    const batch = Array.isArray(res.value?.products) ? res.value.products : [];
    const key = JSON.stringify(batch);
    if (batch.length > 0 && previous !== null && key === previous) {
      return {
        items: [...seen],
        truncated: true,
        error: null,
        note:
          `Page ${page} of /purchases/product_list repeated page ${page - 1} exactly, so Braze may be ignoring ` +
          "the page number. The product list may be incomplete."
      };
    }
    previous = key;
    const before = seen.size;
    for (const p of batch) if (p != null) seen.add(String(p));
    if (batch.length === 0 || seen.size === before) {
      return { items: [...seen], truncated: false, error: null };
    }
  }
  return { items: [...seen], truncated: true, error: null };
}

// ---------------------------------------------------------------------------
// Send-level stats (API campaigns only)
// ---------------------------------------------------------------------------

/**
 * Daily stats for one tracked send of an API campaign. Braze keeps send
 * analytics for 14 days after the send, so an older send reads as empty.
 * An unread send carries `skipped` (permission gap) or `error`, with null
 * metrics, never zeros. unique_recipients stays per day: summing it across
 * days would count a person once per day.
 */
export async function pullSendPerformance(config, { campaignId, sendId, days = 30, endingAt } = {}) {
  const endpoint = "/sends/data_series";
  const base = { campaign_id: campaignId ?? null, send_id: sendId ?? null };
  if (!campaignId || !sendId) {
    return {
      ...base,
      error: "campaign_id and send_id are both required",
      metrics: unreadSendMetrics(),
      daily_series: []
    };
  }

  const res = await safeGet(config, endpoint, {
    campaign_id: campaignId,
    send_id: sendId,
    length: days,
    ending_at: endingAt
  });

  if (res.error) {
    const status = authStatusOf(res.error);
    return {
      ...base,
      ...(status
        ? { skipped: skippedFinding("send_stats", endpoint, status) }
        : { error: `${endpoint}: ${res.error}` }),
      metrics: unreadSendMetrics(),
      daily_series: []
    };
  }

  const rows = Array.isArray(res.value?.data) ? res.value.data : [];
  const totals = { sent: 0, delivered: 0, bounces: 0, conversions: 0, revenue: 0 };
  const channels = new Set();
  const daily = rows.map((d) => {
    const day = { date: d?.time, sent: 0, delivered: 0, bounces: 0 };
    for (const [channel, variants] of Object.entries(d?.messages ?? {})) {
      if (!Array.isArray(variants)) continue;
      channels.add(channel);
      for (const v of variants) {
        day.sent += v?.sent ?? 0;
        day.delivered += v?.delivered ?? 0;
        day.bounces += v?.bounces ?? 0;
      }
    }
    day.unique_recipients = d?.unique_recipients ?? null;
    day.conversions = d?.conversions ?? 0;
    day.revenue = d?.revenue ?? 0;
    totals.sent += day.sent;
    totals.delivered += day.delivered;
    totals.bounces += day.bounces;
    totals.conversions += day.conversions;
    totals.revenue += day.revenue;
    return day;
  });

  return {
    ...base,
    channels: [...channels],
    metrics: {
      ...totals,
      revenue: Math.round(totals.revenue * 100) / 100,
      delivery_rate: rate(totals.delivered, totals.sent)
    },
    daily_series: daily
  };
}

function unreadSendMetrics() {
  return {
    sent: null,
    delivered: null,
    bounces: null,
    conversions: null,
    revenue: null,
    delivery_rate: "N/A"
  };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

// Returns { value, error } rather than collapsing a failure to null. A null
// return was indistinguishable from "the API answered with nothing", so a
// 403 on data_series fell straight through the `?? []` coalescers below and
// came back out as a measured zero. Same shape as braze-revenue.js's safeGet.
async function safeGet(config, endpoint, params) {
  try {
    return { value: await brazeGet({ config, endpoint, params }), error: null };
  } catch (err) {
    return { value: null, error: err?.message ?? String(err) };
  }
}

/** A read we could not make has no metrics — null, never 0. */
function unreadCanvasMetrics() {
  return {
    sent: null,
    delivered: null,
    unique_opens: null,
    open_rate: "N/A",
    unique_clicks: null,
    click_rate: "N/A",
    unsubscribes: null,
    bounces: null,
    hard_bounces: null,
    soft_bounces: null,
    conversions: null,
    conversion_rate: "N/A",
    total_revenue: null
  };
}

function unreadCampaignMetrics() {
  return {
    total_sent: null,
    total_delivered: null,
    total_opens: null,
    total_clicks: null,
    open_rate: "N/A",
    click_rate: "N/A"
  };
}

function aggregateTimeSeries(data) {
  const totals = { sent: 0, delivered: 0, unique_opens: 0, unique_clicks: 0, bounces: 0, unsubscribes: 0 };
  for (const d of data) {
    totals.sent += d.sent ?? 0;
    totals.delivered += d.delivered ?? 0;
    totals.unique_opens += d.unique_opens ?? 0;
    totals.unique_clicks += d.unique_clicks ?? 0;
    totals.bounces += d.bounces ?? 0;
    totals.unsubscribes += d.unsubscribes ?? 0;
  }
  return totals;
}

function extractStepMetrics(summary) {
  // Braze's documented shape is data.step_stats[step_id] with metrics
  // nested under messages.<channel>[]. Older fixtures used data.steps[step_id]
  // with metrics flattened. Support both so the rollup is meaningful for
  // either response, and so legacy callers don't see step_metrics suddenly
  // empty.
  const stepBag = summary?.data?.step_stats ?? summary?.data?.steps;
  if (!stepBag || typeof stepBag !== "object") return [];
  return Object.entries(stepBag).map(([stepId, step]) => {
    const messageMetrics = collectMessageMetrics(step);
    return {
      step_id: stepId,
      name: step?.name ?? stepId,
      channels: messageMetrics.channels,
      sent: messageMetrics.sent,
      delivered: messageMetrics.delivered,
      opens: messageMetrics.unique_opens,
      clicks: messageMetrics.unique_clicks,
      hard_bounces: messageMetrics.hard_bounces,
      soft_bounces: messageMetrics.soft_bounces,
      unsubscribes: messageMetrics.unsubscribes,
      conversions: step?.conversions ?? 0,
      revenue: step?.revenue ?? 0
    };
  });
}

function collectMessageMetrics(step) {
  // Documented Braze shape — step_stats[id].messages = { email: [{...}], push: [{...}] }
  // Legacy/test shape — step_stats[id].sent / step.unique_opens / etc directly.
  const result = {
    channels: [],
    sent: 0,
    delivered: 0,
    unique_opens: 0,
    unique_clicks: 0,
    hard_bounces: 0,
    soft_bounces: 0,
    unsubscribes: 0
  };

  if (step?.messages && typeof step.messages === "object") {
    for (const [channel, variants] of Object.entries(step.messages)) {
      if (!Array.isArray(variants) || variants.length === 0) continue;
      result.channels.push(channel);
      for (const v of variants) {
        result.sent += v.sent ?? 0;
        result.delivered += v.delivered ?? 0;
        result.unique_opens += v.unique_opens ?? 0;
        result.unique_clicks += v.unique_clicks ?? 0;
        // Braze splits hard vs soft on email, just `bounces` on some channels.
        result.hard_bounces += v.bounces ?? 0;
        result.soft_bounces += v.soft_bounces ?? 0;
        result.unsubscribes += v.unsubscribes ?? 0;
      }
    }
    return result;
  }

  // Flat-shape fallback.
  result.sent = step?.sent ?? 0;
  result.delivered = step?.delivered ?? 0;
  result.unique_opens = step?.unique_opens ?? 0;
  result.unique_clicks = step?.unique_clicks ?? 0;
  result.hard_bounces = step?.hard_bounces ?? step?.bounces ?? 0;
  result.soft_bounces = step?.soft_bounces ?? 0;
  result.unsubscribes = step?.unsubscribes ?? 0;
  return result;
}

function aggregateStepMetrics(stepMetrics) {
  const totals = {
    sent: 0,
    delivered: 0,
    unique_opens: 0,
    unique_clicks: 0,
    hard_bounces: 0,
    soft_bounces: 0,
    unsubscribes: 0
  };
  for (const s of stepMetrics) {
    totals.sent += s.sent ?? 0;
    totals.delivered += s.delivered ?? 0;
    totals.unique_opens += s.opens ?? 0;
    totals.unique_clicks += s.clicks ?? 0;
    totals.hard_bounces += s.hard_bounces ?? 0;
    totals.soft_bounces += s.soft_bounces ?? 0;
    totals.unsubscribes += s.unsubscribes ?? 0;
  }
  return totals;
}

function buildPerformanceSummary(canvases, campaigns, segments, kpis) {
  // "Analysed" means we read it. A row carrying an error contributed no
  // numbers, so counting it inflates the denominator behind every total.
  const read = (rows) => rows.filter((r) => !r.error);
  const readCanvases = read(canvases);
  const readCampaigns = read(campaigns);
  const readSegments = read(segments);
  const unreadable =
    (canvases.length - readCanvases.length) +
    (campaigns.length - readCampaigns.length) +
    (segments.length - readSegments.length);

  const totalCanvasSends = readCanvases.reduce((sum, c) => sum + (c.metrics?.sent ?? 0), 0);
  const totalCanvasEntries = readCanvases.reduce((sum, c) => sum + (c.debug?.total_entries ?? 0), 0);
  const totalCampaignSent = readCampaigns.reduce((sum, c) => sum + (c.metrics?.total_sent ?? 0), 0);
  const latestMau = kpis?.mau?.length > 0 ? kpis.mau[kpis.mau.length - 1].mau : null;

  return {
    canvases_analysed: readCanvases.length,
    campaigns_analysed: readCampaigns.length,
    segments_analysed: readSegments.length,
    unreadable,
    total_canvas_sends: totalCanvasSends,
    total_canvas_entries: totalCanvasEntries,
    total_campaign_sends: totalCampaignSent,
    latest_mau: latestMau
  };
}
