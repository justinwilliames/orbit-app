/**
 * Braze catalog reference suite.
 *
 * orbit_validate_braze_catalog_refs reads Liquid the way Braze renders it and
 * checks every catalog it names against GET /catalogs. The parser half is pure
 * and pinned first: whitespace control, raw and comment blocks, ids given as
 * Liquid variables, and field access through items[N], items.first, loop
 * variables and assigned aliases. The handler half runs against the mock
 * server: a passing template, a failing one, and a key without catalogs.get
 * that must come back as a skipped check, never a thrown error.
 */

import { test, describe, before, after } from "node:test";
import assert from "node:assert/strict";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import {
  scanLiquid,
  extractCatalogUsage,
  validateBrazeCatalogRefs,
  TOOL,
  handle
} from "../../server/braze-catalogs.js";

const CATALOGS = {
  catalogs: [
    {
      name: "restaurants",
      description: "My Restaurants",
      fields: [
        { name: "id", type: "string" },
        { name: "Name", type: "string" },
        { name: "City", type: "string" },
        { name: "Rating", type: "number" }
      ],
      num_items: 10
    },
    {
      name: "games",
      fields: [
        { name: "id", type: "string" },
        { name: "title", type: "string" },
        { name: "price", type: "number" }
      ],
      num_items: 3
    }
  ],
  message: "success"
};

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

describe("Braze catalog refs: scanner", () => {
  test("tags and outputs are emitted in order with offsets", () => {
    const { tokens } = scanLiquid("a {% catalog_items games 1 %} b {{ items[0].title }}");
    assert.equal(tokens.length, 2);
    assert.equal(tokens[0].kind, "tag");
    assert.equal(tokens[0].name, "catalog_items");
    assert.equal(tokens[0].offset, 2);
    assert.equal(tokens[1].kind, "output");
  });

  test("whitespace control dashes are stripped from tag names", () => {
    const { tokens } = scanLiquid("{%- catalog_items games 1 -%}{{- items[0].title -}}");
    assert.equal(tokens[0].name, "catalog_items");
    assert.equal(tokens[0].markup, "games 1");
    assert.equal(tokens[1].markup, "items[0].title");
  });

  test("a {{ }} inside a tag does not split the tag", () => {
    const { tokens } = scanLiquid("{% catalog_items games {{custom_attribute.${fav}}} %}");
    assert.equal(tokens.length, 1);
    assert.equal(tokens[0].name, "catalog_items");
  });

  test("raw blocks are skipped whole", () => {
    const { tokens } = scanLiquid("{% raw %}{% catalog_items nope 1 %}{{ items[0].x }}{% endraw %}{{ ok }}");
    assert.equal(tokens.length, 1);
    assert.equal(tokens[0].markup, "ok");
  });

  test("comment blocks are skipped, nested comments included", () => {
    const src = "{%- comment -%}{% comment %}x{% endcomment %}{% catalog_items nope 1 %}{%- endcomment -%}{{ ok }}";
    const { tokens } = scanLiquid(src);
    assert.equal(tokens.length, 1);
    assert.equal(tokens[0].markup, "ok");
  });

  test("inline # comments are skipped", () => {
    const { tokens } = scanLiquid("{% # catalog_items nope 1 %}{{ ok }}");
    assert.equal(tokens.length, 1);
  });

  test("an unclosed tag is reported, not thrown", () => {
    const { tokens, problems } = scanLiquid("{{ ok }} {% catalog_items games 1 ");
    assert.equal(tokens.length, 1);
    assert.equal(problems[0].type, "unclosed_tag");
  });
});

// ---------------------------------------------------------------------------
// Usage extraction
// ---------------------------------------------------------------------------

