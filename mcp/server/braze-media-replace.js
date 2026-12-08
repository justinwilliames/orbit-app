/**
 * Replace a Braze Media Library image in place.
 *
 * PUT /media_library/replace_file swaps the file behind an existing asset and
 * keeps its asset id and CDN URL. That is the point (fix a typo in a hero
 * image without re-linking forty templates) and the danger: every campaign,
 * Canvas step and template that references the URL shows the new file on its
 * next send, and the endpoint has no undo.
 *
 * So the tool is a dry run unless the caller passes confirm: true. The dry run
 * makes no request of any kind to Braze; it validates the inputs and reports
 * exactly which asset would change and what would replace it.
 *
 * Facts taken from the Braze endpoint reference:
 *   · permission: media_library.replace; rate limit 100 requests per hour.
 *   · body: asset_id (required) plus exactly one of asset_url / asset_file.
 *   · the replacement's extension must exactly match the existing asset's
 *     (a .png cannot be replaced by a .jpg); video assets cannot be replaced.
 *   · success: { info, new_image_asset: { name, size, url, ext } }.
 *   · processing errors carry error_code + meta (ASSET_NOT_FOUND,
 *     EXTENSION_MISMATCH, ASSET_SIZE_EXCEEDS_LIMIT, ...).
 *
 * The keying is asset_id only. The REST API has no lookup from a CDN URL to an
 * asset id, so a URL passed as asset_id is refused rather than guessed at.
 */

import fs from "node:fs";
import path from "node:path";
import { z } from "zod";

import { brazeReplaceAsset, validateBrazeSetup } from "./braze-api.js";
import { MAX_PATH_STRING, MAX_SHORT_STRING, MAX_URL_STRING } from "./input-limits.js";
import { resolveSafe } from "./path-safety.js";
import { assertPublicHttpUrl } from "./url-guard.js";
import { inferMimeType, isUploadableImagePath } from "./utils.js";

export const REPLACE_PERMISSION = "media_library.replace";
export const REPLACE_ENDPOINT = "/media_library/replace_file";

/**
 * Local-file cap. Mirrors orbit_upload_image_to_braze (4 MB) so the two tools
 * refuse the same files; Braze's own image limit is 5 MB.
 */
export const MAX_REPLACE_LOCAL_BYTES = 4 * 1024 * 1024;

/**
 * Image types Braze's media library accepts (GIF, ICO, JPEG, JPG, PNG, WebP,
 * SVG). Narrower than isUploadableImagePath, which also admits .bmp/.tif that
 * Braze would reject after the round trip.
 */
export const REPLACEABLE_IMAGE_EXTENSIONS = Object.freeze(["png", "jpg", "jpeg", "gif", "webp", "svg", "ico"]);

export const EFFECT_NOTE =
  "The asset keeps its id and URL, so every campaign, Canvas step and template that uses this URL " +
  "shows the new image on its next send, and messages already delivered show the new image the next " +
  "time they are opened. The change may take some time to appear everywhere. Braze keeps no copy of the " +
  "old file and the replace endpoint has no undo, so keep a copy of the current file if you may need to roll back.";

function extensionOf(value) {
  if (typeof value !== "string" || value.length === 0) return null;
  const ext = path.extname(value).toLowerCase().replace(/^\./, "");
  return ext || null;
}

function urlPathExtension(rawUrl) {
  try {
    return extensionOf(decodeURIComponent(new URL(rawUrl).pathname));
  } catch {
    return null;
  }
}

function unsupportedType(ext, where) {
  return {
    status: "unsupported_file_type",
    error:
      `${where} has extension "${ext ? `.${ext}` : "(none)"}". Braze replaces images of these types only: ` +
      `${REPLACEABLE_IMAGE_EXTENSIONS.map((e) => `.${e}`).join(", ")}.`
  };
}

