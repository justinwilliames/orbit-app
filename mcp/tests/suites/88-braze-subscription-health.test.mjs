/**
 * Subscription state and data-health checks inside existing Braze tools.
 *
 *   1. orbit_validate_test_users reads each seed's subscription group states
 *      (GET /subscription/user/status) and flags a seed that is unsubscribed
 *      from a group, or globally unsubscribed from email.
 *   2. orbit_audit_preference_centre surfaces the subscription group ids each
 *      centre references and, given a test user, reads that user's state in
 *      each (GET /subscription/status/get).
 *   3. orbit_audit_braze_instance gains a data_health section: CDI sync
 *      health and invalid SMS numbers over a 30-day window.
 *
 * Every new Braze call degrades: a 401/403 becomes "skipped: needs API
 * permission <name>", never a thrown error and never a whole-tool auth
 * failure, because the key already proved it works on the core reads.
 *
 * Imports the modules directly against the in-process mock (no network).
 */

import { test, describe, before, after, afterEach } from "node:test";
import assert from "node:assert/strict";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import { auditBrazeInstance, validateTestUsers } from "../../server/braze-read.js";
import { auditPreferenceCentre, extractSubscriptionGroupIds } from "../../server/braze-preference-centre.js";

let mock = null;
let config = null;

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

afterEach(() => {
  mock.resetResponses();
  mock.clearRequests();
});

const requestsTo = (path) => mock.getRequests().filter((r) => r.path === path);

// ---------------------------------------------------------------------------
// 1. orbit_validate_test_users
// ---------------------------------------------------------------------------

describe("validateTestUsers: subscription group states", () => {
  const seeds = [
    { external_id: "seed-1", email: "seed1@example.com", email_subscribe: "subscribed", first_name: "A" },
    { external_id: "seed-2", email: "seed2@example.com", email_subscribe: "unsubscribed", first_name: "B" }
  ];

  test("flags a seed unsubscribed from a group and a seed globally unsubscribed from email", async () => {
    mock.setResponse("POST", "/users/export/ids", { users: seeds, message: "success" });
    mock.setResponse("GET", "/subscription/user/status", {
      users: [
        {
          external_id: "seed-1",
          subscription_groups: [
            { id: "grp-news", name: "Newsletter", channel: "email", status: "Subscribed" },
            { id: "grp-promo", name: "Promotions", channel: "email", status: "Unsubscribed" }
          ]
        }
      ],
      total_count: 1,
      message: "success"
    });

    const result = await validateTestUsers({ config, userIds: ["seed-1", "seed-2"] });
    assert.equal(result.status, "ok");

    // Existing keys untouched.
    assert.ok("qa_readiness" in result);
    assert.ok(Array.isArray(result.profiles[0].subscription_groups));

    const p1 = result.profiles.find((p) => p.external_id === "seed-1");
    assert.equal(p1.subscription_group_states.status, "checked");
    assert.equal(p1.subscription_group_states.groups.length, 2);
    assert.deepEqual(p1.subscription_group_states.unsubscribed_groups.map((g) => g.id), ["grp-promo"]);

    // seed-2 is not in the response: no recorded state, not a guessed state.
    const p2 = result.profiles.find((p) => p.external_id === "seed-2");
    assert.equal(p2.subscription_group_states.status, "checked");
    assert.deepEqual(p2.subscription_group_states.groups, []);
    assert.equal(p2.subscription_group_states.email_globally_unsubscribed, true);

    const check = result.subscription_check;
    assert.equal(check.status, "ok");
    assert.equal(check.permission, "subscription.groups.get");
    assert.equal(check.users_checked, 2);
    assert.ok(check.flagged_seeds.some((f) => f.external_id === "seed-1" && f.group_id === "grp-promo" && f.issue === "unsubscribed_from_group"));
    assert.ok(check.flagged_seeds.some((f) => f.external_id === "seed-2" && f.issue === "globally_unsubscribed_from_email"));
    assert.equal(result.subscription_readiness, "needs_attention");
    assert.ok(result.warnings.some((w) => /subscription/i.test(w)));

    // One lookup per seed, keyed by external_id.
    const calls = requestsTo("/subscription/user/status");
    assert.deepEqual(calls.map((c) => c.query.external_id), ["seed-1", "seed-2"]);
  });

  test("a 403 is reported as skipped with the permission name, and stops further calls", async () => {
    mock.setResponse("POST", "/users/export/ids", { users: seeds, message: "success" });
    mock.setResponse("GET", "/subscription/user/status", { status: 403, body: { message: "Access Denied" } });

    const result = await validateTestUsers({ config, userIds: ["seed-1", "seed-2"] });
    assert.equal(result.status, "ok");
    assert.equal(result.subscription_check.status, "skipped");
    assert.match(result.subscription_check.reason, /skipped: needs API permission subscription\.groups\.get/);
    assert.equal(result.subscription_readiness, "not_checked");
    assert.equal(result.profiles[0].subscription_group_states.status, "skipped");
    assert.equal(requestsTo("/subscription/user/status").length, 1, "no point repeating a refused call per seed");
  });

  test("all seeds subscribed reads ready", async () => {
    mock.setResponse("POST", "/users/export/ids", { users: [seeds[0]], message: "success" });
    mock.setResponse("GET", "/subscription/user/status", {
      users: [{ external_id: "seed-1", subscription_groups: [{ id: "grp-news", name: "Newsletter", channel: "email", status: "Subscribed" }] }],
      message: "success"
    });
    const result = await validateTestUsers({ config, userIds: ["seed-1"] });
    assert.equal(result.subscription_readiness, "ready");
    assert.deepEqual(result.subscription_check.flagged_seeds, []);
  });

  test("a partial check is never ready: a seed that could not be looked up makes readiness incomplete", async () => {
    // seed-x has no external_id or email, so it cannot be looked up.
    mock.setResponse("POST", "/users/export/ids", {
      users: [seeds[0], { first_name: "X", email_subscribe: "subscribed" }],
      message: "success"
    });
    mock.setResponse("GET", "/subscription/user/status", {
      users: [{ external_id: "seed-1", subscription_groups: [{ id: "grp-news", name: "Newsletter", channel: "email", status: "Subscribed" }] }],
      message: "success"
    });
    const result = await validateTestUsers({ config, userIds: ["seed-1"] });
    assert.equal(result.subscription_check.users_not_checked, 1);
    assert.equal(result.subscription_readiness, "incomplete");
    // qa_readiness is a separate verdict and is unchanged by this.
    assert.ok(["ready", "needs_attention"].includes(result.qa_readiness));
  });

  test("a possibly truncated group list is not ready", async () => {
    mock.setResponse("POST", "/users/export/ids", { users: [seeds[0]], message: "success" });
    const groups = Array.from({ length: 100 }, (_, i) => ({ id: `grp-${i}`, name: `G${i}`, channel: "email", status: "Subscribed" }));
    mock.setResponse("GET", "/subscription/user/status", {
      users: [{ external_id: "seed-1", subscription_groups: groups }],
      message: "success"
    });
    const result = await validateTestUsers({ config, userIds: ["seed-1"] });
    assert.equal(result.profiles[0].subscription_group_states.possibly_truncated, true);
    assert.equal(result.subscription_readiness, "incomplete");
  });

  test("a known negative still reads needs_attention on a partial check", async () => {
    mock.setResponse("POST", "/users/export/ids", {
      users: [seeds[0], { first_name: "X", email_subscribe: "subscribed" }],
      message: "success"
    });
    mock.setResponse("GET", "/subscription/user/status", {
      users: [{ external_id: "seed-1", subscription_groups: [{ id: "grp-promo", name: "Promotions", channel: "email", status: "Unsubscribed" }] }],
      message: "success"
    });
    const result = await validateTestUsers({ config, userIds: ["seed-1"] });
    assert.equal(result.subscription_readiness, "needs_attention");
  });
});

