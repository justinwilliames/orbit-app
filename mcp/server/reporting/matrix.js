/**
 * What each ESP's reporting API publishes, per program type and metric.
 * support: full | partial | unavailable. verified: the field was read in the
 * vendor's public documentation on CHECKED_ON. Anything else is unverified
 * and every cell built from it says so.
 */

export const CHECKED_ON = "2026-12-02";

export const METRICS = Object.freeze([
  "send", "delivered", "bounce", "unique_open", "unique_click",
  "unsubscribe", "complaint", "conversion", "revenue", "entries",
]);

const full = (field, definition) => ({ support: "full", verified: true, field, definition });
const partial = (field, definition, verified = true) => ({ support: "partial", verified, field, definition });
const none = (definition = "Not published by this API.") => ({
  support: "unavailable", verified: true, field: null, definition,
});
const noneUnverified = (definition) => ({ ...none(definition), verified: false });

const DAILY_UNIQUE = "Daily unique counts are added across days, so one person can count more than once.";

const klaviyo = () => ({
  send: full("recipients", "Recipients, including bounced."),
  delivered: full("delivered", "Messages received."),
  bounce: partial("bounced_or_failed", "Bounced email and push plus failed SMS."),
  unique_open: full("opens_unique", "Unique opens. Daily series are added, which can count a person twice."),
  unique_click: full("clicks_unique", "Unique clicks. Daily series are added, which can count a person twice."),
  unsubscribe: full("unsubscribe_uniques", "Unique unsubscribes."),
  complaint: full("spam_complaints", "Email spam complaints."),
  conversion: full("conversion_uniques", "Unique people with the chosen conversion metric, Klaviyo attribution."),
  revenue: full("conversion_value", "Value of the chosen conversion metric, Klaviyo attribution."),
  entries: none("Klaviyo's message reports have no flow entry count."),
});

const iterable = (where) => Object.fromEntries(
  METRICS.map((m) => [
    m,
    m === "entries"
      ? noneUnverified("No journey entry count in this read.")
      : partial(`${where} (name not documented)`, `Matched by name in ${where}; names are not published.`, false),
  ])
);