/** Validate a local replacement file. Returns { error } or { replacement }. */
function checkLocalFile(filePath) {
  let resolved;
  try {
    resolved = resolveSafe(filePath);
  } catch (err) {
    return { error: { status: "invalid_input", error: `Rejected file_path: ${err.message}` } };
  }

  // Refuse non-image paths before touching the file at all (the same
  // local-file exfiltration guard orbit_upload_image_to_braze applies).
  const ext = extensionOf(resolved);
  if (!isUploadableImagePath(resolved) || !REPLACEABLE_IMAGE_EXTENSIONS.includes(ext)) {
    return { error: unsupportedType(ext, "file_path") };
  }
  if (!fs.existsSync(resolved)) {
    return { error: { status: "file_not_found", error: `File not found: ${resolved}` } };
  }

  // A symlink named hero.png can point anywhere. Check the real target too.
  const real = fs.realpathSync(resolved);
  const realExt = extensionOf(real);
  if (!isUploadableImagePath(real) || !REPLACEABLE_IMAGE_EXTENSIONS.includes(realExt)) {
    return { error: unsupportedType(realExt, "file_path (after following links)") };
  }

  const stat = fs.statSync(real);
  if (!stat.isFile()) {
    return { error: { status: "invalid_input", error: `file_path is not a regular file: ${resolved}` } };
  }
  if (stat.size === 0) {
    return { error: { status: "invalid_input", error: `file_path is empty: ${resolved}` } };
  }
  if (stat.size > MAX_REPLACE_LOCAL_BYTES) {
    return {
      error: {
        status: "file_too_large",
        error:
          `File is ${Math.round(stat.size / 1024)} KB; the local replace cap is ${MAX_REPLACE_LOCAL_BYTES / 1024} KB. ` +
          "Compress it, or host it publicly and pass asset_url instead."
      }
    };
  }

  return {
    replacement: {
      source: "file",
      path: real,
      file_name: path.basename(resolved),
      content_type: inferMimeType(real),
      bytes: stat.size,
      extension: ext
    }
  };
}

/** Validate a remote replacement URL. Returns { error } or { replacement }. */
async function checkRemoteUrl(assetUrl) {
  let parsed;
  try {
    parsed = new URL(assetUrl);
  } catch {
    return { error: { status: "invalid_input", error: "asset_url is not a valid URL." } };
  }
  if (parsed.protocol !== "https:") {
    return { error: { status: "invalid_input", error: "asset_url must be an https URL." } };
  }
  // Braze downloads asset_url server-side, so an internal address is an SSRF
  // vector. Same guard orbit_upload_image_to_braze uses.
  try {
    await assertPublicHttpUrl(assetUrl);
  } catch (err) {
    return { error: { status: "invalid_input", error: `Rejected asset_url: ${err.message}` } };
  }
  const ext = urlPathExtension(assetUrl);
  const warnings = [];
  if (ext && !REPLACEABLE_IMAGE_EXTENSIONS.includes(ext)) {
    return { error: unsupportedType(ext, "asset_url") };
  }
  if (!ext) {
    warnings.push(
      "asset_url has no file extension in its path, so Orbit cannot check the type or the extension match. Braze will check both when it downloads the file."
    );
  }
  return { replacement: { source: "url", url: assetUrl, extension: ext }, warnings };
}

