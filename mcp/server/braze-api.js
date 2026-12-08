/**
 * Shared Braze REST API helpers for read and write operations.
 *
 * This module provides a unified interface for calling the Braze API.
 * It is used by braze-read.js, braze-performance.js, braze-template-master.js,
 * and braze-canvas.js. The existing braze-sync.js retains its own private
 * callBrazeApi to avoid breaking changes.
 */

import { validateBrazeEndpoint } from "./config.js";
import { safeParseJson } from "./utils.js";
import { fetchWithRetry, getBreaker } from "./orbit-resilience.js";

const BRAZE_BREAKER = getBreaker("braze");

// Promise-chain rate limiter. Guarantees a minimum gap between Braze
// API calls even under concurrent awaiters. Previous implementation
// used a bare _lastCallTime module variable, which two concurrent
// awaiters could both read before either wrote, silently bypassing
// the limit. The chain below serialises strictly: each new caller
// awaits the previous slot before picking its own timestamp.
const MIN_CALL_GAP_MS = 150;
let _rateLimitChain = Promise.resolve();
function rateLimit() {
  const next = _rateLimitChain.then(async () => {
    await new Promise((resolve) => setTimeout(resolve, MIN_CALL_GAP_MS));
  });
  // Swallow rejection propagation so one slot's error doesn't break the chain.
  _rateLimitChain = next.catch(() => {});
  return next;
}

const BRAZE_API_TIMEOUT_MS = 20_000;

/**
 * Validate that Braze credentials are configured.
 * Returns null if valid, or an error response object if not.
 */
export function validateBrazeSetup(config) {
  if (!config.brazeApiKey || !config.brazeRestEndpoint) {
    return {
      status: "needs_setup",
      missing: [
        ...(!config.brazeApiKey ? ["braze_api_key"] : []),
        ...(!config.brazeRestEndpoint ? ["braze_rest_endpoint"] : [])
      ],
      message:
        "Set Braze API credentials before using this feature. Configure braze_api_key and braze_rest_endpoint in your Orbit settings."
    };
  }

  const endpointError = validateBrazeEndpoint(config.brazeRestEndpoint);
  if (endpointError) {
    return {
      status: "needs_setup",
      missing: ["braze_rest_endpoint"],
      message: endpointError
    };
  }

  return null;
}

/**
 * Braze puts error detail either as strings or as objects (e.g.
 * `{ type, message }` on the translation endpoints). Interpolating an
 * object gave "[object Object]", which hid exactly the message callers
 * branch on (such as "this message does not use multi-language").
 */
export function brazeErrorText(err) {
  if (err == null) return undefined;
  if (typeof err === "string") return err;
  if (typeof err === "object") {
    const parts = [err.type, err.message ?? err.error ?? err.description].filter((v) => typeof v === "string" && v);
    if (parts.length) return parts.join(": ");
    try { return JSON.stringify(err); } catch { return String(err); }
  }
  return String(err);
}

/**
 * Make a GET request to the Braze REST API with retry + circuit breaker.
 * Transient failures (5xx, network, timeout) retry up to 3 times with
 * 300ms / 600ms / 1.2s backoff. A circuit breaker opens after 3
 * consecutive failures to protect Braze (and Orbit) during outages.
 */
