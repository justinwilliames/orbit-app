/**
 * Braze translation audit suite.
 *
 * Pins the rules orbit_audit_braze_translations reports on:
 *   1. Liquid tags are compared as an ordered sequence and outputs per segment
 *      between tags: a dropped, added or moved output, a changed condition
 *      literal or filter argument, or an unclosed block is flagged; translated
 *      words and the text argument of default: are not.
 *   2. Missing locales are taken against the caller's list, or the union of
 *      locales seen when no list is given.
 *   3. Empty and untranslated entries are reported per locale.
 *   4. A 401/403 is a "skipped: needs API permission" finding, never a throw.
 *   5. Every call is a GET: the tool is read-only.
 *   6. Anything not read (permission, error, time budget, unit cap) is named
 *      in not_read and makes the result partial, never a silent ok.
 */

import { test, describe, before, after } from "node:test";
import assert from "node:assert/strict";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import {
  auditBrazeTranslations,
  auditTranslationUnit,
  compareLiquid,
  liquidStructure,
  normaliseLocale,
  handle,
  MAX_UNITS,
  TOOL
} from "../../server/braze-translations.js";

const ES = { uuid: "u-es", name: "es-MX", country: "MX", language: "es", locale_key: "es-mx" };
const FR = { uuid: "u-fr", name: "fr-FR", country: "FR", language: "fr", locale_key: "fr-fr" };

describe("Braze translations: Liquid structure", () => {
  test("matching structure with translated words returns null", () => {
    assert.equal(compareLiquid("Hi {{ first_name }}!", "Hola {{first_name}}!"), null);
  });

  test("translated filter arguments are not structural", () => {
    assert.equal(
      compareLiquid('Hi {{ first_name | default: "there" }}', 'Hola {{ first_name | default: "amigo" }}'),
      null
    );
  });

  test("a dropped output variable is reported", () => {
    const diff = compareLiquid("Hi {{ first_name }}, you have {{ points }} points", "Hola, tienes {{ points }} puntos");
    assert.deepEqual(diff.missing_liquid, ["{{ first_name }}"]);
    assert.deepEqual(diff.added_liquid, []);
  });

  test("a dropped filter is reported as a structural change", () => {
    const diff = compareLiquid("{{ first_name | capitalize }}", "{{ first_name }}");
    assert.deepEqual(diff.missing_liquid, ["{{ first_name | capitalize }}"]);
    assert.deepEqual(diff.added_liquid, ["{{ first_name }}"]);
  });

  test("a duplicated output counts, because the comparison is a multiset", () => {
    const diff = compareLiquid("{{ a }}", "{{ a }} {{ a }}");
    assert.deepEqual(diff.added_liquid, ["{{ a }}"]);
  });

  test("a broken if block is reported", () => {
    const diff = compareLiquid(
      "{% if vip %}Thanks{% else %}Hi{% endif %}",
      "{% if vip %}Gracias{% else %}Hola"
    );
    assert.ok(diff);
    assert.deepEqual(diff.missing_liquid, ["{% endif %}"]);
    assert.ok(diff.broken_blocks.some((p) => p.includes("{% if %} is never closed")));
  });

  test("a changed condition is reported", () => {
    const diff = compareLiquid("{% if tier == 'gold' %}x{% endif %}", "{% if tier != 'gold' %}x{% endif %}");
    assert.ok(diff);
    assert.equal(diff.missing_liquid.length, 1);
  });

  test("a changed quoted condition literal is reported", () => {
    const diff = compareLiquid('{% if tier == "gold" %}Oro{% endif %}', '{% if tier == "bronze" %}Oro{% endif %}');
    assert.ok(diff, "gold to bronze changes who sees the copy");
    assert.deepEqual(diff.missing_liquid, ['{% if tier == "gold" %}']);
    assert.deepEqual(diff.added_liquid, ['{% if tier == "bronze" %}']);
  });

  test("quote style alone is not a change", () => {
    assert.equal(compareLiquid("{% if tier == 'gold' %}x{% endif %}", '{% if tier == "gold" %}y{% endif %}'), null);
  });

  test("an output moved across an if boundary is reported", () => {
    const diff = compareLiquid(
      "{% if vip %}Save {{ discount }} today{% endif %}",
      "Ahorra {{ discount }} {% if vip %}hoy{% endif %}"
    );
    assert.ok(diff, "the discount now shows to everyone");
    assert.equal(diff.moved_liquid.length, 1);
    assert.match(diff.moved_liquid[0], /\{\{ discount \}\} moved from after \{% if vip %\} to before the first tag/);
  });

  test("outputs may be reordered between the same two tags", () => {
    assert.equal(
      compareLiquid("Hi {{ first_name }}, you have {{ points }} points", "Tienes {{ points }} puntos, {{ first_name }}"),
      null
    );
  });

  test("a changed filter argument is reported", () => {
    const diff = compareLiquid("{{ points | plus: 5 }}", "{{ points | plus: 10 }}");
    assert.ok(diff);
    assert.deepEqual(diff.missing_liquid, ["{{ points | plus: 5 }}"]);
    assert.deepEqual(diff.added_liquid, ["{{ points | plus: 10 }}"]);
  });

  test("a non-text string filter argument must match", () => {
    assert.ok(compareLiquid('{{ now | date: "%Y" }}', '{{ now | date: "%d" }}'));
  });

  test("a quoted pipe inside default: is text, not a filter", () => {
    assert.equal(
      compareLiquid('{{ first_name | default: "a|b" }}', '{{ first_name | default: "x" }}'),
      null
    );
  });

  test("a translated default: text and a quoted output still pass", () => {
    assert.equal(
      compareLiquid(
        '{{ first_name | default: "there", allow_false: true }} {{ "Shop now" }}',
        '{{ first_name | default: "amigo", allow_false: true }} {{ "Compra ahora" }}'
      ),
      null
    );
  });

  test("an unclosed output delimiter is reported", () => {
    const { problems } = liquidStructure("Hola {{ first_name");
    assert.ok(problems.some((p) => p.includes("opened but never closed")));
  });

  test("raw blocks are opaque", () => {
    const { tokens } = liquidStructure("{% raw %}{{ not_liquid }}{% endraw %}");
    assert.deepEqual(tokens, ["{% raw %}", "{% endraw %}"]);
  });

  test("locales normalise across case and separator", () => {
    assert.equal(normaliseLocale("en_GB"), normaliseLocale("EN-gb"));
  });
});

