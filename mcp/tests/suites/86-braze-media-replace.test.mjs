/**
 * orbit_replace_braze_image suite.
 *
 * PUT /media_library/replace_file swaps the file behind an existing asset and
 * keeps its id and URL, so every message that references the URL changes on
 * its next send. That makes it a write with a wide blast radius, and the tool
 * is built around three promises this suite pins:
 *
 *   1. Without confirm: true nothing reaches Braze. The dry run validates the
 *      inputs and reports exactly what would be replaced.
 *   2. Bad inputs (wrong file type, oversize file, extension that cannot
 *      match the existing asset) are refused locally, before any call.
 *   3. A 401/403 is a reported "skipped" finding naming the permission, never
 *      a thrown error.
 *
 * Imports the module directly against the in-process mock server; no network.
 */

import { test, describe, before, after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import { createServer } from "node:http";

import { startMockApiServer } from "../harness/mock-api-server.mjs";
import { getBreaker } from "../../server/orbit-resilience.js";
import {
  MAX_REPLACE_LOCAL_BYTES,
  REPLACE_PERMISSION,
  TOOL,
  registerBrazeMediaReplaceTools,
  replaceBrazeImage
} from "../../server/braze-media-replace.js";

const ENDPOINT = "/media_library/replace_file";
const PNG_BYTES = Buffer.from(
  "89504e470d0a1a0a0000000d4948445200000001000000010806000000" +
    "1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082",
  "hex"
);

let mock;
let config;
let tmpDir;
let pngPath;

before(async () => {
  mock = await startMockApiServer();
  config = {
    brazeApiKey: mock.env.ORBIT_BRAZE_API_KEY,
    brazeRestEndpoint: mock.env.ORBIT_BRAZE_REST_ENDPOINT
  };
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "orbit-replace-"));
  pngPath = path.join(tmpDir, "hero.png");
  fs.writeFileSync(pngPath, PNG_BYTES);
});

after(async () => {
  if (mock) await mock.close();
  if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
});

function replaceCalls() {
  return mock.getRequests().filter((r) => r.path === ENDPOINT);
}

function successBody() {
  return {
    info: "Asset file updated successfully.",
    new_image_asset: { name: "hero.png", size: PNG_BYTES.length, url: "https://cdn.braze.test/hero.png", ext: "png" }
  };
}

describe("orbit_replace_braze_image: dry run", () => {
  test("default call validates and reports the plan without calling Braze", async () => {
    mock.resetResponses();
    mock.clearRequests();
    const result = await replaceBrazeImage({
      config,
      assetId: "asset-123",
      filePath: pngPath,
      currentAssetUrl: "https://cdn.braze.test/hero.png"
    });
    assert.equal(result.status, "dry_run");
    assert.equal(result.would_replace.asset_id, "asset-123");
    assert.equal(result.would_replace.replacement.source, "file");
    assert.equal(result.would_replace.replacement.bytes, PNG_BYTES.length);
    assert.equal(result.would_replace.replacement.extension, "png");
    assert.equal(result.would_replace.extension_check, "match");
    assert.match(result.effect, /keeps its id and URL/);
    assert.match(result.next_step, /confirm: true/);
    assert.equal(replaceCalls().length, 0, "a dry run must not reach Braze");
    assert.equal(mock.getRequests().length, 0, "a dry run must make no request at all");
  });

  test("dry run works with no Braze credentials and says what is missing", async () => {
    const result = await replaceBrazeImage({
      config: { brazeApiKey: null, brazeRestEndpoint: null },
      assetId: "asset-123",
      filePath: pngPath
    });
    assert.equal(result.status, "dry_run");
    assert.deepEqual(result.braze_setup.missing, ["braze_api_key", "braze_rest_endpoint"]);
  });

  test("confirm: false is the same as omitting it", async () => {
    mock.clearRequests();
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: false });
    assert.equal(result.status, "dry_run");
    assert.equal(replaceCalls().length, 0);
  });

  test("no current_asset_url: extension check is reported as unchecked", async () => {
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath });
    assert.equal(result.would_replace.extension_check, "unchecked");
    assert.ok(result.warnings.some((w) => /to match the existing asset exactly/.test(w)));
  });
});