export async function brazeGet({ config, endpoint, params = {} }) {
  await rateLimit();
  const baseUrl = config.brazeRestEndpoint.replace(/\/+$/g, "");
  const url = new URL(`${baseUrl}${endpoint}`);
  for (const [key, value] of Object.entries(params)) {
    if (value != null && value !== "") {
      url.searchParams.set(key, String(value));
    }
  }

  const response = await fetchWithRetry(
    url.toString(),
    {
      method: "GET",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${config.brazeApiKey}`
      }
    },
    { timeoutMs: BRAZE_API_TIMEOUT_MS, breaker: BRAZE_BREAKER }
  );

  const text = await response.text();
  const parsed = safeParseJson(text, { message: text });
  if (!response.ok) {
    const brazeMsg = parsed?.message ?? brazeErrorText(parsed?.errors?.[0]) ?? text;
    throw new Error(`Braze API ${response.status} on GET ${endpoint}: ${brazeMsg}`);
  }
  // Defensive: Braze occasionally returns 2xx with a non-empty errors array
  // (e.g. partial success, invalid field values). Surface these so callers
  // are not silently holding a failed result.
  if (Array.isArray(parsed?.errors) && parsed.errors.length > 0) {
    throw new Error(`Braze API 2xx but errors on GET ${endpoint}: ${parsed.errors.map(brazeErrorText).join("; ")}`);
  }
  return parsed;
}

/**
 * Make a POST request to the Braze REST API with retry + circuit breaker.
 */
export async function brazePost({ config, endpoint, body = {}, idempotent }) {
  await rateLimit();
  const url = `${config.brazeRestEndpoint.replace(/\/+$/g, "")}${endpoint}`;

  // POST creates are NOT idempotent: retrying after the server already committed
  // (e.g. the response timed out mid-flight) silently creates a DUPLICATE, and
  // Braze allows duplicate names so it goes unnoticed. Default any /create
  // endpoint to no-retry; a caller can override via `idempotent: true` when the
  // endpoint is genuinely safe to replay.
  const allowRetry = idempotent ?? !endpoint.endsWith("/create");

  const response = await fetchWithRetry(
    url,
    {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${config.brazeApiKey}`
      },
      body: JSON.stringify(body)
    },
    { timeoutMs: BRAZE_API_TIMEOUT_MS, breaker: BRAZE_BREAKER, ...(allowRetry ? {} : { retries: 0 }) }
  );

  const text = await response.text();
  const parsed = safeParseJson(text, { message: text });
  if (!response.ok) {
    const brazeMsg = parsed?.message ?? brazeErrorText(parsed?.errors?.[0]) ?? text;
    const err = new Error(`Braze API ${response.status} on POST ${endpoint}: ${brazeMsg}`);
    // Carry the status structurally. Callers that need to tell a permission
    // refusal from a bad request were re-parsing it out of the message string,
    // which breaks the moment the wording changes.
    err.status = response.status;
    throw err;
  }
  // Defensive: Braze occasionally returns 2xx with a non-empty errors array.
  if (Array.isArray(parsed?.errors) && parsed.errors.length > 0) {
    throw new Error(`Braze API 2xx but errors on POST ${endpoint}: ${parsed.errors.map(brazeErrorText).join("; ")}`);
  }
  // Braze also returns 2xx with message !== "success" on some failures (invalid
  // key, partial failure). When a message field is present it MUST read
  // "success", or we treat the write as failed rather than silently reporting it
  // landed. Exempt /media_library/* — those responses signal success via
  // new_assets[].url (validated by the caller), not a "success" message, so a
  // blanket check here would false-positive on a good upload.
  if (
    typeof parsed?.message === "string" &&
    parsed.message !== "success" &&
    !endpoint.startsWith("/media_library/")
  ) {
    throw new Error(`Braze API 2xx but message="${parsed.message}" on POST ${endpoint}`);
  }
  return parsed;
}

/**
 * Upload a binary asset to the Braze media library.
 *
 * Braze's POST /media_library/create requires the file as a
 * multipart/form-data binary part named `asset_file` (with the filename and
 * Content-Type carried by the part itself) plus a `name` form field — NOT a
 * base64 string in a JSON body. Posting base64 in JSON (under any field name,
 * `asset_file` or `asset_file_base64`) is rejected with a misleading
 * "Either asset_url or asset_file must be provided" 400. Verified live against
 * rest.iad-07 (2026-05-29): JSON base64 → 400; multipart binary → 201 + CDN url.
 *
 * The remote-fetch path (asset_url) stays JSON via brazePost; only local
 * file / base64 uploads need this multipart helper.
 */
export async function brazeUploadAsset({ config, fileBuffer, fileName, contentType, name }) {
  await rateLimit();
  const url = `${config.brazeRestEndpoint.replace(/\/+$/g, "")}/media_library/create`;

  const form = new FormData();
  if (name) form.append("name", name);
  const blob = new Blob([fileBuffer], { type: contentType || "application/octet-stream" });
  form.append("asset_file", blob, fileName || "image.png");

  const response = await fetchWithRetry(
    url,
    {
      method: "POST",
      // No Content-Type header: fetch derives multipart/form-data + boundary
      // from the FormData body. Setting it manually would break the boundary.
      headers: { Authorization: `Bearer ${config.brazeApiKey}` },
      body: form
    },
    { timeoutMs: BRAZE_API_TIMEOUT_MS, breaker: BRAZE_BREAKER }
  );

  const text = await response.text();
  const parsed = safeParseJson(text, { message: text });
  if (!response.ok) {
    const brazeMsg = parsed?.message ?? brazeErrorText(parsed?.errors?.[0]) ?? text;
    throw new Error(`Braze API ${response.status} on POST /media_library/create: ${brazeMsg}`);
  }
  // Defensive: Braze occasionally returns 2xx with a non-empty errors array.
  if (Array.isArray(parsed?.errors) && parsed.errors.length > 0) {
    throw new Error(`Braze API 2xx but errors on POST /media_library/create: ${parsed.errors.map(brazeErrorText).join("; ")}`);
  }
  return parsed;
}

