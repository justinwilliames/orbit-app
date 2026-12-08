/**
 * Braze campaign duplicate suite (orbit_duplicate_braze_campaign).
 *
 * Pins the safety model:
 *   1. Dry run by default: the source is read, POST /campaigns/duplicate is not.
 *   2. confirm: true sends exactly the documented body and reports the 202
 *      honestly (no copy id, copy state not invented).
 *   3. An unknown source stops before any write.
 *   4. A missing permission is a "skipped" finding naming the permission,
 *      and the two permissions (details vs duplicate) are told apart.
 */

import { test, describe, before, after, beforeEach } from "node:test";
import assert from "node:assert/strict";

import { createServer } from "node:http";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import { getBreaker } from "../../server/orbit-resilience.js";
import {
  COPY_STATE_NOTE,
  PERMISSION_DETAILS,
  PERMISSION_DUPLICATE,
  TOOL,
  duplicateBrazeCampaign,
  handle,
  isNotFoundError,
  sourceWarnings,
  summariseSource
} from "../../server/braze-campaign-duplicate.js";

let mock;
let config;

const ACTIVE_API_SOURCE = {
  message: "success",
  name: "Order shipped",
  description: "Transactional shipping notice",
  draft: false,
  enabled: true,
  archived: false,
  schedule_type: "api_triggered",
  channels: ["email", "ios_push"],
  tags: ["Transactional"],
  messages: {
    "var-1": { channel: "email", name: "Variation 1", subject: "Your order shipped" },
    "var-2": { channel: "ios_push", name: "Variation 2", alert: "Shipped" }
  }
};

function writes() {
  return mock.getRequests().filter((r) => r.method === "POST" && r.path === "/campaigns/duplicate");
}

function parseBody(req) {
  return typeof req.body === "string" ? JSON.parse(req.body) : req.body;
}

before(async () => {
  mock = await startMockApiServer();
  config = { brazeApiKey: mock.env.ORBIT_BRAZE_API_KEY, brazeRestEndpoint: mock.env.ORBIT_BRAZE_REST_ENDPOINT };
});

after(async () => {
  if (mock) await mock.close();
});

beforeEach(() => {
  // Failure tests trip the shared Braze circuit breaker; start each test closed.
  getBreaker("braze").recordSuccess();
  mock.resetResponses();
  mock.clearRequests();
  mock.setResponse("GET", "/campaigns/details", ACTIVE_API_SOURCE);
  mock.setResponse("POST", "/campaigns/duplicate", { status: 202, body: { message: "success" } });
});

describe("Braze campaign duplicate: source summary", () => {
  test("states name, channels and schedule type", () => {
    const s = summariseSource(ACTIVE_API_SOURCE);
    assert.equal(s.name, "Order shipped");
    assert.deepEqual(s.channels, ["email", "ios_push"]);
    assert.equal(s.schedule_type, "api_triggered");
    assert.equal(s.message_variation_count, 2);
  });

  test("falls back to message channels when the channels array is absent", () => {
    const s = summariseSource({ messages: { a: { channel: "sms" }, b: { channel: "sms" } } });
    assert.deepEqual(s.channels, ["sms"]);
  });

  test("warns on an API-triggered and active source", () => {
    const w = sourceWarnings(summariseSource(ACTIVE_API_SOURCE)).join(" ");
    assert.match(w, /API-triggered/);
    assert.match(w, /currently active/);
  });

  test("no active warning for a draft", () => {
    const w = sourceWarnings(summariseSource({ ...ACTIVE_API_SOURCE, draft: true, schedule_type: "time_based" }));
    assert.equal(w.length, 0);
  });
});

describe("Braze campaign duplicate: dry run", () => {
  test("default is a dry run that reads the source and makes no write call", async () => {
    const result = await handle({ campaign_id: "src-1" }, { config });
    assert.equal(result.status, "dry_run");
    assert.equal(writes().length, 0);
    const reads = mock.getRequests().filter((r) => r.path === "/campaigns/details");
    assert.equal(reads.length, 1);
    assert.equal(reads[0].query.campaign_id, "src-1");
    assert.equal(result.request.body.name, "Order shipped (copy)");
    assert.equal(result.source.schedule_type, "api_triggered");
    assert.ok(result.warnings.some((w) => /API-triggered/.test(w)));
    assert.equal(result.copy_state, COPY_STATE_NOTE);
  });

  test("confirm: false is still a dry run", async () => {
    const result = await handle({ campaign_id: "src-1", confirm: false }, { config });
    assert.equal(result.status, "dry_run");
    assert.equal(writes().length, 0);
  });
});

