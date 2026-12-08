/**
 * Braze performance metrics suite: the app-level reads added to
 * orbit_braze_performance alongside DAU/MAU/new users/sessions.
 *
 *   1. Uninstalls (GET /kpi/uninstalls/data_series)
 *   2. Purchases: product list (GET /purchases/product_list) and the daily
 *      purchase count (GET /purchases/quantity_series)
 *   3. Send-level stats for API campaigns (GET /sends/data_series), behind an
 *      optional `sends` argument the tool schema does not carry yet.
 *
 * The rule each addition is held to: a 401/403 becomes a "skipped: needs API
 * permission <name>" finding for that metric only. It never throws, never
 * erases the metrics that did read, and never turns into a measured zero.
 *
 * Imports the module directly (same pattern as 13-braze-performance) so the
 * test does not depend on the MCP server bootstrapping cleanly.
 */

import { test, describe, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import {
  pullBrazePerformance,
  pullSendPerformance,
  pullUninstallSeries,
  pullPurchaseMetrics,
  PERFORMANCE_PERMISSIONS
} from "../../server/braze-performance.js";

const FORBIDDEN = { status: 403, body: { message: "Forbidden: insufficient permissions" } };
const UNAUTHORISED = { status: 401, body: { message: "Invalid API key" } };

const SERIES = {
  "/kpi/mau/data_series": { data: [{ time: "2026-10-18", mau: 900 }, { time: "2026-10-19", mau: 910 }] },
  "/kpi/dau/data_series": { data: [{ time: "2026-10-19", dau: 120 }] },
  "/kpi/new_users/data_series": { data: [{ time: "2026-10-19", new_users: 14 }] },
  "/sessions/data_series": { data: [{ time: "2026-10-19", sessions: 300 }] },
  "/kpi/uninstalls/data_series": {
    message: "success",
    data: [{ time: "2026-10-18", uninstalls: 3 }, { time: "2026-10-19", uninstalls: 5 }]
  },
  "/purchases/product_list": { message: "success", products: ["annual_plan", "monthly_plan"] },
  "/purchases/quantity_series": {
    message: "success",
    data: [{ time: "2026-10-18", purchase_quantity: 7 }, { time: "2026-10-19", purchase_quantity: 4 }]
  }
};

const SEND_SERIES = {
  message: "success",
  data: [
    {
      time: "2026-10-18",
      messages: {
        email: [{ variation_name: "A", sent: 100, delivered: 96, bounces: 4 }],
        ios_push: [{ variation_name: "A", sent: 50, delivered: 49, bounces: 1 }]
      },
      unique_recipients: 140,
      conversions: 6,
      revenue: 12.5
    },
    {
      time: "2026-10-19",
      messages: { email: [{ variation_name: "A", sent: 10, delivered: 10, bounces: 0 }] },
      unique_recipients: 10,
      conversions: 1,
      revenue: 0.25
    }
  ]
};

let mock = null;
let config = null;

function installSeries() {
  mock.resetResponses();
  for (const [path, body] of Object.entries(SERIES)) mock.setResponse("GET", path, body);
  mock.setResponse("GET", "/sends/data_series", SEND_SERIES);
}

describe("Braze performance metrics: uninstalls and purchases", () => {
  before(async () => {
    mock = await startMockApiServer();
    config = {
      brazeApiKey: mock.env.ORBIT_BRAZE_API_KEY,
      brazeRestEndpoint: mock.env.ORBIT_BRAZE_REST_ENDPOINT
    };
  });

  after(async () => {
    if (mock) await mock.close();
  });

  beforeEach(() => {
    installSeries();
    mock.clearRequests();
  });

  test("KPI block carries uninstalls and purchases next to the existing series", async () => {
    const result = await pullBrazePerformance({ config, includeKpis: true, days: 30 });

    assert.equal(result.status, "ok");
    const kpis = result.kpis;
    // Existing series unchanged.
    assert.equal(kpis.mau.length, 2);
    assert.equal(kpis.dau[0].dau, 120);
    assert.equal(result.summary.latest_mau, 910);

    assert.deepEqual(kpis.uninstalls, [
      { date: "2026-10-18", uninstalls: 3 },
      { date: "2026-10-19", uninstalls: 5 }
    ]);
    assert.deepEqual(kpis.purchases.products, ["annual_plan", "monthly_plan"]);
    // The mock serves the same products for every page number, which reads
    // as Braze ignoring `page`; the walk flags that rather than claiming a
    // complete list. The empty-page case is covered further down.
    assert.equal(kpis.purchases.products_truncated, true);
    assert.deepEqual(kpis.purchases.quantity_series, [
      { date: "2026-10-18", purchase_quantity: 7 },
      { date: "2026-10-19", purchase_quantity: 4 }
    ]);
    assert.equal(kpis.purchases.total_quantity, 11);
    assert.equal(kpis.skipped, undefined, "A clean read carries no skipped findings");
    assert.equal(kpis.errors, undefined);
  });

  test("the new reads pass the window through to Braze", async () => {
    await pullBrazePerformance({ config, includeKpis: true, days: 14 });
    const reqs = mock.getRequests();
    const uninstall = reqs.find((r) => r.path === "/kpi/uninstalls/data_series");
    const quantity = reqs.find((r) => r.path === "/purchases/quantity_series");
    assert.equal(uninstall.query.length, "14");
    assert.ok(uninstall.query.ending_at, "ending_at is pinned for a stable window");
    assert.equal(quantity.query.length, "14");
    assert.equal(quantity.query.unit, "day");
  });

  test("a 403 on uninstalls is a skipped finding, and nothing else is lost", async () => {
    mock.setResponse("GET", "/kpi/uninstalls/data_series", FORBIDDEN);
    const result = await pullBrazePerformance({ config, includeKpis: true, days: 30 });
    const kpis = result.kpis;

    assert.equal(kpis.uninstalls, null, "Unknown is null, not an empty series");
    assert.equal(kpis.skipped.length, 1);
    assert.deepEqual(kpis.skipped[0], {
      metric: "uninstalls",
      endpoint: "/kpi/uninstalls/data_series",
      permission: "kpi.uninstalls.data_series",
      http_status: 403,
      reason: "skipped: needs API permission kpi.uninstalls.data_series"
    });
    assert.equal(kpis.errors, undefined, "A permission gap is a skip, not an error");
    assert.equal(kpis.purchases.total_quantity, 11);
    assert.equal(kpis.mau.length, 2);
  });

  test("each purchases read degrades on its own", async () => {
    mock.setResponse("GET", "/purchases/product_list", UNAUTHORISED);
    const result = await pullBrazePerformance({ config, includeKpis: true, days: 30 });
    const p = result.kpis.purchases;

    assert.equal(p.products, null);
    assert.equal(p.products_truncated, null);
    assert.equal(p.total_quantity, 11, "quantity still reads when product_list is denied");
    assert.equal(result.kpis.skipped.length, 1);
    assert.equal(result.kpis.skipped[0].permission, "purchases.product_list");
    assert.equal(result.kpis.skipped[0].http_status, 401);
    assert.deepEqual(result.kpis.uninstalls.length, 2);
  });

  test("a key without any of the new permissions reports three skips and still returns", async () => {
    mock.setResponse("GET", "/kpi/uninstalls/data_series", FORBIDDEN);
    mock.setResponse("GET", "/purchases/product_list", FORBIDDEN);
    mock.setResponse("GET", "/purchases/quantity_series", FORBIDDEN);
    const result = await pullBrazePerformance({ config, includeKpis: true, days: 30 });

    assert.equal(result.status, "ok", "Optional app metrics do not demote the report");
    const perms = result.kpis.skipped.map((s) => s.permission).sort();
    assert.deepEqual(perms, ["kpi.uninstalls.data_series", "purchases.product_list", "purchases.quantity_series"]);
    assert.equal(result.kpis.purchases.quantity_series, null);
    assert.equal(result.kpis.purchases.total_quantity, null, "Never a measured zero");
    for (const s of result.kpis.skipped) assert.doesNotMatch(s.reason, /—/, "No em dashes in user strings");
  });

  test("a non-permission failure goes to errors, not skipped", async () => {
    mock.setResponse("GET", "/purchases/quantity_series", { status: 400, body: { message: "length must be 1-100" } });
    const result = await pullBrazePerformance({ config, includeKpis: true, days: 30 });
    assert.equal(result.kpis.skipped, undefined);
    assert.ok(result.kpis.errors.some((e) => /\/purchases\/quantity_series/.test(e) && /400/.test(e)));
    assert.equal(result.kpis.purchases.quantity_series, null);
  });

  test("include_kpis false makes none of the new calls", async () => {
    const result = await pullBrazePerformance({ config, includeKpis: false, days: 30 });
    assert.equal(result.kpis, null);
    const paths = mock.getRequests().map((r) => r.path);
    for (const p of ["/kpi/uninstalls/data_series", "/purchases/product_list", "/purchases/quantity_series"]) {
      assert.ok(!paths.includes(p), `${p} should not be called`);
    }
  });

  test("product list walk starts at the documented page 1 and flags a repeated page", async () => {
    // The mock returns the same page for every page number: Braze ignoring
    // the page param looks exactly like this. It must not loop or double
    // count, and it must not claim the list is complete.
    const { value } = await pullPurchaseMetrics(config, 30, new Date().toISOString());
    assert.deepEqual(value.products, ["annual_plan", "monthly_plan"]);
    assert.equal(value.products_truncated, true);
    assert.match(value.products_note, /repeated page 1 exactly/);
    assert.doesNotMatch(value.products_note, /\u2014/, "No em dashes in user strings");
    const pages = mock.getRequests().filter((r) => r.path === "/purchases/product_list");
    assert.equal(pages[0].query.page, "1", "first page is the documented page=1");
    assert.ok(pages.length <= 2, `walked ${pages.length} pages for one page of data`);
  });

  test("an empty second page ends the product list as complete", async () => {
    mock.setResponse("GET", "/purchases/product_list", { message: "success", products: [] });
    const { value } = await pullPurchaseMetrics(config, 30, new Date().toISOString());
    assert.deepEqual(value.products, []);
    assert.equal(value.products_truncated, false);
    assert.equal("products_note" in value, false);
  });

  test("pullUninstallSeries is usable on its own", async () => {
    const out = await pullUninstallSeries(config, 7, new Date().toISOString());
    assert.equal(out.series.length, 2);
    assert.deepEqual(out.skipped, []);
    assert.deepEqual(out.errors, []);
  });
});

describe("Braze performance metrics: send-level stats", () => {
  let sMock = null;
  let sConfig = null;

  before(async () => {
    sMock = await startMockApiServer();
    sConfig = {
      brazeApiKey: sMock.env.ORBIT_BRAZE_API_KEY,
      brazeRestEndpoint: sMock.env.ORBIT_BRAZE_REST_ENDPOINT
    };
  });

  after(async () => {
    if (sMock) await sMock.close();
  });

  beforeEach(() => {
    sMock.resetResponses();
    sMock.setResponse("GET", "/sends/data_series", SEND_SERIES);
    sMock.clearRequests();
  });

  test("rolls channel variants up into send totals", async () => {
    const row = await pullSendPerformance(sConfig, {
      campaignId: "campaign-001",
      sendId: "send-abc",
      days: 14,
      endingAt: "2026-10-20T00:00:00Z"
    });

    assert.equal(row.error, undefined);
    assert.equal(row.campaign_id, "campaign-001");
    assert.equal(row.send_id, "send-abc");
    assert.deepEqual(row.channels.sort(), ["email", "ios_push"]);
    assert.equal(row.metrics.sent, 160);
    assert.equal(row.metrics.delivered, 155);
    assert.equal(row.metrics.bounces, 5);
    assert.equal(row.metrics.conversions, 7);
    assert.equal(row.metrics.revenue, 12.75);
    assert.equal(row.metrics.delivery_rate, ((155 / 160) * 100).toFixed(2) + "%");
    assert.equal(row.daily_series.length, 2);
    assert.equal(row.daily_series[0].unique_recipients, 140);

    const req = sMock.getRequests().find((r) => r.path === "/sends/data_series");
    assert.equal(req.query.campaign_id, "campaign-001");
    assert.equal(req.query.send_id, "send-abc");
    assert.equal(req.query.length, "14");
  });

  test("a 403 is a skipped finding with null metrics", async () => {
    sMock.setResponse("GET", "/sends/data_series", FORBIDDEN);
    const row = await pullSendPerformance(sConfig, { campaignId: "c", sendId: "s", days: 14 });
    assert.equal(row.error, undefined);
    assert.equal(row.skipped.permission, "sends.data_series");
    assert.equal(row.skipped.reason, "skipped: needs API permission sends.data_series");
    assert.equal(row.metrics.sent, null);
    assert.equal(row.metrics.revenue, null);
  });

  test("a missing send id is an error and makes no call", async () => {
    const row = await pullSendPerformance(sConfig, { campaignId: "c" });
    assert.match(row.error, /send_id/);
    assert.equal(sMock.getRequests().length, 0);
  });

  test("pullBrazePerformance only reports sends when pairs are passed", async () => {
    const without = await pullBrazePerformance({ config: sConfig, includeKpis: false, days: 14 });
    assert.equal("sends" in without, false, "Existing callers see no new key");

    const withSends = await pullBrazePerformance({
      config: sConfig,
      includeKpis: false,
      days: 14,
      sends: [{ campaign_id: "campaign-001", send_id: "send-abc" }]
    });
    assert.equal(withSends.sends.length, 1);
    assert.equal(withSends.sends[0].metrics.sent, 160);
  });

  test("an unread send makes the top-level status partial, not ok", async () => {
    sMock.setResponse("GET", "/sends/data_series", { status: 400, body: { message: "send_id not found" } });
    const result = await pullBrazePerformance({
      config: sConfig,
      includeKpis: false,
      days: 14,
      sends: [{ campaign_id: "campaign-001", send_id: "send-missing" }]
    });
    assert.ok(result.sends[0].error, "the row carries its error");
    assert.equal(result.status, "partial");
    assert.match(result.sends_message, /1 of 1 sends could not be read/);
    assert.doesNotMatch(result.sends_message, /\u2014/, "No em dashes in user strings");
  });

  test("a permission-skipped send also makes the status partial", async () => {
    sMock.setResponse("GET", "/sends/data_series", FORBIDDEN);
    const result = await pullBrazePerformance({
      config: sConfig,
      includeKpis: false,
      days: 14,
      sends: [{ campaign_id: "campaign-001", send_id: "send-abc" }]
    });
    assert.ok(result.sends[0].skipped);
    assert.equal(result.status, "partial");
  });

  test("every new endpoint has a named permission", () => {
    assert.deepEqual(PERFORMANCE_PERMISSIONS, {
      "/kpi/uninstalls/data_series": "kpi.uninstalls.data_series",
      "/purchases/product_list": "purchases.product_list",
      "/purchases/quantity_series": "purchases.quantity_series",
      "/sends/data_series": "sends.data_series"
    });
  });
});