describe("Braze translations: unit audit", () => {
  const source = { id_0: "Hi {{ first_name }}", id_1: "Welcome", id_2: "Footer" };

  test("reports empty, untranslated and Liquid mismatches per locale", () => {
    const audit = auditTranslationUnit({
      sourceMap: source,
      translations: [
        { locale: ES, translation_map: { id_0: "Hola", id_1: "", id_2: "Pie" } },
        { locale: FR, translation_map: { id_0: "Salut {{ first_name }}", id_1: "Bienvenue" } }
      ],
      expectedLocales: ["es-mx", "fr_FR", "de-DE"]
    });
    assert.deepEqual(audit.locales_present, ["es-MX", "fr-FR"]);
    assert.deepEqual(audit.locales_missing, ["de-DE"]);
    const es = audit.entries.find((e) => e.locale === "es-MX");
    assert.deepEqual(es.empty_ids, ["id_1"]);
    assert.equal(es.liquid_mismatches[0].id, "id_0");
    assert.deepEqual(es.liquid_mismatches[0].missing_liquid, ["{{ first_name }}"]);
    const fr = audit.entries.find((e) => e.locale === "fr-FR");
    assert.deepEqual(fr.untranslated_ids, ["id_2"]);
    assert.deepEqual(fr.liquid_mismatches, []);
  });
});

// ---------------------------------------------------------------------------
// Against the mock Braze server
// ---------------------------------------------------------------------------

let mock = null;
let config = null;

before(async () => {
  mock = await startMockApiServer();
  config = { brazeApiKey: mock.env.ORBIT_BRAZE_API_KEY, brazeRestEndpoint: mock.env.ORBIT_BRAZE_REST_ENDPOINT };
});

after(async () => {
  if (mock) await mock.close();
});