/**
 * Replace the file behind an existing Braze media library asset, keeping its
 * asset id and CDN URL. PUT /media_library/replace_file
 * (permission: media_library.replace, rate limit 100 requests per hour).
 *
 * Two body shapes, mutually exclusive per the Braze docs:
 *   · assetUrl   -> JSON { asset_id, asset_url }; Braze downloads the file.
 *   · fileBuffer -> multipart/form-data with an `asset_id` field and an
 *     `asset_file` binary part. The docs show the binary inside a JSON body,
 *     which cannot be expressed literally; /media_library/create rejects
 *     base64-in-JSON and accepts multipart (verified live, see
 *     brazeUploadAsset), so the replace call uses the same multipart form.
 *
 * On a non-2xx it throws an Error carrying `status`, plus Braze's
 * `error_code` and `meta` when the processing-error shape is returned, so the
 * caller can tell a missing permission from an extension mismatch without
 * re-parsing the message string.
 */
export async function brazeReplaceAsset({ config, assetId, assetUrl, fileBuffer, fileName, contentType }) {
  await rateLimit();
  const endpoint = "/media_library/replace_file";
  const url = `${config.brazeRestEndpoint.replace(/\/+$/g, "")}${endpoint}`;

  let init;
  if (assetUrl) {
    init = {
      method: "PUT",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${config.brazeApiKey}`
      },
      body: JSON.stringify({ asset_id: assetId, asset_url: assetUrl })
    };
  } else {
    const form = new FormData();
    form.append("asset_id", assetId);
    const blob = new Blob([fileBuffer], { type: contentType || "application/octet-stream" });
    form.append("asset_file", blob, fileName || "image.png");
    // No Content-Type header: fetch derives multipart/form-data + boundary.
    init = { method: "PUT", headers: { Authorization: `Bearer ${config.brazeApiKey}` }, body: form };
  }

  // No automatic retries: a replay after a committed-but-lost response is not
  // harmless (the caller cannot tell which attempt landed), and a retry loop
  // can outlive the tool deadline. The caller reports ambiguous failures.
  const response = await fetchWithRetry(url, init, { timeoutMs: BRAZE_API_TIMEOUT_MS, breaker: BRAZE_BREAKER, retries: 0 });

  const text = await response.text();
  const parsed = safeParseJson(text, { message: text });
  if (!response.ok) {
    const brazeMsg = parsed?.message ?? brazeErrorText(parsed?.errors?.[0]) ?? text;
    const err = new Error(`Braze API ${response.status} on PUT ${endpoint}: ${brazeMsg}`);
    err.status = response.status;
    if (typeof parsed?.error_code === "string") err.errorCode = parsed.error_code;
    if (parsed?.meta && typeof parsed.meta === "object") err.meta = parsed.meta;
    throw err;
  }
  if (Array.isArray(parsed?.errors) && parsed.errors.length > 0) {
    throw new Error(`Braze API 2xx but errors on PUT ${endpoint}: ${parsed.errors.map(brazeErrorText).join("; ")}`);
  }
  return parsed;
}

/**
 * Paginate through a Braze list endpoint. Three shapes, because Braze has
 * three:
 *
 *   · `next_cursor` in the response  -> passed back as `?cursor=`
 *   · `next_page` in the response    -> passed back as `?page=`
 *   · NOTHING in the response        -> `/campaigns/list`, `/canvas/list`,
 *     `/events/list` and `/segments/list` are 0-indexed `?page=` endpoints
 *     that advertise no continuation at all. You walk the pages until one
 *     comes back empty. Pass `walkPages: true` for those.
 *   · NOTHING in the response, and no `page` param either -> `/templates/email/list`
 *     and `/content_blocks/list` take `limit` (default 100, max 1000) and
 *     `offset`. You walk the offset until a page comes back short. Pass
 *     `walkOffset: true` for those. A bare call returns the first 100 and is
 *     indistinguishable from a complete read — which is how a collision check
 *     came to green-light a duplicate of a template that already existed.
 *
 * The third case is the dangerous one: a single un-paginated call to a
 * walk-pages endpoint returns page 0 and looks exactly like a complete read.
 * A conversion audit built on it accused a live event of not existing, and
 * reported `truncated: false` after seeing a third of the workspace.
 *
 * Returns `{ items, truncated, pages_fetched }`. `truncated` is true when
 * `maxPages` was hit with more data still available, so callers can
 * surface that in their response rather than silently returning partial
 * results.
 */
export async function brazePaginateList({ config, endpoint, params = {}, itemsKey, maxPages = 10, walkPages = false, walkOffset = false, pageSize = 1000 }) {
  const allItems = [];
  let nextToken = null;
  let nextTokenKey = null; // "page" or "cursor"
  let truncated = false;
  let pagesFetched = 0;

  if (walkOffset) {
    const limit = Number(params.limit) > 0 ? Number(params.limit) : pageSize;
    for (let page = 0; page < maxPages; page += 1) {
      const response = await brazeGet({
        config,
        endpoint,
        params: { ...params, limit, offset: page * limit }
      });
      const items = response[itemsKey] ?? [];
      pagesFetched = page + 1;
      allItems.push(...items);
      // A SHORT page is the only end-of-list signal these endpoints give.
      if (items.length < limit) return { items: allItems, truncated: false, pages_fetched: pagesFetched };
      if (page === maxPages - 1) truncated = true;
    }
    return { items: allItems, truncated, pages_fetched: pagesFetched };
  }

  if (walkPages) {
    for (let page = 0; page < maxPages; page += 1) {
      const response = await brazeGet({ config, endpoint, params: { ...params, page } });
      const items = response[itemsKey] ?? [];
      pagesFetched = page + 1;
      allItems.push(...items);
      if (items.length === 0) return { items: allItems, truncated: false, pages_fetched: pagesFetched };
      // Last allowed page came back non-empty: there may well be more, and
      // saying so is the difference between a partial read and a wrong one.
      if (page === maxPages - 1) truncated = true;
    }
    return { items: allItems, truncated, pages_fetched: pagesFetched };
  }

  for (let page = 1; page <= maxPages; page += 1) {
    const requestParams = { ...params };
    if (nextToken && nextTokenKey) requestParams[nextTokenKey] = nextToken;

    const response = await brazeGet({ config, endpoint, params: requestParams });
    const items = response[itemsKey] ?? [];
    allItems.push(...items);
    pagesFetched = page;

    if (response.next_cursor) {
      nextToken = response.next_cursor;
      nextTokenKey = "cursor";
    } else if (response.next_page) {
      nextToken = response.next_page;
      nextTokenKey = "page";
    } else {
      nextToken = null;
      break;
    }

    if (page === maxPages && nextToken) {
      truncated = true;
    }
  }

  return { items: allItems, truncated, pages_fetched: pagesFetched };
}

/**
 * Derive the Braze dashboard host from a REST API hostname. Braze's
 * convention is to mirror the cluster suffix between rest.<cluster> and
 * dashboard-<cluster>, so we can handle the mapping generically for any
 * current or future cluster instead of hard-coding each one.
 *
 * Examples:
 *   rest.iad-01.braze.com    -> dashboard-01.braze.com
 *   rest.iad-10.braze.com    -> dashboard-10.braze.com
 *   rest.eus-02.braze.eu     -> dashboard-02.braze.eu
 *   rest.au-01.braze.com     -> dashboard-01.braze.com
 *   rest.fra-01.braze.eu     -> dashboard-01.braze.eu
 *   rest.ind-01.braze.com    -> dashboard-01.braze.com
 */
function deriveDashboardHost(hostname) {
  // Expected shape: rest.<region>-<num>.braze.<tld>
  const match = hostname.match(
    /^rest\.([a-z]+)-(\d{2})\.braze\.(com|eu|com\.au)$/i
  );
  if (!match) return null;
  const [, , num, tld] = match;
  return `dashboard-${num}.braze.${tld}`;
}

export function buildDashboardUrl(restEndpoint, objectType, objectId) {
  if (!restEndpoint || !objectId) return null;
  try {
    const hostname = new URL(restEndpoint).hostname;
    const dashboard = deriveDashboardHost(hostname);
    if (dashboard) {
      return `https://${dashboard}/${objectType}/${objectId}`;
    }
    return null;
  } catch {
    return null;
  }
}