export const MATRIX = Object.freeze({
  braze: {
    campaign: {
      doc_url: "https://www.braze.com/docs/api/endpoints/export/campaigns/get_campaign_analytics/",
      endpoint: "GET /campaigns/data_series",
      basis: "event_window",
      overall: "full",
      doc_verified: "yes",
      metrics: {
        send: full("messages.<channel>[].sent", "Sends per variation."),
        delivered: partial("messages.<channel>[].delivered", "Email, SMS and WhatsApp only."),
        bounce: partial("bounces | delivery_failed + rejected | failed", "Email and push bounces; SMS failed plus rejected; WhatsApp failed."),
        unique_open: partial("unique_opens", `Email only. ${DAILY_UNIQUE}`),
        unique_click: partial("unique_clicks", `Email and Content Cards only. ${DAILY_UNIQUE}`),
        unsubscribe: partial("unsubscribes | opt_out", "Email unsubscribes; SMS opt-outs."),
        complaint: partial("reported_spam", "Email only."),
        conversion: partial("conversions_by_send_time", "First conversion event, dated to the send. Campaign level, not per variation."),
        revenue: partial("revenue", "USD. Campaign level, not per variation."),
        entries: none("Campaigns have no entry count."),
      },
      notes: ["The time zone of a reported day is not documented.", "Counts may not match the Braze dashboard, per Braze."],
    },
    canvas: {
      doc_url: "https://www.braze.com/docs/api/endpoints/export/canvas/get_canvas_analytics/",
      endpoint: "GET /canvas/data_series",
      basis: "event_window",
      overall: "partial",
      doc_verified: "partly",
      metrics: {
        send: full("step_stats.<id>.messages.<channel>[].sent", "Sends per step."),
        delivered: partial("delivered", "Documented for SMS steps; read for email when present.", false),
        bounce: partial("bounces | delivery_failed + rejected", "Documented for SMS steps; read for email when present.", false),
        unique_open: partial("unique_opens", `Email only. ${DAILY_UNIQUE}`),
        unique_click: partial("unique_clicks", `Not documented at step level; read when present. ${DAILY_UNIQUE}`, false),
        unsubscribe: partial("unsubscribes | opt_out", "SMS opt-out documented; email read when present.", false),
        complaint: partial("reported_spam", "Not documented at step level; read when present.", false),
        conversion: full("conversions_by_entry_time", "First conversion event, dated to Canvas entry."),
        revenue: full("revenue", "USD."),
        entries: partial("entries", "Canvas and variant level only."),
      },
      notes: ["Step order is not in this response.", "Variants have entries, conversions and revenue only.", "The time zone of a reported day is not documented."],
    },
  },
  klaviyo: {
    flow: {
      doc_url: "https://developers.klaviyo.com/en/reference/reporting_api_overview",
      endpoint: "POST /api/flow-values-reports, POST /api/flow-series-reports",
      basis: "event_window", overall: "full", doc_verified: "yes", metrics: klaviyo(),
      notes: ["Custom timeframes use the account time zone whatever offset is sent.", "Both POSTs are report queries; they change nothing.", "Which date Klaviyo assigns an engagement to was not confirmed."],
    },
    campaign: {
      doc_url: "https://developers.klaviyo.com/en/reference/reporting_api_overview",
      endpoint: "POST /api/campaign-values-reports",
      basis: "event_window", overall: "full", doc_verified: "yes", metrics: klaviyo(),
      notes: ["No campaign series report exists, so one campaign has no history here.", "Custom timeframes use the account time zone."],
    },
  },
  customerio: {
    campaign: {
      doc_url: "https://docs.customer.io/integrations/api/app/tag/campaigns/campaignActionMetrics/",
      endpoint: "GET /v1/campaigns/{id}/actions, GET /v1/campaigns/{id}/actions/{action_id}/metrics?version=2",
      basis: "event_window", overall: "partial", doc_verified: "yes",
      metrics: {
        send: full("sent", "Sent messages."),
        delivered: full("delivered", "Delivered messages."),
        bounce: full("bounced", "Bounced messages."),
        unique_open: full("opened", "Messages opened, once per message. Includes machine opens."),
        unique_click: full("clicked", "Messages clicked, once per message. Includes machine clicks."),
        unsubscribe: full("unsubscribed", "Unsubscribes attributed to the message."),
        complaint: full("spammed", "Spam complaints."),
        conversion: full("converted", "Messages with a conversion."),
        revenue: none(), entries: none("Not in the message metrics read."),
      },
      notes: ["A/B arms inside a campaign are not marked in the documented action fields."],
    },
    newsletter: {
      doc_url: "https://docs.customer.io/integrations/api/app/tag/newsletter-variants/",
      endpoint: "GET /v1/newsletters/{id}/contents, GET /v1/newsletters/{id}/contents/{content_id}/metrics",
      basis: "event_window", overall: "partial", doc_verified: "partly",
      metrics: {
        send: full("sent", "Sent messages."), delivered: full("delivered", "Delivered messages."),
        bounce: full("bounced", "Bounced messages."),
        unique_open: full("opened", "Messages opened, once per message."),
        unique_click: full("clicked", "Messages clicked, once per message."),
        unsubscribe: full("unsubscribed", "Unsubscribes attributed to the message."),
        complaint: full("spammed", "Spam complaints."),
        conversion: full("converted", "Messages with a conversion."),
        revenue: none(), entries: none("One-time sends have no entry count."),
      },
      notes: ["Version 1 metrics: Eastern time, last 45 days only. Day alignment is unverified.", "A content can be an A/B arm or a translation; check before comparing."],
    },
  },
  mailchimp: {
    campaign: {
      doc_url: "https://mailchimp.com/developer/marketing/api/reports/",
      endpoint: "GET /reports, GET /reports/{campaign_id}",
      basis: "lifetime", overall: "partial", doc_verified: "yes",
      metrics: {
        send: full("emails_sent", "Emails sent."),
        delivered: partial("emails_sent - bounces", "Derived: sent minus hard, soft and syntax bounces."),
        bounce: full("bounces.hard_bounces + soft_bounces + syntax_errors", "All bounces."),
        unique_open: full("opens.unique_opens", "Unique opens, proxies included."),
        unique_click: full("clicks.unique_subscriber_clicks", "Subscribers who clicked."),
        unsubscribe: full("unsubscribed", "Unsubscribed members."),
        complaint: full("abuse_reports", "Abuse reports."),
        conversion: partial("ecommerce.total_orders", "Orders, not unique buyers. Connected stores only."),
        revenue: partial("ecommerce.total_revenue", "Order totals minus shipping and tax. Connected stores only."),
        entries: none("Campaigns have no entry count."),
      },
      notes: ["Totals since send; the window selects campaigns by send time.", "A/B arms have no send count, so no arm rate.", "Customer Journeys are not in the Reports API."],
    },
  },
  iterable: {
    campaign: {
      doc_url: "https://api.iterable.com/api/docs", endpoint: "GET /api/campaigns/metrics",
      basis: "event_window", overall: "partial", doc_verified: "no", metrics: iterable("the CSV header"),
      notes: ["CSV headers are not documented.", "The time zone of the window is not documented; UTC instants are sent."],
    },
    workflow: {
      doc_url: "https://api.iterable.com/api/docs", endpoint: "GET /api/campaigns, GET /api/campaigns/metrics",
      basis: "event_window", overall: "partial", doc_verified: "no", metrics: iterable("the CSV header"),
      notes: ["Steps are campaigns whose workflowId matches.", "CSV headers are not documented."],
    },
    experiment: {
      doc_url: "https://api.iterable.com/api/docs", endpoint: "GET /api/experiments/{id}/totals",
      basis: "lifetime", overall: "partial", doc_verified: "no", metrics: iterable("the metrics object"),
      notes: ["Metric keys are not documented.", "Journey experiments are not supported by Iterable here."],
    },
  },
  sfmc: {
    journey: {
      doc_url: "https://developer.salesforce.com/docs/marketing/marketing-cloud/references/mc_rest_interaction/getInteractionCollection.html",
      endpoint: "GET /interaction/v1/interactions?extras=stats",
      basis: "lifetime", overall: "partial", doc_verified: "no",
      metrics: {
        ...Object.fromEntries(METRICS.map((m) => [m, noneUnverified("Not in this REST read; send tracking is a SOAP read.")])),
        conversion: partial("stats.metGoal", "Contacts that met the journey goal.", false),
        entries: partial("stats.cumulativePopulation", "Contacts that ever entered.", false),
      },
      notes: ["Salesforce's reference returned HTTP 403, so nothing here is verified.", "Lifetime per journey version."],
    },
  },
});

export const DEFAULT_PROGRAM_TYPE = Object.freeze({
  braze: "canvas", klaviyo: "flow", customerio: "campaign",
  mailchimp: "campaign", iterable: "campaign", sfmc: "journey",
});

export function capability(platform, type) {
  return MATRIX[platform]?.[type] ?? null;
}