describe("Braze campaign duplicate: confirm path", () => {
  test("sends the documented body and reports the async 202 honestly", async () => {
    const result = await handle(
      { campaign_id: "src-1", name: "Order shipped v2", description: "Test copy", tag_names: ["Transactional", "Transactional"], confirm: true },
      { config }
    );
    assert.equal(result.status, "duplicated");
    const w = writes();
    assert.equal(w.length, 1);
    assert.deepEqual(parseBody(w[0]), {
      campaign_id: "src-1",
      name: "Order shipped v2",
      description: "Test copy",
      tag_names: ["Transactional"]
    });
    assert.equal(result.copy_campaign_id, null);
    assert.deepEqual(result.copied_from, { name: "Order shipped", channels: ["email", "ios_push"], schedule_type: "api_triggered" });
    assert.match(result.copy_state, /do not state what state the copy starts in/);
    assert.match(result.tag_note, /replaces the source's tags/);
  });

  test("omits tag_names when none are given, so no nonexistent tag is injected", async () => {
    await handle({ campaign_id: "src-1", confirm: true }, { config });
    const body = parseBody(writes()[0]);
    assert.equal("tag_names" in body, false);
  });

  test("rejects a name over Braze's 256-byte limit without writing", async () => {
    const result = await handle({ campaign_id: "src-1", name: "x".repeat(257), confirm: true }, { config });
    assert.equal(result.status, "validation_failed");
    assert.equal(writes().length, 0);
  });

  test("customer-facing strings carry no em dashes", async () => {
    const dry = await handle({ campaign_id: "src-1" }, { config });
    const done = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(/—/.test(JSON.stringify([dry, done, TOOL.description])), false);
  });
});

describe("Braze campaign duplicate: source not found", () => {
  test("a 404 on the source stops before any write, even with confirm", async () => {
    mock.setResponse("GET", "/campaigns/details", { status: 404, body: { message: "Not Found" } });
    const result = await handle({ campaign_id: "nope", name: "Copy", confirm: true }, { config });
    assert.equal(result.status, "not_found");
    assert.equal(writes().length, 0);
  });

  test("a 400 that explicitly says the campaign was not found is not_found", async () => {
    mock.setResponse("GET", "/campaigns/details", { status: 400, body: { message: "Campaign nope not found" } });
    const result = await handle({ campaign_id: "nope", name: "Copy", confirm: true }, { config });
    assert.equal(result.status, "not_found");
    assert.equal(writes().length, 0);
  });

  test("a 400 that only mentions campaign_id is not treated as not_found", () => {
    const err = Object.assign(new Error("Braze API 400 on POST /campaigns/duplicate: 'campaign_id' and 'name' are required"), { status: 400 });
    assert.equal(isNotFoundError(err), false);
    const tagErr = Object.assign(new Error("Braze API 400 on POST /campaigns/duplicate: 'tag_name' Foo does not exist"), { status: 400 });
    assert.equal(isNotFoundError(tagErr), false);
  });

  test("a 400 on the duplicate POST mentioning campaign_id is a refusal, not not_found", async () => {
    mock.setResponse("POST", "/campaigns/duplicate", { status: 400, body: { message: "'campaign_id' and 'name' are required" } });
    const result = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(result.status, "error");
    assert.equal(result.duplicated, false);
    assert.equal(writes().length, 1);
  });
});

/** A one-off server whose POST /campaigns/duplicate drops the connection mid-request. */
async function startDroppingServer() {
  const seen = [];
  const server = createServer((req, res) => {
    seen.push(`${req.method} ${new URL(req.url, "http://x").pathname}`);
    if (req.method === "GET") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(ACTIVE_API_SOURCE));
      return;
    }
    req.resume();
    req.on("end", () => req.socket.destroy());
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    seen,
    config: { brazeApiKey: "mock-braze-key", brazeRestEndpoint: `http://127.0.0.1:${server.address().port}` },
    close: () => new Promise((resolve) => server.close(resolve))
  };
}