describe("orbit_replace_braze_image: confirm path", () => {
  test("local file goes as multipart with asset_id and asset_file", async () => {
    mock.resetResponses();
    mock.setResponse("PUT", ENDPOINT, successBody());
    mock.clearRequests();
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
    assert.equal(result.status, "ok", JSON.stringify(result));
    assert.equal(result.asset_id, "asset-123");
    assert.equal(result.url, "https://cdn.braze.test/hero.png");
    assert.equal(result.ext, "png");
    assert.match(result.effect, /next send/);

    const calls = replaceCalls();
    assert.equal(calls.length, 1);
    assert.equal(calls[0].method, "PUT");
    assert.match(calls[0].headers["content-type"], /^multipart\/form-data/);
    assert.match(String(calls[0].body), /name="asset_id"\r\n\r\nasset-123/);
    assert.match(String(calls[0].body), /name="asset_file"; filename="hero.png"/);
    assert.equal(calls[0].headers.authorization, `Bearer ${config.brazeApiKey}`);
  });

  test("result never echoes the API key", async () => {
    mock.resetResponses();
    mock.setResponse("PUT", ENDPOINT, successBody());
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
    assert.ok(!JSON.stringify(result).includes(config.brazeApiKey));
  });

  test("confirm with no credentials returns needs_setup and makes no call", async () => {
    mock.clearRequests();
    const result = await replaceBrazeImage({
      config: { brazeApiKey: null, brazeRestEndpoint: null },
      assetId: "asset-123",
      filePath: pngPath,
      confirm: true
    });
    assert.equal(result.status, "needs_setup");
    assert.equal(replaceCalls().length, 0);
  });

  test("Braze processing error surfaces its error_code and meta", async () => {
    mock.resetResponses();
    mock.setResponse("PUT", ENDPOINT, {
      status: 400,
      body: {
        message: "Extension mismatch",
        error_code: "EXTENSION_MISMATCH",
        meta: { expected_extension: "jpg", received_extension: "png" }
      }
    });
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
    assert.equal(result.status, "failed");
    assert.equal(result.error_code, "EXTENSION_MISMATCH");
    assert.equal(result.meta.expected_extension, "jpg");
  });

  test("unknown asset id is reported as not_found", async () => {
    mock.resetResponses();
    mock.setResponse("PUT", ENDPOINT, {
      status: 404,
      body: { message: "Asset not found", error_code: "ASSET_NOT_FOUND", meta: { asset_id: "nope" } }
    });
    const result = await replaceBrazeImage({ config, assetId: "nope", filePath: pngPath, confirm: true });
    assert.equal(result.status, "not_found");
    assert.equal(result.error_code, "ASSET_NOT_FOUND");
  });
});

describe("orbit_replace_braze_image: missing permission", () => {
  for (const status of [401, 403]) {
    test(`${status} becomes a skipped finding naming ${REPLACE_PERMISSION}, not a throw`, async () => {
      mock.resetResponses();
      mock.setResponse("PUT", ENDPOINT, { status, body: { message: "Insufficient permissions" } });
      const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
      assert.equal(result.status, "skipped");
      assert.equal(result.required_permission, "media_library.replace");
      assert.equal(result.finding, "skipped: needs API permission media_library.replace");
    });
  }
});

describe("orbit_replace_braze_image: refused inputs", () => {
  test("non-image local file is refused before it is read", async () => {
    const txt = path.join(tmpDir, "notes.txt");
    fs.writeFileSync(txt, "secret");
    mock.clearRequests();
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: txt, confirm: true });
    assert.equal(result.status, "unsupported_file_type");
    assert.equal(replaceCalls().length, 0);
  });

  test("image type Braze does not accept (.bmp) is refused", async () => {
    const bmp = path.join(tmpDir, "old.bmp");
    fs.writeFileSync(bmp, "BM");
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: bmp });
    assert.equal(result.status, "unsupported_file_type");
  });

  test("a .png symlink pointing at a non-image file is refused", async () => {
    const secret = path.join(tmpDir, "id_rsa");
    fs.writeFileSync(secret, "-----BEGIN KEY-----");
    const link = path.join(tmpDir, "innocent.png");
    fs.symlinkSync(secret, link);
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: link, confirm: true });
    assert.equal(result.status, "unsupported_file_type");
  });

  test("oversize file is refused with the cap in the message", async () => {
    const big = path.join(tmpDir, "big.png");
    fs.writeFileSync(big, Buffer.alloc(MAX_REPLACE_LOCAL_BYTES + 1));
    mock.clearRequests();
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: big, confirm: true });
    assert.equal(result.status, "file_too_large");
    assert.match(result.error, /4096 KB/);
    assert.equal(replaceCalls().length, 0);
  });

  test("missing file is reported, not thrown", async () => {
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: path.join(tmpDir, "gone.png") });
    assert.equal(result.status, "file_not_found");
  });

  test("extension that cannot match the existing asset is refused", async () => {
    mock.clearRequests();
    const result = await replaceBrazeImage({
      config,
      assetId: "asset-123",
      filePath: pngPath,
      currentAssetUrl: "https://cdn.braze.test/hero.jpg",
      confirm: true
    });
    assert.equal(result.status, "extension_mismatch");
    assert.equal(replaceCalls().length, 0);
  });

  test("a URL passed as asset_id is refused with a pointer to the id", async () => {
    const result = await replaceBrazeImage({ config, assetId: "https://cdn.braze.test/hero.png", filePath: pngPath });
    assert.equal(result.status, "invalid_input");
    assert.match(result.error, /asset id/);
  });

  test("both or neither replacement source is refused", async () => {
    const both = await replaceBrazeImage({ config, assetId: "a", filePath: pngPath, assetUrl: "https://example.com/x.png" });
    assert.equal(both.status, "invalid_input");
    const neither = await replaceBrazeImage({ config, assetId: "a" });
    assert.equal(neither.status, "invalid_input");
  });

  test("non-https or private replacement URL is refused", async () => {
    const http = await replaceBrazeImage({ config, assetId: "a", assetUrl: "http://example.com/x.png" });
    assert.equal(http.status, "invalid_input");
    const priv = await replaceBrazeImage({ config, assetId: "a", assetUrl: "https://127.0.0.1/x.png" });
    assert.equal(priv.status, "invalid_input");
  });
});