function mapBrazeError(err, assetId) {
  const status = err?.status ?? null;
  if (status === 401 || status === 403) {
    return {
      status: "skipped",
      finding: `skipped: needs API permission ${REPLACE_PERMISSION}`,
      required_permission: REPLACE_PERMISSION,
      asset_id: assetId,
      http_status: status,
      message: `Braze refused the call (${status}). Give the REST API key the ${REPLACE_PERMISSION} permission and try again. Nothing was replaced.`
    };
  }
  const base = {
    asset_id: assetId,
    http_status: status,
    ...(err?.errorCode ? { error_code: err.errorCode } : {}),
    ...(err?.meta ? { meta: err.meta } : {}),
    error: err?.message ?? String(err)
  };
  if (status === 404 || err?.errorCode === "ASSET_NOT_FOUND") {
    return { status: "not_found", ...base, message: `No asset with id "${assetId}" exists in this workspace. Nothing was replaced.` };
  }
  if (status === 429) {
    return { status: "rate_limited", ...base, replaced: false, message: "Braze allows 100 replace requests per hour. Try again later. Nothing was replaced." };
  }
  // A definite refusal: Braze answered 4xx, or the circuit breaker stopped
  // the request before it was sent.
  if ((typeof status === "number" && status >= 400 && status < 500) || err?.code === "circuit_open") {
    return { status: "failed", ...base, replaced: false };
  }
  // Timeout, dropped connection or 5xx: the file may or may not have been
  // swapped before the answer was lost. Never call this safe to retry.
  return {
    status: "outcome_unknown",
    ...base,
    replaced: null,
    safe_to_retry: false,
    message:
      `Unknown outcome. The replace request was sent but Braze's answer was lost (${status ? `HTTP ${status}` : "no response"}), ` +
      `so the file may or may not have been replaced. Open asset "${assetId}" in the Braze Media Library and check which ` +
      "image it shows before retrying."
  };
}

export async function replaceBrazeImage({
  config,
  assetId,
  filePath = null,
  assetUrl = null,
  currentAssetUrl = null,
  confirm = false
}) {
  const id = typeof assetId === "string" ? assetId.trim() : "";
  if (!id) {
    return { status: "invalid_input", error: "asset_id is required." };
  }
  if (/^https?:\/\//i.test(id)) {
    return {
      status: "invalid_input",
      error:
        "asset_id must be the Braze asset id, not its URL. The replace endpoint keys on the asset id, and the Braze REST API has no lookup from URL to id. Copy the id from the asset in the Braze Media Library, and pass the URL as current_asset_url if you want the extension checked."
    };
  }
  if ((filePath ? 1 : 0) + (assetUrl ? 1 : 0) !== 1) {
    return { status: "invalid_input", error: "Provide exactly one of file_path or asset_url for the replacement image." };
  }

  const checked = filePath ? checkLocalFile(filePath) : await checkRemoteUrl(assetUrl);
  if (checked.error) return { ...checked.error, asset_id: id, replaced: false };
  const { replacement } = checked;
  const warnings = [...(checked.warnings ?? [])];

  // Braze requires an exact extension match. Check it locally when we can.
  let extensionCheck = "unchecked";
  if (currentAssetUrl) {
    const currentExt = urlPathExtension(currentAssetUrl);
    if (!currentExt || !replacement.extension) {
      warnings.push("Could not read a file extension from both the current asset URL and the replacement, so the extension match is unchecked.");
    } else if (currentExt !== replacement.extension) {
      return {
        status: "extension_mismatch",
        asset_id: id,
        replaced: false,
        error:
          `The current asset is .${currentExt} and the replacement is .${replacement.extension}. ` +
          `Braze requires the extensions to match exactly, so convert the replacement to .${currentExt} first.`
      };
    } else {
      extensionCheck = "match";
    }
  } else {
    warnings.push(
      "Braze requires the replacement's extension to match the existing asset exactly (a .png cannot replace a .jpg). Pass current_asset_url to check this before the call."
    );
  }

  const setupError = validateBrazeSetup(config);
  const plan = {
    asset_id: id,
    ...(currentAssetUrl ? { current_asset_url: currentAssetUrl } : {}),
    replacement: replacement.source === "file"
      ? { source: "file", path: replacement.path, file_name: replacement.file_name, bytes: replacement.bytes, extension: replacement.extension, content_type: replacement.content_type }
      : { source: "url", url: replacement.url, extension: replacement.extension },
    extension_check: extensionCheck,
    endpoint: `PUT ${REPLACE_ENDPOINT}`,
    required_permission: REPLACE_PERMISSION
  };

  if (!confirm) {
    return {
      status: "dry_run",
      replaced: false,
      would_replace: plan,
      braze_setup: setupError ? { status: setupError.status, missing: setupError.missing, message: setupError.message } : { status: "ok" },
      effect: EFFECT_NOTE,
      warnings,
      next_step: "Nothing was sent to Braze. Call again with confirm: true to replace the file."
    };
  }

  if (setupError) return setupError;

  let response;
  try {
    response = replacement.source === "file"
      ? await brazeReplaceAsset({
          config,
          assetId: id,
          fileBuffer: fs.readFileSync(replacement.path),
          fileName: replacement.file_name,
          contentType: replacement.content_type
        })
      : await brazeReplaceAsset({ config, assetId: id, assetUrl: replacement.url });
  } catch (err) {
    return { replaced: false, ...mapBrazeError(err, id) };
  }

  const asset = response?.new_image_asset ?? null;
  if (!asset?.url && !response?.info) {
    return {
      status: "unverified",
      asset_id: id,
      replaced: null,
      message: "Braze returned 2xx without the expected confirmation. Check the asset in the Braze Media Library.",
      raw_response: response
    };
  }

  return {
    status: "ok",
    replaced: true,
    asset_id: id,
    url: asset?.url ?? null,
    name: asset?.name ?? null,
    size: asset?.size ?? null,
    ext: asset?.ext ?? null,
    info: response?.info ?? null,
    effect: EFFECT_NOTE,
    warnings
  };
}