// ---------------------------------------------------------------------------
// 2. orbit_audit_preference_centre
// ---------------------------------------------------------------------------

const GROUP_A = "aaaaaaaa-0000-4000-8000-000000000001";
const GROUP_B = "bbbbbbbb-0000-4000-8000-000000000002";
const CENTRE_WITH_GROUPS = {
  name: "Groups centre",
  preference_center_api_id: "pc-groups",
  state: "active",
  preference_center_page_html:
    "<html><body><script>const g = '{{subscribed_state.${email_global}}}'; // [API_ID, '{{subscribed_state.${API_ID}}}']\n" +
    `const a = '{{subscribed_state.\${${GROUP_A}}}}';</script>` +
    `<form action="{{preference_center_submit_url}}" method="post">` +
    `<label><input type="checkbox"><input type="hidden" name="{% form_field_name :subscription_group ${GROUP_A} %}"> News</label>` +
    `<label><input type="checkbox"><input type="hidden" name="{% form_field_name :subscription_group ${GROUP_B} %}"> Offers</label>` +
    "<button type=\"submit\">Save</button></form></body></html>"
};

describe("auditPreferenceCentre: subscription groups per centre", () => {
  test("extracts group ids from Braze's form tags and Liquid, ignoring email_global and placeholders", () => {
    assert.deepEqual(extractSubscriptionGroupIds(CENTRE_WITH_GROUPS.preference_center_page_html).sort(), [GROUP_A, GROUP_B].sort());
    assert.deepEqual(extractSubscriptionGroupIds("<p>no groups</p>"), []);
  });

  test("without a test user, the group ids are surfaced and no state is guessed", async () => {
    mock.setResponse("GET", "/preference_center/v1/pc-groups", CENTRE_WITH_GROUPS);
    const result = await auditPreferenceCentre({ config, preference_center_id: "pc-groups" });
    const sg = result.centres[0].subscription_groups;
    assert.deepEqual(sg.referenced_ids.sort(), [GROUP_A, GROUP_B].sort());
    assert.equal(sg.api_check, "not_requested");
    assert.equal(requestsTo("/subscription/status/get").length, 0);
  });

  test("with a test user, each referenced group's state is read for that user", async () => {
    mock.setResponse("GET", "/preference_center/v1/pc-groups", CENTRE_WITH_GROUPS);
    // Wrapped: the mock reads a top-level `status` key as the HTTP code, and
    // Braze's real body for this endpoint has exactly that key.
    mock.setResponse("GET", "/subscription/status/get", {
      status: 200,
      body: { status: { "seed-1": "Unsubscribed" }, message: "success" }
    });
    const result = await auditPreferenceCentre({ config, preference_center_id: "pc-groups", test_external_id: "seed-1" });
    const sg = result.centres[0].subscription_groups;
    assert.equal(sg.api_check, "checked");
    assert.equal(sg.permission, "subscription.status.get");
    assert.equal(sg.groups.length, 2);
    assert.ok(sg.groups.every((g) => g.test_user_state === "Unsubscribed"));
    const calls = requestsTo("/subscription/status/get");
    assert.deepEqual(calls.map((c) => c.query.subscription_group_id).sort(), [GROUP_A, GROUP_B].sort());
    assert.ok(calls.every((c) => c.query.external_id === "seed-1"));
    // The inference limit is said, not implied away.
    assert.match(sg.note, /one sampled user/i);
    // Group state ignores a global email unsubscribe; the note must say so.
    assert.match(sg.note, /globally unsubscribed from email/i);
    assert.doesNotMatch(sg.note, /\u2014/, "No em dashes in user strings");
  });

  test("a 403 on the group read is skipped with the permission name; the centre is still audited", async () => {
    mock.setResponse("GET", "/preference_center/v1/pc-groups", CENTRE_WITH_GROUPS);
    mock.setResponse("GET", "/subscription/status/get", { status: 403, body: { message: "Access Denied" } });
    const result = await auditPreferenceCentre({ config, preference_center_id: "pc-groups", test_external_id: "seed-1" });
    assert.equal(result.status, "ok");
    const row = result.centres[0];
    assert.ok(row.bulk_sender, "markup leg still ran");
    assert.equal(row.subscription_groups.api_check, "skipped");
    assert.match(row.subscription_groups.reason, /skipped: needs API permission subscription\.status\.get/);
    assert.equal(requestsTo("/subscription/status/get").length, 1);
  });
});

