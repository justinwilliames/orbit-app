/**
 * Synthetic ESP responses for the reporting suite. Every name, id and number
 * is invented. Doubles as a --import preload, so the real server over stdio
 * talks to this instead of the network.
 */
import fs from "node:fs";

const DAY = 86_400_000;
const iso = (ms) => new Date(ms).toISOString().slice(0, 10);
export const calls = [];
export const state = { handler: null };

function json(body, status = 200, headers = {}) {
  return new Response(typeof body === "string" ? body : JSON.stringify(body), { status, headers });
}

function brazeDays(u) {
  // ending_at is the last second of the last day, sent in UTC by these tests.
  const end = Date.parse(`${u.searchParams.get("ending_at").slice(0, 10)}T00:00:00Z`);
  const n = Number(u.searchParams.get("length"));
  return Array.from({ length: n }, (_, i) => iso(end - (n - 1 - i) * DAY));
}

/** Ordinary weeks near 5% click, with the last week of the fixture at 9%. */
const clicksOn = (date) => (date >= "2026-03-02" ? 36 : 19 + (Math.floor(Date.parse(date) / (7 * DAY)) % 3));

function braze(u) {
  if (u.pathname === "/canvas/data_series") {
    return json({
      message: "success",
      data: {
        name: "Synthetic welcome",
        stats: brazeDays(u).map((time) => ({
          time,
          total_stats: { entries: 450, conversions_by_entry_time: 20, revenue: 100 },
          variant_stats: {
            "variant-a": { name: "A", entries: 220, conversions_by_entry_time: 8, revenue: 40 },
            "variant-b": { name: "B", entries: 230, conversions_by_entry_time: 14, revenue: 60 },
          },
          step_stats: {
            "step-1": {
              name: "Hello <b>there</b>", revenue: 100, conversions_by_entry_time: 20,
              messages: { email: [{ sent: 420, delivered: 400, unique_opens: 160, unique_clicks: clicksOn(time), bounces: 20, unsubscribes: 2, reported_spam: 0 }] },
            },
            "step-2": { name: "Text", revenue: 0, conversions_by_entry_time: 0, messages: { sms: [{ sent: 100, delivered: 96, rejected: 1, delivery_failed: 3, opt_out: 1, clicks: 5 }] } },
            "step-3": { name: "Bare", messages: { email: [{ sent: 10, opens: 4, unique_opens: 3, clicks: 1 }] } },
          },
        })),
      },
    });
  }
  if (u.pathname === "/campaigns/data_series") {
    return json({
      message: "success",
      data: brazeDays(u).map((time) => ({
        time, conversions_by_send_time: 4, revenue: 12.5,
        messages: {
          email: [
            { variation_api_id: "v1", sent: 1000, delivered: 1000, unique_opens: 300, unique_clicks: 50, bounces: 0, unsubscribes: 1, reported_spam: 0 },
            { variation_api_id: "v2", sent: 1000, delivered: 1000, unique_opens: 320, unique_clicks: 80, bounces: 0, unsubscribes: 1, reported_spam: 0 },
          ],
        },
      })),
    });
  }
  return null;
}

const klStats = { recipients: 1000, delivered: 980, bounced_or_failed: 20, opens_unique: 400, clicks_unique: 50, unsubscribe_uniques: 3, spam_complaints: 0, conversion_uniques: 12, conversion_value: 340.5 };

function klaviyo(u, init) {
  if (u.pathname === "/api/accounts") {
    return json({ data: [{ attributes: { timezone: "Europe/London", preferred_currency: "GBP" } }] });
  }
  const a = JSON.parse(init.body ?? "{}")?.data?.attributes ?? {};
  if (u.pathname.endsWith("-values-reports")) {
    const p = u.pathname.includes("flow") ? "flow" : "campaign";
    const row = (id, extra = {}) => ({ groupings: { [`${p}_id`]: "PROG1", [`${p}_message_id`]: id, send_channel: "email", ...extra }, statistics: klStats });
    return u.searchParams.get("page_cursor")
      ? json({ data: { attributes: { results: [row("MSG2", { variation: "x", variation_name: "X" }), row("MSG2", { variation: "y", variation_name: "Y" })] } }, links: { next: null } })
      : json({ data: { attributes: { results: [row("MSG1")] } }, links: { next: `https://a.klaviyo.com${u.pathname}?page_cursor=abc` } });
  }
  if (u.pathname === "/api/flow-series-reports") {
    const s = Date.parse(a.timeframe.start);
    const n = Math.round((Date.parse(a.timeframe.end) - s) / DAY);
    const dates = Array.from({ length: n }, (_, i) => `${iso(s + i * DAY)}T00:00:00+00:00`);
    return json({ data: { attributes: { date_times: dates, results: [{ groupings: { flow_message_id: "MSG1", send_channel: "email" }, statistics: Object.fromEntries(Object.entries(klStats).map(([k, v]) => [k, dates.map(() => v)])) }] } }, links: {} });
  }
  return null;
}