describe("Braze campaign duplicate: time budget and ambiguous outcomes", () => {
  test("a failing source read near the budget makes no POST and says it is safe to retry", async () => {
    // 500s make brazeGet retry with backoff (about 2 s in total). The read
    // window is budget minus margin = 500 ms, so the POST must never fire.
    mock.setResponse("GET", "/campaigns/details", { status: 500, body: { message: "Internal error" } });
    const result = await duplicateBrazeCampaign({
      config,
      campaignId: "src-1",
      name: "Copy",
      confirm: true,
      timeBudgetMs: 1_500,
      postSafetyMarginMs: 1_000
    });
    assert.equal(writes().length, 0, "no POST once the budget cannot fit one");
    assert.equal(result.status, "timeout");
    assert.equal(result.duplicated, false);
    assert.equal(result.safe_to_retry, true);
    assert.match(result.message, /Nothing was created/);
  });

  test("a budget that is already too small makes no POST even after a good read", async () => {
    const result = await duplicateBrazeCampaign({
      config,
      campaignId: "src-1",
      confirm: true,
      timeBudgetMs: 100,
      postSafetyMarginMs: 1_000
    });
    assert.equal(writes().length, 0);
    assert.equal(result.status, "timeout");
    assert.equal(result.duplicated, false);
  });

  test("a 5xx on the POST is an unknown outcome, not success and not safe to retry", async () => {
    mock.setResponse("POST", "/campaigns/duplicate", { status: 502, body: { message: "Bad gateway" } });
    const result = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(writes().length, 1, "the POST is never retried");
    assert.equal(result.status, "outcome_unknown");
    assert.equal(result.duplicated, null);
    assert.equal(result.safe_to_retry, false);
    assert.match(result.message, /Braze dashboard/);
    assert.doesNotMatch(result.message, /safe to retry/i);
    assert.equal(/\u2014/.test(result.message), false);
  });

  test("a dropped connection on the POST is an unknown outcome", async () => {
    const dropping = await startDroppingServer();
    try {
      const result = await handle({ campaign_id: "src-1", confirm: true }, { config: dropping.config });
      assert.deepEqual(dropping.seen, ["GET /campaigns/details", "POST /campaigns/duplicate"]);
      assert.equal(result.status, "outcome_unknown");
      assert.equal(result.duplicated, null);
      assert.doesNotMatch(result.message, /safe to retry/i);
    } finally {
      await dropping.close();
    }
  });
});

describe("Braze campaign duplicate: missing permissions", () => {
  test("403 on details is a skipped finding naming campaigns.details, not a throw", async () => {
    mock.setResponse("GET", "/campaigns/details", { status: 403, body: { message: "Access Denied" } });
    const result = await handle({ campaign_id: "src-1", name: "Copy" }, { config });
    assert.equal(result.status, "dry_run");
    const f = result.findings.find((x) => x.step === "read_source");
    assert.equal(f.status, "skipped");
    assert.equal(f.needs_permission, PERMISSION_DETAILS);
    assert.match(f.message, /needs API permission campaigns\.details/);
    assert.equal(result.source, null);
    assert.ok(result.warnings.some((w) => /could not be read/.test(w)));
    assert.equal(writes().length, 0);
  });

  test("403 on details without a name asks for one instead of guessing", async () => {
    mock.setResponse("GET", "/campaigns/details", { status: 403, body: { message: "Access Denied" } });
    const result = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(result.status, "needs_inputs");
    assert.deepEqual(result.missing, ["name"]);
    assert.equal(writes().length, 0);
  });

  test("403 on duplicate is a skipped finding naming campaigns.duplicate", async () => {
    mock.setResponse("POST", "/campaigns/duplicate", { status: 403, body: { message: "Access Denied" } });
    const result = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(result.status, "skipped");
    const f = result.findings.find((x) => x.step === "duplicate");
    assert.equal(f.needs_permission, PERMISSION_DUPLICATE);
    assert.equal(f.braze_status, 403);
    assert.equal(result.findings.find((x) => x.step === "read_source").status, "ok");
    assert.equal(writes().length, 1, "a refused write is not retried");
  });

  test("401 on duplicate is also skipped, never thrown", async () => {
    mock.setResponse("POST", "/campaigns/duplicate", { status: 401, body: { message: "Invalid API key" } });
    const result = await duplicateBrazeCampaign({ config, campaignId: "src-1", confirm: true });
    assert.equal(result.status, "skipped");
  });

  test("the API key never appears in the result", async () => {
    mock.setResponse("POST", "/campaigns/duplicate", { status: 403, body: { message: "Access Denied" } });
    const result = await handle({ campaign_id: "src-1", confirm: true }, { config });
    assert.equal(JSON.stringify(result).includes(config.brazeApiKey), false);
  });
});

describe("Braze campaign duplicate: setup", () => {
  test("missing credentials returns needs_setup without a call", async () => {
    const result = await handle({ campaign_id: "src-1" }, { config: {} });
    assert.equal(result.status, "needs_setup");
    assert.equal(mock.getRequests().length, 0);
  });
});