describe("orbit_replace_braze_image: registration", () => {
  test("registers one tool whose schema defaults to a dry run", () => {
    const registered = [];
    registerBrazeMediaReplaceTools({
      registerToolSafe: (name, def, handler) => registered.push({ name, def, handler }),
      makeResponse: (x) => x,
      config
    });
    assert.equal(registered.length, 1);
    assert.equal(registered[0].name, "orbit_replace_braze_image");
    assert.equal(TOOL.name, "orbit_replace_braze_image");
    assert.ok(registered[0].def.inputSchema.confirm);
    assert.ok(!/\u2014/.test(TOOL.description), "no em dashes in customer-facing copy");
  });

  test("handler maps snake_case args and stays a dry run by default", async () => {
    let handler;
    registerBrazeMediaReplaceTools({
      registerToolSafe: (_n, _d, h) => { handler = h; },
      makeResponse: (x) => x,
      config
    });
    mock.clearRequests();
    const result = await handler({ asset_id: "asset-123", file_path: pngPath });
    assert.equal(result.status, "dry_run");
    assert.equal(replaceCalls().length, 0);
  });
});

describe("orbit_replace_braze_image: ambiguous and refused outcomes", () => {
  test("dry run says already-delivered messages change too, and to keep a copy", async () => {
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath });
    assert.equal(result.status, "dry_run");
    assert.match(result.effect, /already delivered show the new image/);
    assert.match(result.effect, /keeps no copy of the old file/);
    assert.equal(/\u2014/.test(result.effect), false);
  });

  test("a 5xx is attempted exactly once and returns replaced: null", async () => {
    getBreaker("braze").recordSuccess();
    mock.resetResponses();
    mock.clearRequests();
    mock.setResponse("PUT", ENDPOINT, { status: 502, body: { message: "Bad gateway" } });
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
    getBreaker("braze").recordSuccess();
    assert.equal(replaceCalls().length, 1, "the PUT is never retried");
    assert.equal(result.status, "outcome_unknown");
    assert.equal(result.replaced, null);
    assert.equal(result.safe_to_retry, false);
    assert.match(result.message, /Braze Media Library/);
    assert.doesNotMatch(result.message, /safe to retry/i);
  });

  test("a dropped connection is attempted exactly once and returns replaced: null", async () => {
    getBreaker("braze").recordSuccess();
    let hits = 0;
    const server = createServer((req) => {
      hits += 1;
      req.resume();
      req.on("end", () => req.socket.destroy());
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    try {
      const dropConfig = { brazeApiKey: "mock-braze-key", brazeRestEndpoint: `http://127.0.0.1:${server.address().port}` };
      const result = await replaceBrazeImage({ config: dropConfig, assetId: "asset-123", filePath: pngPath, confirm: true });
      assert.equal(hits, 1, "the PUT is never retried");
      assert.equal(result.status, "outcome_unknown");
      assert.equal(result.replaced, null);
    } finally {
      getBreaker("braze").recordSuccess();
      await new Promise((resolve) => server.close(resolve));
    }
  });

  test("a 400 is a definite refusal: replaced: false", async () => {
    mock.resetResponses();
    mock.clearRequests();
    mock.setResponse("PUT", ENDPOINT, { status: 400, body: { message: "asset_file is invalid" } });
    const result = await replaceBrazeImage({ config, assetId: "asset-123", filePath: pngPath, confirm: true });
    assert.equal(replaceCalls().length, 1);
    assert.equal(result.status, "failed");
    assert.equal(result.replaced, false);
  });
});