// ---------------------------------------------------------------------------
// Tool descriptor and registration
// ---------------------------------------------------------------------------

export const TOOL = {
  name: "orbit_replace_braze_image",
  description:
    "Replace the file behind an existing Braze Media Library image while keeping its asset id and URL, so every " +
    "campaign, Canvas step and template using that URL shows the new image on its next send, and already-delivered " +
    "messages show it when next opened. Takes the asset id and " +
    "the replacement as a local image path (multipart upload, 4 MB cap, non-image files refused) or a public https URL " +
    "(Braze downloads it). Dry run by default: validates the inputs, checks the extension matches the current asset " +
    "when current_asset_url is given, and reports what would change without calling Braze. Pass confirm: true to replace. " +
    `Needs the ${REPLACE_PERMISSION} API permission; without it the result is a skipped finding, not an error.`,
  inputSchema: {
    asset_id: z.string().min(1).max(MAX_SHORT_STRING).describe("The Braze Media Library asset id to replace. Not the URL: Braze has no API lookup from URL to id."),
    file_path: z.string().max(MAX_PATH_STRING).optional().describe("Local path to the replacement image (.png/.jpg/.jpeg/.gif/.webp/.svg/.ico), up to 4 MB. Provide this or asset_url."),
    asset_url: z.string().url().max(MAX_URL_STRING).optional().describe("Public https URL of the replacement image. Braze downloads it. Provide this or file_path."),
    current_asset_url: z.string().url().max(MAX_URL_STRING).optional().describe("The asset's current Braze URL. Used only to check the replacement's extension matches before the call, as Braze requires."),
    confirm: z.boolean().optional().describe("Set true to replace the file in Braze. Omitted or false, the call is a dry run that sends nothing.")
  }
};

export async function handle(args = {}, ctx = {}) {
  return replaceBrazeImage({
    config: ctx.config,
    assetId: args.asset_id,
    filePath: args.file_path ?? null,
    assetUrl: args.asset_url ?? null,
    currentAssetUrl: args.current_asset_url ?? null,
    confirm: args.confirm === true
  });
}

export function registerBrazeMediaReplaceTools({ registerToolSafe, makeResponse, config }) {
  registerToolSafe(
    TOOL.name,
    { title: "Replace Braze Image", description: TOOL.description, inputSchema: TOOL.inputSchema },
    async (args) => makeResponse(await handle(args, { config }))
  );
}