function customerio(u) {
  if (u.pathname === "/v1/campaigns/7/actions") {
    return u.searchParams.get("start")
      ? json({ actions: [{ id: 12, type: "twilio", name: "Text" }, { id: 13, type: "webhook", name: "Hook" }], next: "" })
      : json({ actions: [{ id: 11, type: "email", name: "Mail" }], next: "p2" });
  }
  if (u.pathname.startsWith("/v1/campaigns/7/actions/")) {
    const n = Math.round((Number(u.searchParams.get("end")) + 1 - Number(u.searchParams.get("start"))) / 86_400);
    const f = (v) => Array(n).fill(v);
    return json({ metric: { series: { sent: f(100), delivered: f(95), bounced: f(5), opened: f(40), clicked: f(6), unsubscribed: f(1), spammed: f(0), converted: f(2) } } });
  }
  if (u.pathname === "/v1/newsletters/9/contents") return json({ contents: [{ id: 1, type: "email", name: "A" }, { id: 2, type: "email", name: "B" }] });
  if (u.pathname.startsWith("/v1/newsletters/9/contents/")) {
    const n = Number(u.searchParams.get("steps"));
    return json({ metric: { series: { sent: Array(n).fill(10), delivered: Array(n).fill(9) } } });
  }
  return null;
}

const mcReport = (id, extra = {}) => ({
  id, campaign_title: `Synthetic ${id}`, send_time: "2026-02-10T09:00:00+00:00", emails_sent: 5000, unsubscribed: 12, abuse_reports: 1,
  bounces: { hard_bounces: 20, soft_bounces: 30, syntax_errors: 0 }, opens: { unique_opens: 2000 }, clicks: { unique_clicks: 300, unique_subscriber_clicks: 250 }, ...extra,
});

function mailchimp(u) {
  if (u.pathname === "/3.0/reports") {
    const all = Array.from({ length: 250 }, (_, i) => mcReport(`c${i}`));
    const off = Number(u.searchParams.get("offset"));
    return json({ reports: all.slice(off, off + Number(u.searchParams.get("count"))), total_items: 250 });
  }
  if (u.pathname === "/3.0/reports/c1") {
    return json(mcReport("c1", { ecommerce: { total_orders: 9, total_revenue: 450, currency_code: "EUR" }, ab_split: { a: { unique_opens: 900, recipient_clicks: 100 }, b: { unique_opens: 1100, recipient_clicks: 150 } } }));
  }
  return null;
}

function iterable(u) {
  if (u.pathname === "/api/campaigns") {
    const page = Number(u.searchParams.get("page"));
    return json(page === 1
      ? { campaigns: [{ id: 501, name: "Mail, one", messageMedium: "Email", workflowId: 77 }], nextPageUrl: "/api/campaigns?page=2" }
      : { campaigns: [{ id: 502, name: "Mail two", messageMedium: "Email", workflowId: 77 }] });
  }
  if (u.pathname === "/api/campaigns/metrics") return json('id,Total Email Sends,Total Emails Delivered,Unique Email Opens,Mystery Column\r\n501,"1,000",990,400,7\r\n502,,0,0,1\r\n');
  if (u.pathname === "/api/experiments/33/totals") return json({ id: 33, status: "running", variants: [{ id: 1, name: "Control", isControl: true, isWinner: false, metrics: { totalEmailSends: 800 } }, { id: 2, name: "B", isControl: false, isWinner: false, metrics: { totalEmailSends: 810 } }] });
  return null;
}

function sfmc(u) {
  if (u.pathname === "/v2/token") return json({ access_token: "synthetic", rest_instance_url: "https://synthetic.rest.marketingcloudapis.com/", expires_in: 1000 });
  if (u.pathname === "/interaction/v1/interactions") return json({ items: [{ id: "journey-1", name: "Synthetic journey", stats: { cumulativePopulation: 500, metGoal: 40 } }] });
  return null;
}

export function respond(url, init = {}) {
  const u = new URL(url);
  const method = init.method ?? "GET";
  calls.push({ method, url: u.href });
  if (process.env.ORBIT_REPORT_CALL_LOG) fs.appendFileSync(process.env.ORBIT_REPORT_CALL_LOG, `${method} ${u.host}${u.pathname}\n`);
  const custom = state.handler?.(u, init, json);
  if (custom) return custom;
  const h = u.host;
  return (
    (h === "rest.iad-01.braze.com" && braze(u)) || (h === "a.klaviyo.com" && klaviyo(u, init)) ||
    (h === "api.customer.io" && customerio(u)) || (h === "us1.api.mailchimp.com" && mailchimp(u)) ||
    (h === "api.iterable.com" && iterable(u)) || (h.endsWith(".marketingcloudapis.com") && sfmc(u)) ||
    json({ message: "no such synthetic route" }, 404)
  );
}

export const ENV = {
  ORBIT_BRAZE_API_KEY: "synthetic", ORBIT_BRAZE_REST_ENDPOINT: "https://rest.iad-01.braze.com",
  ORBIT_KLAVIYO_API_KEY: "synthetic", ORBIT_CUSTOMERIO_APP_API_KEY: "synthetic",
  ORBIT_MAILCHIMP_API_KEY: "synthetic-us1", ORBIT_ITERABLE_API_KEY: "synthetic",
  ORBIT_SFMC_CLIENT_ID: "synthetic", ORBIT_SFMC_CLIENT_SECRET: "synthetic", ORBIT_SFMC_SUBDOMAIN: "synthetic",
};
export const CONFIG = {
  brazeApiKey: "synthetic", brazeRestEndpoint: "https://rest.iad-01.braze.com", klaviyoApiKey: "synthetic",
  customerioAppApiKey: "synthetic", customerioRegion: "us", mailchimpApiKey: "synthetic-us1",
  iterableApiKey: "synthetic", iterableEndpoint: "https://api.iterable.com",
  sfmcClientId: "synthetic", sfmcClientSecret: "synthetic", sfmcSubdomain: "synthetic",
};

if (process.env.ORBIT_REPORT_MOCK === "1") globalThis.fetch = async (url, init) => respond(String(url), init);
