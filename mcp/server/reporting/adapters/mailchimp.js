/** Mailchimp Reports: lifetime totals per campaign, selected by send time. */
import { mailchimpRequest } from "../../esp/mailchimp-api.js";
import { addDays, dateIn, num, strictSum, zonedMidnight } from "../model.js";

const PAGE = 200;
const MAX_PAGES = 25;

function reportRow(r, timezone) {
  const bounce = strictSum([num(r.bounces?.hard_bounces), num(r.bounces?.soft_bounces), num(r.bounces?.syntax_errors)]);
  const send = num(r.emails_sent);
  return {
    scope: "step", channel: "email", bucket: 0, sent_on: r.send_time ? dateIn(timezone, new Date(r.send_time)) : null,
    step: { id: String(r.id), name: r.campaign_title || r.subject_line || null },
    currency: r.ecommerce?.currency_code || null,
    values: {
      send, bounce,
      delivered: send === undefined || bounce === undefined ? undefined : send - bounce,
      unique_open: num(r.opens?.unique_opens), unique_click: num(r.clicks?.unique_subscriber_clicks),
      unsubscribe: num(r.unsubscribed), complaint: num(r.abuse_reports),
      conversion: num(r.ecommerce?.total_orders), revenue: num(r.ecommerce?.total_revenue),
    },
  };
}

export async function pull({ config, program, start, end, timezone, buckets }) {
  const requests = [];
  const warnings = ["Totals are lifetime to the time of the pull. The window selects campaigns by send time."];
  const reports = [];
  let truncated = false;
  if (program.id && program.id !== "all") {
    const endpoint = `/reports/${encodeURIComponent(program.id)}`;
    reports.push(await mailchimpRequest({ config, method: "GET", endpoint }));
    requests.push(`GET ${endpoint}`);
  } else {
    for (let i = 0; ; i += 1) {
      const res = await mailchimpRequest({
        config, method: "GET", endpoint: "/reports",
        params: {
          count: PAGE, offset: i * PAGE,
          since_send_time: zonedMidnight(start, timezone).toISOString(),
          before_send_time: zonedMidnight(addDays(end, 1), timezone).toISOString(),
        },
      });
      const got = Array.isArray(res?.reports) ? res.reports : [];
      reports.push(...got);
      requests.push(`GET /reports offset=${i * PAGE}`);
      const total = num(res?.total_items);
      if (got.length === 0 || (total !== undefined ? reports.length >= total : got.length < PAGE)) break;
      if (i + 1 >= MAX_PAGES) { truncated = true; break; }
    }
  }
  const raw = [];
  for (const r of reports) {
    const row = reportRow(r, timezone);
    const { sent_on: sentOn } = row;
    if (program.id === "all") {
      row.bucket = buckets.findIndex((b) => sentOn && sentOn >= b.start && sentOn <= b.end);
      if (row.bucket < 0) continue;
    } else if (!sentOn || sentOn < start || sentOn > end) {
      warnings.push(`This campaign was sent ${sentOn ?? "at an unknown time"}, outside the period. Its lifetime totals are shown.`);
    }
    raw.push(row);
    for (const arm of ["a", "b"]) {
      const s = r.ab_split?.[arm];
      if (!s) continue;
      raw.push({
        scope: "variant", step: row.step, variant: { id: arm, name: arm.toUpperCase(), is_control: null }, channel: "email", bucket: row.bucket,
        values: {
          bounce: num(s.bounces), unique_open: num(s.unique_opens), unique_click: num(s.recipient_clicks),
          unsubscribe: num(s.unsubs), complaint: num(s.abuse_reports),
        },
      });
    }
  }
  return { raw, requests, warnings, truncated, name: null, currency: null, timezone };
}