describe("Braze catalog refs: usage extraction", () => {
  test("catalog_items with literal ids", () => {
    const u = extractCatalogUsage("{% catalog_items games 1234 1235 %}");
    assert.equal(u.tags.length, 1);
    assert.equal(u.tags[0].catalog, "games");
    assert.deepEqual(u.tags[0].item_ids, ["1234", "1235"]);
    assert.equal(u.dynamic.length, 0);
  });

  test("an id given as a Liquid variable is dynamic, not an error", () => {
    const u = extractCatalogUsage("{% catalog_items games {{ custom_attribute.${fav_game} }} %}");
    assert.equal(u.tags[0].catalog, "games");
    assert.equal(u.dynamic.length, 1);
    assert.equal(u.dynamic[0].type, "dynamic_item_id");
  });

  test("a catalog name given as a variable is dynamic", () => {
    const u = extractCatalogUsage("{% catalog_items {{ cat }} 1 %}{{ items[0].title }}");
    assert.equal(u.tags[0].catalog, null);
    assert.equal(u.dynamic[0].type, "dynamic_catalog_name");
    assert.equal(u.fields[0].catalog, null);
  });

  test("catalog_selection_items records the selection", () => {
    const u = extractCatalogUsage("{% catalog_selection_items games top_sellers %}");
    assert.equal(u.tags[0].selection, "top_sellers");
    assert.equal(u.tags[0].tag, "catalog_selection_items");
  });

  test("field access through items[0], items.first and bracket keys", () => {
    const u = extractCatalogUsage(
      "{% catalog_items games 1 %}{{ items[0].title }} {{ items.first.price | money }} {{ items[1]['id'] }}"
    );
    assert.deepEqual(u.fields.map((f) => f.field), ["title", "price", "id"]);
    assert.ok(u.fields.every((f) => f.catalog === "games"));
  });

  test("loop variables bind to the catalog and unbind at endfor", () => {
    const u = extractCatalogUsage(
      "{% catalog_items games 1 2 %}{% for g in items %}{{ g.title }}{% endfor %}{{ g.price }}"
    );
    assert.deepEqual(u.fields.map((f) => f.field), ["title"]);
  });

  test("assigned aliases bind to the catalog", () => {
    const u = extractCatalogUsage(
      "{% catalog_items games 1 %}{% assign game = items[0] %}{% if game.price > 10 %}{{ game.title }}{% endif %}"
    );
    assert.deepEqual(u.fields.map((f) => f.field), ["price", "title"]);
  });

  test("items rebinds to the most recent catalog tag", () => {
    const u = extractCatalogUsage(
      "{% catalog_items games 1 %}{{ items[0].title }}{% catalog_items restaurants 9 %}{{ items[0].City }}"
    );
    assert.deepEqual(u.fields.map((f) => [f.catalog, f.field]), [["games", "title"], ["restaurants", "City"]]);
  });

  test("a dynamic field key is reported as dynamic", () => {
    const u = extractCatalogUsage("{% catalog_items games 1 %}{{ items[0][key] }}");
    assert.equal(u.fields.length, 0);
    assert.equal(u.dynamic[0].type, "dynamic_field");
  });

  test("items.size and bare items are not field reads", () => {
    const u = extractCatalogUsage("{% catalog_items games 1 %}{{ items.size }}{{ items | size }}");
    assert.equal(u.fields.length, 0);
    assert.equal(u.invalid.length, 0);
  });

  test("a field read on items without an index is invalid", () => {
    const u = extractCatalogUsage("{% catalog_items games 1 %}{{ items.title }}");
    assert.equal(u.invalid[0].type, "field_on_items_without_index");
  });

  test("items used before any catalog tag is a warning", () => {
    const u = extractCatalogUsage("{{ items[0].title }}");
    assert.equal(u.warnings[0].type, "items_without_catalog_tag");
  });

  test("the word items inside a string literal is not a reference", () => {
    const u = extractCatalogUsage("{% catalog_items games 1 %}{{ \"items.title\" }}");
    assert.equal(u.invalid.length, 0);
  });

  test("locations carry line and column", () => {
    const u = extractCatalogUsage("line one\n  {% catalog_items games 1 %}\n{{ items[0].title }}");
    assert.equal(u.tags[0].line, 2);
    assert.equal(u.tags[0].column, 3);
    assert.equal(u.fields[0].line, 3);
  });

  test("catalog tags inside raw and comment are ignored", () => {
    const u = extractCatalogUsage("{% raw %}{% catalog_items nope 1 %}{% endraw %}{% comment %}{% catalog_items nope 2 %}{% endcomment %}");
    assert.equal(u.tags.length, 0);
  });
});

// ---------------------------------------------------------------------------
// Handler against the mock server
// ---------------------------------------------------------------------------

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