// ---------------------------------------------------------------------------
// 3. orbit_audit_braze_instance: data_health
// ---------------------------------------------------------------------------

const daysAgo = (n) => new Date(Date.now() - n * 86_400_000).toISOString();

describe("auditBrazeInstance: data_health", () => {
  test("flags a failed CDI sync and a stale one, and counts invalid SMS numbers", async () => {
    mock.setResponse("GET", "/cdi/integrations", {
      results: [
        { integration_id: "int-ok", integration_name: "Users daily", integration_status: "active", last_job_status: "success", last_job_start_time: daysAgo(1) },
        { integration_id: "int-bad", integration_name: "Orders", integration_status: "active", last_job_status: "success", last_job_start_time: daysAgo(1) },
        { integration_id: "int-old", integration_name: "Legacy", integration_status: "active", last_job_status: "success", last_job_start_time: daysAgo(20) }
      ],
      message: "success"
    });
    mock.setResponse("GET", "/cdi/integrations/int-ok/job_sync_status", {
      results: [
        { job_status: "error", sync_start_time: daysAgo(3), sync_finish_time: daysAgo(3) },
        { job_status: "success", sync_start_time: daysAgo(1), sync_finish_time: daysAgo(1), rows_synced: 10, rows_failed_with_errors: 0 }
      ]
    });
    mock.setResponse("GET", "/cdi/integrations/int-bad/job_sync_status", {
      results: [{ job_status: "config_error", sync_start_time: daysAgo(1), sync_finish_time: daysAgo(1), rows_synced: 0, rows_failed_with_errors: 0 }]
    });
    mock.setResponse("GET", "/cdi/integrations/int-old/job_sync_status", {
      results: [{ job_status: "success", sync_start_time: daysAgo(20), sync_finish_time: daysAgo(20), rows_synced: 5, rows_failed_with_errors: 0 }]
    });
    mock.setResponse("GET", "/sms/invalid_phone_numbers", {
      sms: [
        { phone: "+15550000001", invalid_detected_at: daysAgo(2), reason: "provider_error" },
        { phone: "+15550000002", invalid_detected_at: daysAgo(3), reason: "deactivated" },
        { phone: "+15550000003", invalid_detected_at: daysAgo(4), reason: "provider_error" }
      ],
      message: "success"
    });

    const result = await auditBrazeInstance({ config });
    assert.equal(result.status, "ok", "data_health never changes the core audit status");
    const dh = result.audit.data_health;
    assert.ok(dh, "data_health section present");

    const cdi = dh.cdi;
    assert.equal(cdi.status, "ok");
    assert.equal(cdi.integrations_checked, 3);
    const byId = Object.fromEntries(cdi.integrations.map((i) => [i.integration_id, i]));
    // Latest job is picked by time, not array order.
    assert.equal(byId["int-ok"].health, "ok");
    assert.equal(byId["int-ok"].latest_job.job_status, "success");
    assert.equal(byId["int-bad"].health, "failed");
    assert.equal(byId["int-old"].health, "stale");
    assert.ok(cdi.findings.some((f) => f.integration_id === "int-bad" && f.issue === "failed_sync"));
    assert.ok(cdi.findings.some((f) => f.integration_id === "int-old" && f.issue === "stale_sync"));
    assert.ok(result.audit.warnings.some((w) => /Orders/.test(w)), "a failed sync reaches the warnings");

    const sms = dh.sms_invalid_numbers;
    assert.equal(sms.status, "ok");
    assert.equal(sms.invalid_numbers, 3);
    assert.equal(sms.complete, true);
    assert.deepEqual(sms.by_reason, { provider_error: 2, deactivated: 1 });
    assert.equal(sms.window.days, 30);
    assert.ok(!JSON.stringify(sms).includes("+1555"), "phone numbers are counted, never echoed");

    const smsCall = requestsTo("/sms/invalid_phone_numbers")[0];
    assert.ok(smsCall.query.start_date && smsCall.query.end_date);
    const spanDays = (Date.parse(smsCall.query.end_date) - Date.parse(smsCall.query.start_date)) / 86_400_000;
    assert.equal(spanDays, 30);
  });

  test("RED-BAR: each section degrades to skipped with its own permission name", async () => {
    mock.setResponse("GET", "/cdi/integrations", { status: 403, body: { message: "Access Denied" } });
    mock.setResponse("GET", "/sms/invalid_phone_numbers", { status: 401, body: { message: "Invalid API key" } });

    const result = await auditBrazeInstance({ config });
    assert.equal(result.status, "ok", "a missing data-health permission is not an auth failure for the audit");
    const dh = result.audit.data_health;
    assert.equal(dh.cdi.status, "skipped");
    assert.match(dh.cdi.reason, /skipped: needs API permission cdi\.integration_list/);
    assert.equal(dh.sms_invalid_numbers.status, "skipped");
    assert.match(dh.sms_invalid_numbers.reason, /skipped: needs API permission sms\.invalid_phone_numbers/);
  });

  test("job-status permission missing falls back to the list's last_job_status", async () => {
    mock.setResponse("GET", "/cdi/integrations", {
      results: [
        { integration_id: "int-a", integration_name: "A", last_job_status: "error", last_job_start_time: daysAgo(1) },
        { integration_id: "int-b", integration_name: "B", last_job_status: "success", last_job_start_time: daysAgo(1) }
      ]
    });
    mock.setResponse("GET", "/cdi/integrations/int-a/job_sync_status", { status: 403, body: { message: "Access Denied" } });
    mock.setResponse("GET", "/cdi/integrations/int-b/job_sync_status", { status: 403, body: { message: "Access Denied" } });

    const result = await auditBrazeInstance({ config });
    const cdi = result.audit.data_health.cdi;
    assert.equal(cdi.status, "ok");
    assert.equal(cdi.job_status_check.status, "skipped");
    assert.match(cdi.job_status_check.reason, /cdi\.integration_job_status/);
    assert.equal(cdi.integrations.find((i) => i.integration_id === "int-a").health, "failed");
    assert.equal(cdi.integrations.find((i) => i.integration_id === "int-b").health, "ok");
    const jobCalls = mock.getRequests().filter((r) => r.path.endsWith("/job_sync_status"));
    assert.equal(jobCalls.length, 1, "a refused permission is not retried per integration");
  });

  test("a 404 on the CDI list reads as not configured, not as a failure", async () => {
    // The default mock has no CDI or SMS routes, so both 404.
    const result = await auditBrazeInstance({ config });
    assert.equal(result.status, "ok");
    assert.equal(result.audit.data_health.cdi.status, "not_configured");
    assert.equal(result.audit.data_health.sms_invalid_numbers.status, "unavailable");
  });
});