describe("Braze translations: the tool", () => {
  test("audits a content block and flags the dropped variable", async () => {
    mock.resetResponses();
    mock.clearRequests();
    mock.setResponse("GET", "/content_blocks/translations/source", {
      translations: { translation_map: { id_0: "Hi {{ first_name }}", id_1: "Thanks" } },
      message: "success"
    });
    mock.setResponse("GET", "/content_blocks/translations", {
      translations: [
        { locale: ES, translation_map: { id_0: "Hola", id_1: "Gracias" } },
        { locale: FR, translation_map: { id_0: "Salut {{ first_name }}", id_1: "Merci" } }
      ]
    });

    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"], expectedLocales: ["es-MX", "fr-FR", "de-DE"] });
    assert.equal(result.status, "ok");
    const obj = result.objects[0];
    assert.equal(obj.type, "content_block");
    assert.equal(obj.verdict, "fix_liquid");
    assert.deepEqual(obj.locales_missing, ["de-DE"]);
    assert.deepEqual(obj.locales_present, ["es-MX", "fr-FR"]);
    assert.match(obj.summary, /change the source Liquid|changes the source Liquid/);

    const reqs = mock.getRequests();
    assert.ok(reqs.length >= 2);
    assert.ok(reqs.every((r) => r.method === "GET"), "read-only: every call is a GET");
    assert.ok(reqs.every((r) => r.query.content_block_id === "cb-1"));
  });

  test("a clean email template is ok, with expected locales inferred", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/templates/email/translations/source", {
      translations: { translation_map: { id_0: "{% if vip %}Hi VIP{% endif %}" } }
    });
    mock.setResponse("GET", "/templates/email/translations", {
      translations: [{ locale: ES, translation_map: { id_0: "{% if vip %}Hola VIP{% endif %}" } }]
    });
    const result = await auditBrazeTranslations({ config, emailTemplateIds: ["tpl-1"] });
    assert.equal(result.objects[0].verdict, "ok");
    assert.deepEqual(result.basis.expected_locales, ["es-MX"]);
    assert.match(result.basis.expected_locales_source, /inferred/);
  });

  test("campaign variations are resolved from details when not supplied", async () => {
    mock.resetResponses();
    mock.clearRequests();
    mock.setResponse("GET", "/campaigns/details", {
      name: "Spring promo",
      messages: { "var-a": { channel: "email" }, "var-b": { channel: "email" } }
    });
    mock.setResponse("GET", "/campaigns/translations/source", { translations: { translation_map: { id_0: "Hi" } } });
    mock.setResponse("GET", "/campaigns/translations", { translations: [{ locale: ES, translation_map: { id_0: "" } }] });

    const result = await auditBrazeTranslations({ config, campaigns: [{ campaign_id: "camp-1" }] });
    const obj = result.objects[0];
    assert.equal(obj.name, "Spring promo");
    assert.equal(obj.messages.length, 2);
    assert.deepEqual(obj.messages.map((m) => m.message_variation_id), ["var-a", "var-b"]);
    assert.equal(obj.verdict, "incomplete");
    const variations = mock.getRequests()
      .filter((r) => r.path === "/campaigns/translations")
      .map((r) => r.query.message_variation_id);
    assert.deepEqual(variations, ["var-a", "var-b"]);
  });

  test("canvas steps are walked and use workflow_id", async () => {
    mock.resetResponses();
    mock.clearRequests();
    mock.setResponse("GET", "/canvas/details", {
      name: "Onboarding",
      steps: [
        { name: "Entry", type: "entry" },
        { id: "step-1", name: "Welcome", type: "message", messages: { "mv-1": { channel: "email" } } }
      ]
    });
    mock.setResponse("GET", "/canvas/translations/source", { translations: { translation_map: { id_0: "Hi" } } });
    mock.setResponse("GET", "/canvas/translations", { translations: [{ locale: ES, translation_map: { id_0: "Hola" } }] });

    const result = await auditBrazeTranslations({ config, canvases: [{ canvas_id: "cv-1" }] });
    assert.equal(result.objects[0].verdict, "ok");
    const call = mock.getRequests().find((r) => r.path === "/canvas/translations");
    assert.deepEqual(
      { w: call.query.workflow_id, s: call.query.step_id, m: call.query.message_variation_id },
      { w: "cv-1", s: "step-1", m: "mv-1" }
    );
  });

  test("a 403 becomes a skipped finding naming the permission, not a throw", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", { status: 403, body: { message: "forbidden" } });
    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"] });
    assert.equal(result.status, "partial");
    assert.equal(result.objects[0].verdict, "skipped");
    assert.match(result.objects[0].skipped, /needs API permission content_blocks\.translations\.get/);
    assert.deepEqual(result.basis.permissions_needed, ["content_blocks.translations.get"]);
  });

  test("email template source 401 names templates.email.info", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/templates/email/translations/source", { status: 401, body: { message: "bad key" } });
    const result = await auditBrazeTranslations({ config, emailTemplateIds: ["tpl-1"] });
    assert.match(result.objects[0].skipped, /templates\.email\.info/);
  });

  test("campaign details 403 is skipped and points at the escape hatch", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/campaigns/details", { status: 403, body: { message: "forbidden" } });
    const result = await auditBrazeTranslations({ config, campaigns: [{ campaign_id: "camp-1" }] });
    assert.equal(result.objects[0].verdict, "skipped");
    assert.match(result.objects[0].skipped, /campaigns\.details/);
  });

  test("a 400 saying multi-language is off is reported as not_multi_language", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", {
      status: 400,
      body: { message: "This message does not support multi-language." }
    });
    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"] });
    assert.equal(result.objects[0].verdict, "not_multi_language");
  });

  test("the same message inside an errors[] object is read too", async () => {
    // Before brazeErrorText this arrived as "[object Object]" and fell
    // through to a generic error.
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", {
      status: 400,
      body: { errors: [{ message: "This message does not support multi-language." }] }
    });
    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"] });
    assert.equal(result.objects[0].verdict, "not_multi_language");
  });

  test("an opaque 400 is an error with a plain hint, not a guess", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", {
      status: 400,
      body: { errors: [{ code: 9 }] }
    });
    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"] });
    assert.equal(result.objects[0].verdict, "error");
    assert.match(result.objects[0].summary, /400/);
  });

  test("no objects named returns needs_inputs, never throws", async () => {
    const result = await auditBrazeTranslations({ config });
    assert.equal(result.status, "needs_inputs");
    assert.match(result.message, /Name at least one object/);
    const empty = await handle({}, { config: {} });
    assert.equal(empty.status, "needs_inputs");
  });

  test("a source with no translation ids is no_data, not no_translations", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", { translations: { translation_map: {} } });
    mock.setResponse("GET", "/content_blocks/translations", { translations: [] });
    const result = await auditBrazeTranslations({ config, contentBlockIds: ["cb-1"] });
    assert.equal(result.objects[0].verdict, "no_data");
    assert.match(result.objects[0].summary, /no translation tags/);
    assert.doesNotMatch(result.objects[0].summary, /has translation tags/);
  });

  test("missing credentials return needs_setup", async () => {
    const result = await auditBrazeTranslations({ config: { brazeApiKey: null, brazeRestEndpoint: null }, contentBlockIds: ["x"] });
    assert.equal(result.status, "needs_setup");
  });

  test("handle maps snake_case args and the descriptor is named", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/content_blocks/translations/source", { translations: { translation_map: { id_0: "Hi" } } });
    mock.setResponse("GET", "/content_blocks/translations", { translations: [{ locale: ES, translation_map: { id_0: "Hola" } }] });
    const result = await handle({ content_block_ids: ["cb-1"], expected_locales: ["es-mx"] }, { config });
    assert.equal(result.objects[0].verdict, "ok");
    assert.equal(TOOL.name, "orbit_audit_braze_translations");
    assert.ok(!/—/.test(TOOL.description), "no em dashes in customer-facing copy");
  });
});