describe("Braze catalog refs: handler", () => {
  test("known catalog and fields pass", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items games 1 %}{{ items[0].title }} {{ items[0].price }}"
    });
    assert.equal(out.verdict, "pass");
    assert.equal(out.summary.catalog_tags, 1);
    assert.equal(out.unknown_fields.length, 0);
  });

  test("unknown catalog, unknown field and near-miss suggestion fail", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items gamez 1 %}{{ items[0].title }}\n{% catalog_items restaurants 2 %}{{ items[0].city }}"
    });
    assert.equal(out.verdict, "fail");
    assert.equal(out.unknown_catalogs.length, 1);
    assert.equal(out.unknown_catalogs[0].catalog, "gamez");
    assert.equal(out.unknown_catalogs[0].did_you_mean, "games");
    // A field on a catalog that does not exist is not double-reported.
    assert.equal(out.unknown_fields.length, 1);
    assert.equal(out.unknown_fields[0].field, "city");
    assert.equal(out.unknown_fields[0].did_you_mean, "City");
    assert.equal(out.unknown_fields[0].line, 2);
  });

  test("selections cannot be listed through the API, so they are reported as unverifiable", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_selection_items games top_sellers %}{{ items[0].title }}"
    });
    assert.equal(out.verdict, "pass");
    assert.equal(out.unverifiable_selections.length, 1);
  });

  test("selections are checked when the catalog listing carries them", async () => {
    mock.resetResponses();
    const withSelections = structuredClone(CATALOGS);
    withSelections.catalogs[1].selections = [{ name: "top_sellers" }];
    mock.setResponse("GET", "/catalogs", withSelections);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_selection_items games top_seller %}"
    });
    assert.equal(out.verdict, "fail");
    assert.equal(out.unknown_selections[0].selection, "top_seller");
    assert.equal(out.unknown_selections[0].did_you_mean, "top_sellers");
  });

  test("a key without catalogs.get is a skipped check, not an error", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", { status: 401, body: { message: "You do not have access to this resource" } });
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items games 1 %}{{ items[0].title }}"
    });
    assert.equal(out.verdict, "unverified");
    assert.equal(out.skipped[0].permission, "catalogs.get");
    assert.match(out.skipped[0].reason, /needs API permission catalogs\.get/);
    assert.equal(out.field_references[0].status, "unchecked");
  });

  test("email templates and content blocks are fetched and scanned per field", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    // Wrapped in { status, body }: the mock reads a bare object carrying a
    // `body` key as that wrapper, and a template's body is exactly that key.
    mock.setResponse("GET", "/templates/email/info", {
      status: 200,
      body: {
        subject: "{% catalog_items games 1 %}{{ items[0].title }}",
        body: "<p>\n{% catalog_items games 1 %}{{ items[0].colour }}</p>",
        message: "success"
      }
    });
    mock.setResponse("GET", "/content_blocks/info", {
      content: "{% catalog_items restaurants 1 %}{{ items[0].Name }}",
      message: "success"
    });
    mock.clearRequests();
    const out = await validateBrazeCatalogRefs({
      config,
      emailTemplateIds: ["tmpl-1"],
      contentBlockIds: ["cb-1"]
    });
    assert.equal(out.verdict, "fail");
    assert.deepEqual(out.sources.map((s) => s.source).sort(), [
      "content_block:cb-1",
      "email_template:tmpl-1.body",
      "email_template:tmpl-1.subject"
    ]);
    assert.equal(out.unknown_fields[0].source, "email_template:tmpl-1.body");
    assert.equal(out.unknown_fields[0].line, 2);
    const paths = mock.getRequests().map((r) => r.path);
    assert.ok(paths.includes("/templates/email/info"));
    assert.ok(paths.includes("/content_blocks/info"));
  });

  test("a template the key cannot read is skipped with its permission name", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    mock.setResponse("GET", "/templates/email/info", { status: 403, body: { message: "forbidden" } });
    const out = await validateBrazeCatalogRefs({ config, emailTemplateIds: ["tmpl-1"] });
    assert.equal(out.verdict, "unverified");
    assert.equal(out.skipped[0].permission, "templates.email.info");
  });

  test("pasted content still parses with no Braze credentials", async () => {
    const out = await validateBrazeCatalogRefs({
      config: {},
      content: "{% catalog_items games 1 %}{{ items[0].title }}"
    });
    assert.equal(out.verdict, "unverified");
    assert.equal(out.summary.catalog_tags, 1);
    assert.equal(out.skipped[0].type, "braze_not_configured");
  });

  test("content with no catalog usage says so", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({ config, content: "<p>Hello {{ first_name }}</p>" });
    assert.equal(out.verdict, "no_catalog_references");
  });

  test("handle with no input asks for some", async () => {
    const out = await handle({}, { config });
    assert.equal(out.status, "needs_inputs");
  });

  // -------------------------------------------------------------------------
  // Control flow: a read can be bound to more than one catalog tag
  // -------------------------------------------------------------------------

  test("if/else binding different catalogs: a field missing from one branch fails", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% if flag %}{% catalog_items restaurants 1 %}{% else %}{% catalog_items games 2 %}{% endif %}{{ items[0].price }}"
    });
    assert.equal(out.verdict, "fail");
    assert.equal(out.fields_missing_in_some_branches.length, 1);
    const f = out.fields_missing_in_some_branches[0];
    assert.equal(f.field, "price");
    assert.deepEqual(f.missing_from, ["restaurants"]);
    assert.deepEqual(f.possible_catalogs.sort(), ["games", "restaurants"]);
    assert.equal(out.field_references[0].status, "missing_in_some_branches");
  });

  test("if/else binding different catalogs: a field in both passes", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% if flag %}{% catalog_items restaurants 1 %}{% else %}{% catalog_items games 2 %}{% endif %}{{ items[0].id }}"
    });
    assert.equal(out.verdict, "pass");
  });

  test("a catalog tag in one branch only: the read may see the earlier binding", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items games 1 %}{% if flag %}{% catalog_items restaurants 2 %}{% endif %}{{ items[0].title }}"
    });
    assert.equal(out.verdict, "fail");
    assert.deepEqual(out.fields_missing_in_some_branches[0].missing_from, ["restaurants"]);
  });

  test("a catalog tag in one branch with nothing before it: the read may render empty", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% if flag %}{% catalog_items games 2 %}{% endif %}{{ items[0].title }}"
    });
    assert.notEqual(out.verdict, "pass");
    assert.ok(out.warnings.some((w) => w.type === "possibly_unbound"));
  });

  test("a for loop that may run zero times does not guarantee its catalog tag ran", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items restaurants 1 %}{% for x in list %}{% catalog_items games 2 %}{% endfor %}{{ items[0].price }}"
    });
    assert.equal(out.verdict, "fail");
    assert.deepEqual(out.fields_missing_in_some_branches[0].missing_from, ["restaurants"]);
  });

  test("connected_content :save unbinds the name it saves to", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items games 1 %}{{ items[0].title }}{% connected_content https://example.com/api :save items %}{{ items[0].anything }}"
    });
    assert.equal(out.verdict, "pass");
    assert.equal(out.unknown_fields.length, 0);
    assert.equal(out.summary.field_reads, 1);
  });

  test("a {% liquid %} tag is read statement by statement", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% liquid\n  catalog_items games 1\n  assign g = items[0]\n  echo g.colour\n%}"
    });
    assert.equal(out.verdict, "fail");
    assert.equal(out.summary.catalog_tags, 1);
    assert.equal(out.unknown_fields[0].field, "colour");
    assert.equal(out.unknown_fields[0].line, 4);
  });

  test("a {% liquid %} line that cannot be parsed prevents a pass", async () => {
    mock.resetResponses();
    mock.setResponse("GET", "/catalogs", CATALOGS);
    const out = await validateBrazeCatalogRefs({
      config,
      content: "{% catalog_items games 1 %}{{ items[0].title }}{% liquid\n  assign x = {{ items[0].price }}\n%}"
    });
    assert.equal(out.verdict, "unverified");
    assert.ok(out.warnings.some((w) => w.type === "liquid_tag_unparsed"));
  });

  test("the tool descriptor is named and carries no em dash", () => {
    assert.equal(TOOL.name, "orbit_validate_braze_catalog_refs");
    assert.ok(!TOOL.description.includes(String.fromCharCode(0x2014)));
  });
});