// ---------------------------------------------------------------------------
// Completeness and the time budget, with an in-process fake Braze
// ---------------------------------------------------------------------------

/**
 * A fake brazeGet. Every call advances a fake clock by stepMs, so the time
 * budget is exercised deterministically. respond(endpoint, params) returns a
 * body, or throws to simulate a Braze error.
 */
function fakeBraze({ stepMs = 1000, respond }) {
  let t = 0;
  const calls = [];
  return {
    calls,
    now: () => t,
    get: async ({ endpoint, params }) => {
      t += stepMs;
      calls.push({ endpoint, params });
      return respond(endpoint, params);
    }
  };
}

const okUnit = (endpoint) =>
  endpoint.endsWith("/source")
    ? { translations: { translation_map: { id_0: "Hi" } } }
    : { translations: [{ locale: ES, translation_map: { id_0: "Hola" } }] };

describe("Braze translations: completeness", () => {
  test("one variation read and one 403 is unverified and partial, naming the unread one", async () => {
    const fake = fakeBraze({
      respond: (endpoint, params) => {
        if (endpoint === "/campaigns/details") return { name: "Promo", messages: { "var-a": {}, "var-b": {} } };
        if (params.message_variation_id === "var-b") throw new Error("Braze API 403: forbidden");
        return okUnit(endpoint);
      }
    });
    const result = await auditBrazeTranslations({ config, campaigns: [{ campaign_id: "camp-1" }], now: fake.now, get: fake.get });
    const obj = result.objects[0];
    assert.equal(result.status, "partial");
    assert.equal(result.complete, false);
    assert.equal(obj.read_complete, false);
    assert.equal(obj.verdict, "unverified");
    assert.deepEqual(obj.not_read.map((n) => [n.message_variation_id, n.reason]), [["var-b", "permission"]]);
    assert.deepEqual(result.not_read.map((n) => n.message_variation_id), ["var-b"]);
  });

  test("one variation read and one erroring keeps the finding but says it is not complete", async () => {
    const fake = fakeBraze({
      respond: (endpoint, params) => {
        if (endpoint === "/campaigns/details") return { messages: { "var-a": {}, "var-b": {} } };
        if (params.message_variation_id === "var-b") throw new Error("Braze API 500: boom");
        return endpoint.endsWith("/source")
          ? { translations: { translation_map: { id_0: "Hi {{ first_name }}" } } }
          : { translations: [{ locale: ES, translation_map: { id_0: "Hola" } }] };
      }
    });
    const result = await auditBrazeTranslations({ config, campaigns: [{ campaign_id: "camp-1" }], now: fake.now, get: fake.get });
    const obj = result.objects[0];
    assert.equal(obj.verdict, "fix_liquid");
    assert.match(obj.summary, /1 message was not read/);
    assert.equal(result.status, "partial");
    assert.equal(obj.not_read[0].reason, "error");
  });

  test("the time budget stops reading and lists every unread object", async () => {
    // Each unit is two GETs, 1000 ms each on the fake clock. A 5000 ms budget
    // reads two units, then the third would overrun and is not started.
    const fake = fakeBraze({ respond: (endpoint) => okUnit(endpoint) });
    const ids = ["cb-1", "cb-2", "cb-3", "cb-4", "cb-5"];
    const result = await auditBrazeTranslations({
      config, contentBlockIds: ids, timeBudgetMs: 5000, now: fake.now, get: fake.get
    });
    assert.equal(result.status, "partial");
    assert.equal(result.complete, false);
    assert.match(result.message, /Audit incomplete/);
    assert.equal(result.basis.messages_read, 2);
    assert.equal(result.basis.stopped_for_time, true);
    assert.deepEqual(result.not_read.map((n) => n.id), ["cb-3", "cb-4", "cb-5"]);
    assert.ok(result.not_read.every((n) => n.reason === "time_budget"));
    assert.deepEqual(result.objects.map((o) => o.verdict), ["ok", "ok", "unverified", "unverified", "unverified"]);
    assert.equal(fake.calls.length, 4);
  });

  test("a spent budget also stops campaign details reads", async () => {
    const fake = fakeBraze({ respond: (endpoint) => okUnit(endpoint) });
    const result = await auditBrazeTranslations({
      config, campaigns: [{ campaign_id: "camp-1" }], timeBudgetMs: 0, now: fake.now, get: fake.get
    });
    assert.equal(fake.calls.length, 0);
    assert.equal(result.objects[0].verdict, "unverified");
    assert.deepEqual(result.not_read, [{ type: "campaign", id: "camp-1", reason: "time_budget" }]);
  });

  test("units past the cap are reported, not silently dropped", async () => {
    assert.ok(MAX_UNITS <= 60, "the cap must be readable inside the time budget");
    const messages = Object.fromEntries(Array.from({ length: MAX_UNITS + 3 }, (_, i) => [`v-${i}`, {}]));
    const fake = fakeBraze({
      stepMs: 0,
      respond: (endpoint) => (endpoint === "/campaigns/details" ? { messages } : okUnit(endpoint))
    });
    const result = await auditBrazeTranslations({ config, campaigns: [{ campaign_id: "camp-1" }], now: fake.now, get: fake.get });
    assert.equal(result.basis.messages_read, MAX_UNITS);
    assert.equal(result.basis.messages_dropped_by_cap, 3);
    assert.deepEqual(result.not_read.map((n) => n.message_variation_id), [`v-${MAX_UNITS}`, `v-${MAX_UNITS + 1}`, `v-${MAX_UNITS + 2}`]);
    assert.ok(result.not_read.every((n) => n.reason === "unit_cap"));
    assert.equal(result.objects[0].verdict, "unverified");
    assert.equal(result.status, "partial");
  });
});

// brazeGet used to interpolate Braze's error objects straight into the
// message, so a translation 400 read "[object Object]" and the audit
// could not tell "not multi-language" from a bad id.
describe("brazeErrorText", () => {
  test("renders Braze error objects as readable text, never [object Object]", async () => {
    const { brazeErrorText } = await import("../../server/braze-api.js");
    assert.equal(brazeErrorText("plain"), "plain");
    assert.equal(
      brazeErrorText({ type: "invalid_request", message: "This message does not use multi-language" }),
      "invalid_request: This message does not use multi-language",
    );
    assert.equal(brazeErrorText({ code: 7 }), '{"code":7}');
    assert.equal(brazeErrorText(undefined), undefined);
    assert.ok(!/\[object Object\]/.test(brazeErrorText({ nested: { a: 1 } })));
  });
});
