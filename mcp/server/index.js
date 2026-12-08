import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { McpServer, ResourceTemplate } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import {
  MAX_SHORT_STRING,
  MAX_MEDIUM_STRING,
  MAX_LONG_STRING,
  MAX_PATH_STRING,
  MAX_SHORT_ARRAY,
  MAX_MEDIUM_ARRAY,
  MAX_LONG_ARRAY,
  MIN_DAYS,
  MAX_DAYS,
  MIN_VARIATION_COUNT,
  MAX_VARIATION_COUNT
} from "./input-limits.js";
import { getAttribution } from "./orbit-attribution.js";
import { traceToolCall, hashArgs } from "./orbit-trace.js";
import { truncateLargePayload } from "./orbit-resilience.js";
import { resolveSafe } from "./path-safety.js";
import { checkOrbitVersion } from "./version-check.js";
import {
  saveCheckpoint as _saveCheckpoint,
  loadCheckpoint as _loadCheckpoint,
  claimCheckpoint,
  releaseCheckpoint,
  completeCheckpoint,
  updateCheckpoint,
  checkpointInfo,
  classifyMissingCheckpoint,
} from "./continuation.js";
import {
  ESP_TOOL_DEFINITIONS,
  setEspRuntimeConfig,
  espSetupSummary,
  checkTemplateCollisionForPlatform,
} from "./esp/tools.js";
import { REPORT_TOOL_DEFINITIONS, setReportRuntimeConfig } from "./reporting/tools.js";
import { DATA_TOOL_DEFINITIONS, setDataRuntimeConfig } from "./data/tools.js";
import { installSlimToolsList } from "./tools-list-slim.js";
import { BRAIN_TOOL_DEFINITIONS } from "./brain/index.js";
import { REGISTERED_PLATFORMS } from "./esp/registry.js";

/**
 * Shared optional `platform` argument for the multi-ESP-aware tools. Omit to
 * fall through the default chain (ORBIT_DEFAULT_PLATFORM, then Braze), which
 * preserves each tool's original single-platform behaviour byte-for-byte.
 */
const espPlatformArg = z
  .enum(REGISTERED_PLATFORMS)
  .optional()
  .describe(
    "ESP to target. Omit to use the default platform (Braze). One of: " +
      `${REGISTERED_PLATFORMS.join(", ")}.`
  );

/**
 * Handler registry — every tool registered via registerToolSafe is
 * captured here by name so orbit_continue_job can redispatch to a
 * resumed tool's original handler. Declared at module top so it
 * exists before registerTools() executes at load.
 *
 * We keep the RAW handler (pre-wrapper) in the registry. The wrapper
 * is re-applied when orbit_continue_job redispatches so the resumed
 * call still gets deadline + error classification + telemetry.
 */
const TOOL_HANDLERS = new Map();
import {
  scoreSubject,
  calculateSampleSize,
  durationDays,
  compareVariants,
  calcLtv,
  tierForRatio,
  paybackBand,
  checkPushCopy,
  checkEmailSize,
  generateLiquidSnippet
} from "./calculators.js";
import { attachQualityReport } from "./content-gate.js";
import { registerBrazeApiExpansionTools } from "./braze-extensions.js";
import { isFailureStatus } from "./status-vocabulary.js";
import { startVersionNag, getVersionNag } from "./version-nag.js";
import { annotationsFor } from "./tool-annotations.js";
import { registerOrbitWidgets, widgetMeta, writeWidgetArtifact } from "./ui/register.js";
import { ORBIT_ICONS } from "./ui/brand-mark.js";
import { REVIEW_GALLERY_URI } from "./ui/widgets/review-gallery.js";
import { RENDER_GATE_URI } from "./ui/widgets/render-gate.js";
import { QA_REPORT_URI } from "./ui/widgets/qa-report.js";
import { AUDIT_REPORT_URI } from "./ui/widgets/audit-report.js";
import { DIAGRAM_VIEW_URI } from "./ui/widgets/diagram-view.js";
import { CLIENT_MATRIX_URI } from "./ui/widgets/client-matrix.js";
import { COHORT_CURVE_URI } from "./ui/widgets/cohort-curve.js";
import { DESIGN_SYSTEM_URI } from "./ui/widgets/design-system.js";
import { SEND_CALENDAR_URI } from "./ui/widgets/send-calendar.js";
import { AB_READOUT_URI } from "./ui/widgets/ab-readout.js";
import { RFM_MAP_URI } from "./ui/widgets/rfm-map.js";
import { LIST_FORECAST_URI } from "./ui/widgets/list-forecast.js";
import { STATE_MATRIX_URI } from "./ui/widgets/state-matrix.js";
import { POSTMASTER_TREND_URI } from "./ui/widgets/postmaster-trend.js";
import { INBOX_PREVIEW_URI } from "./ui/widgets/inbox-preview.js";
import { AUTH_PANEL_URI } from "./ui/widgets/auth-panel.js";
import { SMS_SEGMENTS_URI } from "./ui/widgets/sms-segments.js";
import { PUSH_MATRIX_URI } from "./ui/widgets/push-matrix.js";
import { DARK_PAIRS_URI } from "./ui/widgets/dark-pairs.js";
import { REVENUE_ATTRIBUTION_URI } from "./ui/widgets/revenue-attribution.js";
import { PREHEADER_CLIP_URI } from "./ui/widgets/preheader-clip.js";
import { registerGuideResources } from "./guides.js";
import { registerCourseResources } from "./courses.js";
import {
  buildSkillSummary,
  composeSequence,
  getTemplate,
  listSkills,
  routeTask,
  validateOutput
} from "./catalog.js";
import {
  buildBrandHeaderSpec,
  createPreviewImage,
  renderBrandHeader,
  updateBrandHeaderSpec
} from "./brand-headers.js";
import {
  buildBrazePack
} from "./braze-pack.js";
import {
  createBrazeCanvas
} from "./braze-canvas.js";
import { pullBrazePerformance } from "./braze-performance.js";
import { auditAttributedRevenue } from "./braze-revenue.js";
import {
  auditBrazeInstance,
  readBrazeCanvas as readBrazeCanvasDetails,
  readBrazeCampaign,
  analyseSegments,
  auditContentBlocks,
  validateBrazeData,
  checkDeliverability,
  validateTestUsers,
  checkTemplateCollision,
  exportUserById,
  readBrazeSegment
} from "./braze-read.js";
import { auditConversionEvents } from "./braze-conversion-audit.js";
import { auditPreferenceCentre } from "./braze-preference-centre.js";
import { auditSendCalendar } from "./braze-send-calendar.js";
import { liquidStateMatrix } from "./liquid-state-matrix.js";
import { clientSim } from "./client-sim.js";
import {
  fetchBrazeTemplate,
  listBrazeTemplates,
  parseMasterTemplate,
  generateTemplateVariationSpecs,
  assembleTemplateVariation,
  uploadTemplateImages
} from "./braze-template-master.js";
import {
  learnEmailTemplate,
  buildEmailFromTemplate,
  modifyEmailTemplate
} from "./stripo-template-learning.js";
import { setupStripo } from "./stripo-onboarding.js";
import { syncStripoModules, listStripoSyncedModules } from "./stripo-modules.js";
import { documentStripoDesignSystem } from "./stripo-design-system.js";
import { composeStripoEmail } from "./stripo-compose.js";
import { getStripoEmail, deleteStripoEmails, checkStripoAuth } from "./stripo-emails.js";
import {
  listStripoEmails,
  listStripoFolders,
  listStripoTemplates,
  exportStripoEmailHtml,
  getStripoLimits
} from "./stripo-workspace.js";
import { exportStripoEmailsToBraze } from "./stripo-export-braze.js";
import { exportStripoEmailsToEsp } from "./stripo-export-esp.js";
import { importStripoTemplateFromMjml } from "./stripo-import.js";
import { auditStripoModules, fixStripoModule } from "./stripo-audit.js";
import { probeStripoValues } from "./stripo-values-probe.js";
import { probeStripoInlineHtml } from "./stripo-inline-html-probe.js";
import { probeStripoSmartElement } from "./stripo-smart-element-probe.js";
import { inspectStripoModuleBindings } from "./stripo-module-bindings-inspect.js";
import { checkEmailAuth, checkBimi } from "./email-auth.js";
import { checkDarkModeRisk, accessibilityLint, invertPair } from "./html-checks.js";
import { scoreRfm, buildCohortRetention } from "./segmentation-math.js";
import {
  scorePreheader,
  auditUnsubscribe,
  validateLiquid,
  composeSms
} from "./content-extensions.js";
import {
  calcFreeShippingThreshold,
  calcReplenishment,
  buildExecReport
} from "./ecomm-calcs.js";
import { qaEmail } from "./email-qa-wrapper.js";
import { renderEmailPreview } from "./email-preview.js";
import { parsePostmasterSignal } from "./postmaster-parse.js";
import {
  forecastListGrowth,
  auditGdprConsent,
  parseTestReadout
} from "./lifecycle-helpers.js";
import {
  generateBrazeName,
  listBrazeNamerDimensions
} from "./braze-namer.js";
import {
  publishEmailToBraze,
  syncBrazeContentBlocks,
  syncBrazeEmailTemplate,
  uploadImagesToBraze,
  uploadImageBatchToBraze,
  uploadSingleImageToBraze
} from "./braze-sync.js";
import {
  buildBrandKitDraft,
  startBrandGuidelinesIntake,
  updateBrandGuidelines,
  writeBrandKit
} from "./brand-kit.js";
import {
  assembleEmailTemplateFromComponents,
  generateEmailComponents,
  reconcileImageUrls
} from "./email-components.js";
import {
  buildEmailTemplateSpec,
  buildEmailValidation,
  compileEmailTemplate,
  generateMjmlTemplate,
  previewEmailTemplate
} from "./email-templates.js";
import {
  approveEmailComponentMap,
  importFigmaEmailDesign,
  importPdfEmailReference,
  suggestEmailComponentMap,
  updateEmailComponentMap
} from "./design-import.js";
import { ensureHomeWorkspaceDirs, resolveOrbitHomeRoot } from "./home-workspace.js";
import { titleCase } from "./utils.js";
import { ensureDir, loadRuntimeConfig, resolveOutputDir, resolveUserOutputDir } from "./config.js";
import {
  extractSection,
  getSkill,
  getSkillNames,
  loadOrbitLibrary,
  normalizeSkillName
} from "./orbit-library.js";
import {
  BRAND_HEADER_SCHEMA,
  LIFECYCLE_DIAGRAM_SCHEMA,
  PLATFORM_OPTIONS,
  getEmailHeaderLayoutGuide,
  getPlatformBadgeGuide,
  getPlatformFunctionGuide
} from "./visual-specs.js";
import {
  buildLifecycleDiagramSpec,
  updateLifecycleDiagramSpec,
  renderLifecycleDiagram
} from "./lifecycle-diagrams.js";
import {
  exportNotionBundle
} from "./notion-export.js";
import {
  startProgramDiscovery,
  buildMessagePlan,
  buildProgramWorkspace
} from "./program-workspaces.js";
import {
  BRAZE_CANVAS_SYNC_SCHEMA,
  BRAZE_CONTENT_BLOCK_REFERENCE,
  BRAZE_SYNC_RECORD_SCHEMA,
  COMPONENT_MAP_SCHEMA,
  DESIGN_IMPORT_SCHEMA,
  BRAZE_EMAIL_PRODUCTION_REFERENCE,
  BRAZE_PACK_SCHEMA,
  EMAIL_COMPONENT_SCHEMA,
  EMAIL_BASE_TEMPLATE_REFERENCE,
  EMAIL_MODULE_REFERENCE,
  EMAIL_TEMPLATE_SCHEMA,
  MESSAGE_PLAN_SCHEMA,
  NOTION_EXPORT_SCHEMA,
  PROGRAM_DISCOVERY_SCHEMA,
  PROGRAM_WORKSPACE_SCHEMA
} from "./production-specs.js";
import { checkCopyReadiness, checkSetup, saveCopyReadinessPreference, validateBrandKit } from "./setup-validator.js";
import {
  ensureLibraryStructure,
  listLibraryItems,
  loadLibraryItem,
  saveLibraryItem,
  updateLibraryItem
} from "./template-library.js";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT_DIR = path.resolve(__dirname, "..");
const DOCS_DIR = path.join(ROOT_DIR, "docs");
const STARTER_BRAND_KIT_DIR = path.join(ROOT_DIR, "starter-brand-kit");
const runtimeConfig = loadRuntimeConfig(ROOT_DIR);
const library = loadOrbitLibrary(ROOT_DIR);

const { version: ORBIT_VERSION } = JSON.parse(
  fs.readFileSync(path.join(ROOT_DIR, "manifest.json"), "utf8")
);

const server = new McpServer({
  name: "orbit-lifecycle-system",
  title: "Orbit",
  version: ORBIT_VERSION,
  // The mark a host shows beside the server, and — in most clients —
  // beside each of its tool calls. One copy, 1,146 bytes for both themes,
  // drawing the same planet + ring + satellite as icon.png and the site
  // favicon.
  //
  // Deliberately NOT repeated onto any tool: an identical icon per tool
  // measured at +120KB on a 154KB tools/list, a 78% increase to show the
  // same glyph the host already has (see registerToolSafe).
  icons: ORBIT_ICONS,
  // Kept in step with manifest.json and server.json by
  // scripts/sync-counts.mjs — this is the third place the positioning is
  // written, and it was the one left saying "operating system … with
  // Notion-friendly documentation" for a cycle after the other two were
  // rewritten.
  description:
    "Lifecycle marketing in Claude: Braze, email QA, deliverability, segmentation. Free, open source, local."
}, {
  // The first thing every host reads, and therefore the single most
  // load-bearing text in the product. It used to open by naming Stripo
  // three times and instructing the model to load the Stripo builder
  // "before composing ANY email", then to run Stripo auth on startup.
  // For the many users who have no Stripo account — anyone on Klaviyo,
  // Mailchimp, Iterable, Customer.io, SFMC, or no ESP at all — that was
  // simply wrong, and it buried the thing Orbit is actually best at.
  instructions: [
    "Orbit is a lifecycle marketer built into Claude: 86 skills and 147 tools carrying production-tested knowledge that generic reasoning does not have — render traps that only appear in Gmail, Braze canvas QA, segmentation maths, deliverability rules, Liquid branch coverage, and the naming conventions that keep a programme legible a year later.",
    "",
    "WHAT ORBIT IS FOR, IN ONE LINE: helping someone build and run their own lifecycle programme — starting from their own email design system and their own knowledge base, not from a vendor's template gallery.",
    "",
    "THE FLAGSHIP PATH — build the user their own lifecycle brain.",
    "Most lifecycle work fails because the knowledge lives in someone's head and the templates drift. Orbit fixes that by giving the user a repo that is the single source of truth for their programme, plus an automated gate that stops it rotting:",
    "  1. `orbit_bootstrap_brain` — scaffold the brain: operating rules, conventions, stage folders, knowledge stubs.",
    "  2. `orbit_learn_email_template` or `orbit_import_design` — ingest what they already send (an HTML email, a Figma file, a PDF) and turn it into a module catalogue + brand tokens. This IS their design system; it is derived from their real email, not invented.",
    "  3. `orbit_generate_brain_gate` — generate the pre-send gate, parameterised to their limits and templating branches. This is the difference between a design system and a folder of files.",
    "  4. `orbit_scaffold_brain_program` — one framed PRD stub per programme, so AI drafts never build unreviewed.",
    "Load the `template-brain` skill for the full protocol, `email-design-ingestion` for the import, and `brain-graphify-setup` if they want the brain queryable as a knowledge graph.",
    "",
    "DEFAULT BEHAVIOUR — consult Orbit's skills FIRST. Before any email, lifecycle, campaign, segmentation, deliverability or naming work:",
    "  1. `orbit_route_task` with the user's request (or `orbit_list_skills` to browse) to find the right skill.",
    "  2. `orbit_load_skill` to load its protocol, and FOLLOW it — do not improvise where a skill exists.",
    "  3. `orbit_compose_sequence` chains skills for multi-step programmes.",
    "A matching Orbit skill is authoritative over generic reasoning. Checking costs almost nothing; generic output costs rework.",
    "",
    "MEET THE USER WHERE THEY ARE — Orbit is ESP-agnostic. Ask what they use, or call `orbit_esp_capabilities` to see what each integration can actually do, and never assume a vendor:",
    "  • No ESP connected, or one Orbit cannot write to → the whole local path still works. Build MJML with `orbit_generate_mjml_template`, compile with `orbit_compile_email_template`, gate it with `orbit_render_gate`, review it with `orbit_review_creative`, and hand them HTML to paste anywhere. Roughly two-thirds of Orbit needs no credentials at all.",
    "  • Braze → deepest support: read and write campaigns, canvases, segments and templates; `braze-canvas-qa` before calling anything ready.",
    "  • Iterable, Customer.io, Klaviyo, Mailchimp, Salesforce Marketing Cloud → read and push templates to the depth each API allows.",
    "  • Stripo → ONE optional authoring route, not the default and not a prerequisite. Reach for `stripo-email-builder` only when the user already works in Stripo. Never run Stripo auth or module sync unless they have said they use it.",
    "",
    "BEFORE ANYTHING SHIPS: `orbit_render_gate` measures what only a real render reveals — single-word last lines, CTA rows that wrap on mobile, tap targets under 44px, computed contrast, and bytes against Gmail's clipping limit. A byte check alone is not a verdict on an email.",
    "",
    "IF ORBIT DOES NOT HAVE THE RIGHT TOOL, LOOK AT WHAT ELSE IS CONNECTED BEFORE GIVING UP OR ASKING FOR A KEY. "
      + "Orbit is one MCP server among however many the user has installed, and it cannot see any of the others — an MCP server has one transport, to you. "
      + "YOU see every connected server, so the routing is YOURS. When a task needs something Orbit lacks, or needs a credential Orbit does not have, "
      + "check the other connected servers for a tool that does it and use that instead. Say which one you used and why. "
      + "This is not a fallback for failures — prefer a first-party server for plain reads and writes on its own platform. "
      + "YOUR OWN API KEY IS OPTIONAL. Two ways to reach the user's real data, both legitimate: (a) a key in Orbit's settings — the FAST path, because when a "
      + "platform ships a new API capability Orbit can support it the same day rather than waiting on someone else's MCP roadmap; or (b) the platform's own MCP "
      + "server if they already run it. Reach for Orbit's integration when no vendor MCP exists (Mailchimp Marketing has none at all), when the vendor's is "
      + "missing what you need, or when the user has already given Orbit a key. `orbit_esp_capabilities` reports which platforms publish their own MCP and what each covers. "
      + "Never imply a key is required — roughly two-thirds of Orbit never touches one.",
      "Run `orbit_check_setup` when a task needs credentials, and only for the integration that task actually uses. Calculators, validators, the MJML pipeline, the brain tools and every skill run with no setup whatsoever."
  ].join("\n")
});

// ─── Process lifecycle ─────────────────────────────────────────────────
//
// Claude Desktop spawns the MCP server as a stdio child. The MCP SDK's
// StdioServerTransport listens for stdin 'data'/'error' but NOT 'end'
// or 'close', so when the parent closes its end of the pipe we'd
// otherwise sit forever on a dead stdin. Combined with the previous
// uncaughtException handler that swallowed fatal errors, that produced
// the zombie-process accumulation pattern users hit (multiple
// long-lived server/index.js instances burning CPU after Claude
// Desktop quit).
//
// The fix below funnels every "your parent's gone, stop running"
// signal — SIGTERM/SIGINT/SIGHUP, stdin EOF, transport close,
// uncaughtException, parent-orphaned — into one idempotent shutdown
// path. shutdown() is set up early so the handlers can reference it,
// but it lazily reads the transport via a closure so we don't have
// to hoist the variable.

let _transport = null;
let _shuttingDown = false;
function shutdown(reason, exitCode = 0) {
  if (_shuttingDown) return;
  _shuttingDown = true;
  try { process.stderr.write(`[Orbit] shutdown: ${reason}\n`); } catch { /* best-effort */ }
  // Best-effort transport close — don't let it block the exit.
  try { _transport?.close?.(); } catch { /* best-effort */ }
  // Hard-exit after a short grace window. If anything is keeping the
  // event loop alive (timers, sockets), we still want to terminate.
  // unref() so this timer alone can't keep the process alive.
  setTimeout(() => process.exit(exitCode), 200).unref();
}

process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGHUP", () => shutdown("SIGHUP"));

// stdin EOF / close — Claude Desktop closes its end of the pipe when
// the extension is unloaded or the app quits. The SDK transport
// doesn't react to this, so we do it here. Both events fire in
// practice; shutdown() is idempotent so duplicate calls are fine.
process.stdin.on("end", () => shutdown("stdin-end"));
process.stdin.on("close", () => shutdown("stdin-close"));

// Replace previous swallow-and-continue uncaughtException with
// exit-after-log. A process in an undefined state shouldn't keep
// serving requests — Claude Desktop will respawn cleanly on next
// call. Same logic for unhandled rejections (which are upgraded to
// uncaughtException in modern Node by default).
process.on("uncaughtException", (err) => {
  try { process.stderr.write(`[Orbit] uncaughtException: ${err?.stack ?? err}\n`); } catch { /* best-effort */ }
  shutdown("uncaughtException", 1);
});
process.on("unhandledRejection", (reason) => {
  try { process.stderr.write(`[Orbit] unhandledRejection: ${reason?.stack ?? reason}\n`); } catch { /* best-effort */ }
  shutdown("unhandledRejection", 1);
});

// Parent-alive watchdog. macOS has no PR_SET_PDEATHSIG so we poll
// process.ppid. Becomes 1 (init/launchd) when our parent is reaped
// and we're orphaned — exit. unref() so this interval can't keep
// the event loop alive on its own.
setInterval(() => {
  if (process.ppid === 1) shutdown("parent-orphaned");
}, 30_000).unref();

registerResources();
registerPrompts();
registerTools();

// Kick off background version-check on startup. Fire-and-forget —
// never blocks transport connect. Result is cached for 24h on disk
// so repeat sessions don't re-hit GitHub.
startVersionNag({ installedVersion: ORBIT_VERSION });

_transport = new StdioServerTransport();
// Wire the SDK's own close hook symmetrically — if the SDK shuts the
// transport for any reason (programmatic close, test harness, etc.)
// the server should exit too.
_transport.onclose = () => shutdown("transport-onclose");
await server.connect(_transport);

function registerResources() {
  server.registerResource(
    "orbit-index",
    "orbit://index",
    {
      title: "Orbit Index",
      description: "Master router and protocol map for the Orbit skill system.",
      mimeType: "text/markdown"
    },
    async (uri) => makeMarkdownResource(uri, library.orbit.title, library.orbit.raw)
  );

  server.registerResource(
    "claude-instructions",
    "orbit://instructions/claude",
    {
      title: "Claude Instructions",
      description: "Claude-specific Orbit project instructions.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        library.claudeInstructions.title,
        library.claudeInstructions.raw
      )
  );

  server.registerResource(
    "skill-manifest",
    "orbit://skill-manifest",
    {
      title: "Orbit Skill Manifest",
      description: `Canonical manifest metadata for all ${library.skillManifest.length} Orbit skills.`,
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, library.skillManifest)
  );

  server.registerResource(
    "library-index",
    "orbit://library/index",
    {
      title: "Orbit Library Index",
      description: "File-backed index of saved templates, components, modules, and program workspaces.",
      mimeType: "application/json"
    },
    async (uri) => {
      const listing = listLibraryItems({ config: runtimeConfig });
      return makeJsonResource(uri, listing);
    }
  );

  server.registerResource(
    "schema-email-template",
    "orbit://schemas/email-template",
    {
      title: "Email Template Schema",
      description: "Canonical JSON schema for Orbit email template specs.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, EMAIL_TEMPLATE_SCHEMA)
  );

  server.registerResource(
    "schema-program-discovery",
    "orbit://schemas/program-discovery",
    {
      title: "Program Discovery Schema",
      description: "Canonical JSON schema for Orbit program discovery artifacts.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, PROGRAM_DISCOVERY_SCHEMA)
  );

  server.registerResource(
    "schema-message-plan",
    "orbit://schemas/message-plan",
    {
      title: "Message Plan Schema",
      description: "Canonical JSON schema for Orbit message plans.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, MESSAGE_PLAN_SCHEMA)
  );

  server.registerResource(
    "schema-program-workspace",
    "orbit://schemas/program-workspace",
    {
      title: "Program Workspace Schema",
      description: "Canonical JSON schema for Orbit program workspaces.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, PROGRAM_WORKSPACE_SCHEMA)
  );

  server.registerResource(
    "schema-braze-pack",
    "orbit://schemas/braze-pack",
    {
      title: "Braze Pack Schema",
      description: "Canonical JSON schema for Orbit Braze build packs.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, BRAZE_PACK_SCHEMA)
  );

  server.registerResource(
    "schema-notion-export",
    "orbit://schemas/notion-export",
    {
      title: "Notion Export Schema",
      description: "Canonical JSON schema for Orbit Notion export bundles.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, NOTION_EXPORT_SCHEMA)
  );

  server.registerResource(
    "schema-design-import",
    "orbit://schemas/design-import",
    {
      title: "Design Import Schema",
      description: "Canonical JSON schema for imported Figma or PDF email design records.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, DESIGN_IMPORT_SCHEMA)
  );

  server.registerResource(
    "schema-component-map",
    "orbit://schemas/component-map",
    {
      title: "Email Component Map Schema",
      description: "Canonical JSON schema for Orbit's reusable email component maps.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, COMPONENT_MAP_SCHEMA)
  );

  server.registerResource(
    "schema-email-component",
    "orbit://schemas/email-component",
    {
      title: "Email Component Schema",
      description: "Canonical JSON schema for reusable Orbit email components.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, EMAIL_COMPONENT_SCHEMA)
  );

  server.registerResource(
    "schema-braze-sync-record",
    "orbit://schemas/braze-sync-record",
    {
      title: "Braze Sync Record Schema",
      description: "Canonical JSON schema for Orbit Braze sync records.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, BRAZE_SYNC_RECORD_SCHEMA)
  );

  server.registerResource(
    "setup-quickstart",
    "orbit://setup/quickstart",
    {
      title: "Orbit Quickstart",
      description: "Install and configure Orbit, including brand-kit and image-generation setup.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Orbit Quickstart",
        readLocalText(path.join(DOCS_DIR, "SETUP.md"))
      )
  );

  server.registerResource(
    "image-privacy",
    "orbit://privacy/image-generation",
    {
      title: "Orbit Image Generation Privacy",
      description:
        "What Orbit sends to Google for Gemini image generation and what stays local.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Orbit Image Generation Privacy",
        readLocalText(path.join(DOCS_DIR, "IMAGE-GENERATION-PRIVACY.md"))
      )
  );

  server.registerResource(
    "starter-brand-kit",
    "orbit://setup/starter-brand-kit",
    {
      title: "Orbit Starter Brand Kit",
      description: "Starter folder structure and template for Orbit brand-kit setup.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Orbit Starter Brand Kit",
        readLocalText(path.join(STARTER_BRAND_KIT_DIR, "README.md"))
      )
  );

  server.registerResource(
    "starter-brand-profile-template",
    "orbit://setup/starter-brand-profile-template",
    {
      title: "Brand Profile Template",
      description: "Starter JSON template for brand-profile.json.",
      mimeType: "application/json"
    },
    async (uri) => {
      try {
        return makeJsonResource(
          uri,
          JSON.parse(readLocalText(path.join(STARTER_BRAND_KIT_DIR, "brand-profile.template.json")))
        );
      } catch {
        return makeMarkdownResource(uri, "Brand Profile Template", "_Template file not found._");
      }
    }
  );

  server.registerResource(
    "starter-brand-guidelines-template",
    "orbit://setup/starter-brand-guidelines-template",
    {
      title: "Brand Guidelines Template",
      description: "Starter markdown template for brand-guidelines.md.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Brand Guidelines Template",
        readLocalText(path.join(STARTER_BRAND_KIT_DIR, "brand-guidelines.template.md"))
      )
  );

  server.registerResource(
    "common-sequences",
    "orbit://sequences/common",
    {
      title: "Common Orbit Sequences",
      description: "Named multi-protocol Orbit flows for common jobs.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Common Orbit Sequences",
        extractSection(library.orbit.body, "Common Protocol Sequences") ??
          library.orbit.body
      )
  );

  server.registerResource(
    "program-brief-template",
    "orbit://templates/program-brief",
    {
      title: "Program Brief Template",
      description: "The standard Orbit template for documenting lifecycle programs.",
      mimeType: "text/markdown"
    },
    async (uri) => {
      const template = getTemplate(library, "program-brief");
      return makeMarkdownResource(uri, template.title, template.content);
    }
  );

  server.registerResource(
    "pre-launch-review-checklist",
    "orbit://checklists/pre-launch-review",
    {
      title: "Pre-Launch Review Checklist",
      description: "Orbit's final QA checklist for campaigns and flows before launch.",
      mimeType: "text/markdown"
    },
    async (uri) => {
      const template = getTemplate(library, "pre-launch-review");
      return makeMarkdownResource(uri, template.title, template.content);
    }
  );

  server.registerResource(
    "email-base-template",
    "orbit://templates/email/base",
    {
      title: "Orbit Email Base Template",
      description: "MJML-first base module order and structural rules for Orbit lifecycle emails.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(uri, "Orbit Email Base Template", EMAIL_BASE_TEMPLATE_REFERENCE)
  );

  server.registerResource(
    "email-module-reference",
    "orbit://templates/email/modules",
    {
      title: "Orbit Email Module Reference",
      description: "Reusable module families and Braze content-block candidates for Orbit email production.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(uri, "Orbit Email Modules", EMAIL_MODULE_REFERENCE)
  );

  server.registerResource(
    "braze-email-production-reference",
    "orbit://references/braze/email-production",
    {
      title: "Braze Email Production Reference",
      description: "Braze-first production defaults for email asset build and packaging.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Braze Email Production Reference",
        BRAZE_EMAIL_PRODUCTION_REFERENCE
      )
  );

  server.registerResource(
    "braze-content-block-reference",
    "orbit://references/braze/content-block-patterns",
    {
      title: "Braze Content Block Patterns",
      description: "Reusable content-block guidance for Braze production workflows.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(
        uri,
        "Braze Content Block Patterns",
        BRAZE_CONTENT_BLOCK_REFERENCE
      )
  );

  server.registerResource(
    "platform-guides",
    new ResourceTemplate("orbit://platforms/{platform}", {
      list: async () => ({
        resources: ["braze", "iterable", "hubspot", "posthog"].map((platform) => ({
          uri: `orbit://platforms/${platform}`,
          name: platform,
          title: `${titleCase(platform)} Platform Guide`,
          description: `Orbit's ${titleCase(platform)} implementation guide.`,
          mimeType: "text/markdown"
        }))
      }),
      complete: {
        platform: (value) =>
          ["braze", "iterable", "hubspot", "posthog"].filter((platform) =>
            platform.startsWith(String(value).toLowerCase())
          )
      }
    }),
    {
      title: "Platform Guides",
      description: "Platform-specific Orbit implementation guides.",
      mimeType: "text/markdown"
    },
    async (uri, variables) => {
      const platform = normalizeSkillName(variables.platform);
      const skill = getSkill(library, `${platform}-documentation-expert`);
      if (!skill) {
        throw new Error(`Unknown platform resource: ${variables.platform}`);
      }
      return makeMarkdownResource(uri, skill.title, skill.raw);
    }
  );

  server.registerResource(
    "skill-summary",
    new ResourceTemplate("orbit://skills/{name}/summary", {
      list: async () => ({
        resources: library.skills.map((skill) => ({
          uri: `orbit://skills/${skill.name}/summary`,
          name: skill.name,
          title: `${skill.title} Summary`,
          description: skill.description,
          mimeType: "text/markdown"
        }))
      }),
      complete: {
        name: (value) => completeSkillNames(value)
      }
    }),
    {
      title: "Orbit Skill Summary",
      description: "Low-token summary view of an Orbit skill.",
      mimeType: "text/markdown"
    },
    async (uri, variables) => {
      const skill = requireSkill(variables.name);
      return makeMarkdownResource(uri, `${skill.title} Summary`, buildSkillSummary(skill));
    }
  );

  server.registerResource(
    "skill-full",
    new ResourceTemplate("orbit://skills/{name}/full", {
      list: async () => ({
        resources: library.skills.map((skill) => ({
          uri: `orbit://skills/${skill.name}/full`,
          name: skill.name,
          title: skill.title,
          description: skill.description,
          mimeType: "text/markdown"
        }))
      }),
      complete: {
        name: (value) => completeSkillNames(value)
      }
    }),
    {
      title: "Orbit Skill Full Text",
      description: "Full Orbit skill body including frontmatter.",
      mimeType: "text/markdown"
    },
    async (uri, variables) => {
      const skill = requireSkill(variables.name);
      return makeMarkdownResource(uri, skill.title, skill.raw);
    }
  );

  server.registerResource(
    "email-header-layouts",
    "orbit://visual/layouts/email-headers",
    {
      title: "Orbit Email Header Layouts",
      description: "Deterministic email header layout families for brand-safe rendering.",
      mimeType: "text/markdown"
    },
    async (uri) =>
      makeMarkdownResource(uri, "Orbit Email Header Layouts", getEmailHeaderLayoutGuide())
  );

  server.registerResource(
    "brand-header-schema",
    "orbit://visual/schemas/brand-header",
    {
      title: "Brand Header Schema",
      description: "Canonical JSON schema for Orbit brand header specs.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, BRAND_HEADER_SCHEMA)
  );

  server.registerResource(
    "lifecycle-diagram-schema",
    "orbit://visual/schemas/lifecycle-diagram",
    {
      title: "Lifecycle Diagram Schema",
      description: "Canonical JSON schema for Orbit lifecycle diagram specs.",
      mimeType: "application/json"
    },
    async (uri) => makeJsonResource(uri, LIFECYCLE_DIAGRAM_SCHEMA)
  );

  server.registerResource(
    "platform-badges",
    new ResourceTemplate("orbit://visual/platform-badges/{platform}", {
      list: async () => ({
        resources: PLATFORM_OPTIONS.map((platform) => ({
          uri: `orbit://visual/platform-badges/${platform}`,
          name: platform,
          title: `${titleCase(platform)} Platform Badges`,
          description: `${titleCase(platform)} function badge mappings for lifecycle diagrams.`,
          mimeType: "application/json"
        }))
      }),
      complete: {
        platform: (value) =>
          PLATFORM_OPTIONS.filter((platform) =>
            platform.startsWith(String(value).toLowerCase())
          )
      }
    }),
    {
      title: "Platform Badge Map",
      description: "Platform-specific badge mappings for diagram nodes.",
      mimeType: "application/json"
    },
    async (uri, variables) => {
      const badges = getPlatformBadgeGuide(normalizeSkillName(variables.platform));
      if (!badges) {
        throw new Error(`Unknown platform badge resource: ${variables.platform}`);
      }
      return makeJsonResource(uri, badges);
    }
  );

  server.registerResource(
    "platform-functions",
    new ResourceTemplate("orbit://visual/platform-functions/{platform}", {
      list: async () => ({
        resources: PLATFORM_OPTIONS.map((platform) => ({
          uri: `orbit://visual/platform-functions/${platform}`,
          name: platform,
          title: `${titleCase(platform)} Platform Functions`,
          description: `${titleCase(platform)}-specific function vocabulary and validation hints.`,
          mimeType: "application/json"
        }))
      }),
      complete: {
        platform: (value) =>
          PLATFORM_OPTIONS.filter((platform) =>
            platform.startsWith(String(value).toLowerCase())
          )
      }
    }),
    {
      title: "Platform Function Guide",
      description: "Platform-specific lifecycle function vocabulary used by Orbit validation.",
      mimeType: "application/json"
    },
    async (uri, variables) => {
      const functions = getPlatformFunctionGuide(normalizeSkillName(variables.platform));
      if (!functions) {
        throw new Error(`Unknown platform function resource: ${variables.platform}`);
      }
      return makeJsonResource(uri, functions);
    }
  );

  // Long-form guide library — 80+ markdown guides exposed as
  // orbit://guides/{slug}, plus an index and per-category lists.
  // Loaded from data/guides-export.json which is refreshed at mcpb
  // build time from yourorbit.team/api/guides/export. No-ops
  // cleanly if the export isn't present.
  const guidesStatus = registerGuideResources(server, { ResourceTemplate });
  if (guidesStatus.registered) {
    process.stderr.write(
      `[Orbit] Registered ${guidesStatus.guideCount} guide resources (${guidesStatus.categoryCount} categories) from export ${guidesStatus.exportedAt}.\n`
    );
  }

  // Curated course catalogue — reading paths through the guide
  // library, exposed as orbit://courses/{slug} + an index resource.
  // Lets Claude recommend the right course URL when a user asks for
  // training on a topic, rather than only answering the question
  // directly. Loaded from data/courses-export.json, refreshed at
  // build time from yourorbit.team/api/courses/export.
  const coursesStatus = registerCourseResources(server);
  const widgetsStatus = registerOrbitWidgets(server);
  if (coursesStatus.registered) {
    process.stderr.write(
      `[Orbit] Registered ${coursesStatus.courseCount} course resources from export ${coursesStatus.generatedAt}.\n`
    );
  }
}

function registerPrompts() {
  server.registerPrompt(
    // Distinct slug from the orbit_route_task TOOL (registered below): the
    // prompt is the conversational workflow wrapper, the tool is the ranking
    // call. Same name across the two registries read confusingly even though
    // there's no runtime collision.
    "orbit_route_task_prompt",
    {
      title: "Route an Orbit Task",
      description:
        "Route a user request to the best-fit Orbit protocol before answering, then ask any high-leverage missing user questions before taking action.",
      argsSchema: {
        request: z.string().min(1)
      }
    },
    async ({ request }) => ({
      description: "Route a lifecycle marketing request through Orbit before answering.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              "Use the Orbit router before answering this request.",
              "",
              `User request: ${request}`,
              "",
              "Workflow:",
              "1. Call `orbit_route_task` to identify the primary skill and missing disambiguators.",
              "2. If the route result recommends asking the user questions first, ask those direct questions and wait before taking action.",
              "3. Load the primary skill summary first, then the full skill only if needed.",
              "4. If the request spans multiple protocols, use `orbit_compose_sequence`.",
              "5. Make assumptions explicit only when the user has already given enough context or explicitly wants an assumption-led draft."
            ].join("\n")
          }
        }
      ]
    })
  );

  server.registerPrompt(
    "orbit_program_brief",
    {
      title: "Write a Program Brief",
      description: "Generate a lifecycle program brief using Orbit's standard template.",
      argsSchema: {
        program_name: z.string().min(1),
        objective: z.string().min(1),
        context: z.string().optional()
      }
    },
    async ({ program_name, objective, context }) => {
      const template = getTemplate(library, "program-brief");
      return {
        description: "Draft a lifecycle program brief in Orbit's standard format.",
        messages: [
          {
            role: "user",
            content: {
              type: "text",
              text: [
              `Draft a lifecycle program brief for "${program_name}".`,
              `Objective: ${objective}`,
              context ? `Context: ${context}` : null,
              "",
              "Before drafting, pause and decide whether a few direct user questions would materially improve the brief. If yes, ask them first and wait.",
              "",
              "Use this template exactly as the structural backbone:",
              "",
              template.content
              ]
                .filter(Boolean)
                .join("\n")
            }
          }
        ]
      };
    }
  );

  server.registerPrompt(
    "orbit_pre_launch_review",
    {
      title: "Run a Pre-Launch Review",
      description: "Run Orbit's gate-based QA review on a campaign or flow.",
      argsSchema: {
        asset: z.string().min(1),
        context: z.string().optional()
      }
    },
    async ({ asset, context }) => {
      const checklist = getTemplate(library, "pre-launch-review");
      return {
        description: "Run a final QA review using Orbit's pre-launch protocol.",
        messages: [
          {
            role: "user",
            content: {
              type: "text",
              text: [
                `Run a pre-launch review for: ${asset}`,
                context ? `Context: ${context}` : null,
                "",
                "Use Orbit's gate structure and do not skip failing items:",
                "",
                checklist.content
              ]
                .filter(Boolean)
                .join("\n")
            }
          }
        ]
      };
    }
  );

  server.registerPrompt(
    "orbit_brand_guidelines_intake",
    {
      title: "Run Brand Guidelines Intake",
      description:
        "Run Orbit's required step-by-step intake before drafting brand guidelines or a brand kit.",
      argsSchema: {
        brand_name: z.string().min(1)
      }
    },
    async ({ brand_name: brandName }) => ({
      description:
        "Start the Orbit brand-guidelines intake and ask one step at a time instead of inferring the brand.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              `Use Orbit to create brand guidelines for "${brandName}".`,
              "",
              "Workflow:",
              "1. Call `orbit_start_brand_guidelines_intake` first.",
              "2. Ask only the current step questions returned by the tool.",
              "3. Wait for the user's answers before moving to the next step.",
              "4. Do not infer tone of voice, brand considerations, logo choices, or reference assets from prior knowledge.",
              "5. Only draft the brand kit after the intake is complete."
            ].join("\n")
          }
        }
      ]
    })
  );

  server.registerPrompt(
    "orbit_program_discovery",
    {
      title: "Run Program Discovery",
      description:
        "Run Orbit's required discovery process before creating a journey, program, or campaign.",
      argsSchema: {
        request: z.string().min(1),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional()
      }
    },
    async ({ request, platform }) => ({
      description:
        "Start with Orbit's required intake survey before Orbit drafts the program.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              `Use Orbit to help create this program or campaign: ${request}`,
              platform ? `Confirmed platform: ${platform}` : null,
              "",
              "Workflow:",
              "1. Call `orbit_start_program_discovery` first with only the user's raw request unless the user explicitly asks Orbit to pre-populate discovery answers.",
              "2. Present the full intake survey returned by the tool.",
              "3. Ask the user to fill in that survey directly.",
              "4. Do not answer the survey yourself or infer the user's answers from the original request.",
              "5. Wait for the user's reply before moving forward.",
              "6. Use connected tools, docs, sheets, dashboards, or existing flow artifacts where available to ground the discovery.",
              "7. Do not draft the journey or campaign until the survey is completed."
            ]
              .filter(Boolean)
              .join("\n")
          }
        }
      ]
    })
  );

  server.registerPrompt(
    "orbit_design_end_to_end_program",
    {
      title: "Design an End-to-End Program",
      description:
        "Create a full Orbit production workspace from strategy through Braze-ready handoff.",
      argsSchema: {
        request: z.string().min(1),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional()
      }
    },
    async ({ request, platform }) => ({
      description: "Build a full lifecycle program workspace, but only after the required intake survey is completed.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              "Use Orbit to design this lifecycle program end to end.",
              `Request: ${request}`,
              platform ? `Confirmed platform: ${platform}` : null,
              "",
              "Workflow:",
              "1. Start with `orbit_start_program_discovery` and require the user to complete the full intake survey before drafting the flow.",
              "2. Present the survey exactly as returned by Orbit and wait for the user's direct answers.",
              "3. Do not infer answers to the survey from the original request or pass them into Orbit as pre-filled fields unless the user explicitly asks for pre-population.",
              "4. Use connected tools, docs, sheets, dashboards, or existing assets to ground the KPI, audience, and current-state understanding.",
              "5. Build a program workspace and message plan from the completed survey.",
              "6. Generate the lifecycle diagram spec.",
              "7. Prepare implementation-ready production artifacts."
            ]
              .filter(Boolean)
              .join("\n")
          }
        }
      ]
    })
  );

  server.registerPrompt(
    "orbit_build_braze_email",
    {
      title: "Build a Braze Email",
      description: "Produce an MJML-first Braze email from Orbit strategy inputs.",
      argsSchema: {
        message_brief: z.string().min(1)
      }
    },
    async ({ message_brief: messageBrief }) => ({
      description: "Turn a lifecycle message brief into an Orbit email spec, MJML, HTML, preview files, and QA.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              "Use Orbit's Braze-first production workflow for this message brief.",
              "",
              messageBrief,
              "",
              "Workflow:",
              "1. Pause and decide whether a few direct user questions would materially improve the build. Ask them first if needed.",
              "2. Build an email template spec.",
              "3. Generate MJML.",
              "4. Compile HTML and plain text.",
              "5. Create desktop/mobile/dark preview files.",
              "6. Run Orbit email QA before handoff."
            ].join("\n")
          }
        }
      ]
    })
  );

  server.registerPrompt(
    "orbit_export_program_docs",
    {
      title: "Export Program Docs",
      description: "Create a Notion-friendly documentation bundle for an Orbit program.",
      argsSchema: {
        program_name: z.string().min(1),
        context: z.string().optional()
      }
    },
    async ({ program_name: programName, context }) => ({
      description: "Prepare a Notion-ready Markdown bundle from Orbit workspace artifacts.",
      messages: [
        {
          role: "user",
          content: {
            type: "text",
            text: [
              `Use Orbit to export Notion-ready program docs for "${programName}".`,
              context ? `Context: ${context}` : null,
              "",
              "Include the brief, message plan, build checklist, lifecycle diagram artifact references, and preview manifest."
            ]
              .filter(Boolean)
              .join("\n")
          }
        }
      ]
    })
  );
}

/**
 * Where a widget's shareable copy goes when the caller didn't name a path.
 *
 * Previously the standalone artifact was written only when the model
 * happened to invent a filesystem path, which meant the one Orbit output
 * that can reach someone without Orbit installed usually never existed.
 * Orbit already creates and owns ~/Orbit/outputs on first run, so there
 * is a correct answer here and no reason to make the model guess it.
 *
 * Stable per-label filename, deliberately NOT timestamped. The normal
 * shape of this work is render, fix, render again — and a timestamp
 * turned that loop into a pile of near-identical files in a directory
 * nothing prunes. Overwriting matches what the user means by "the
 * review": the current one. A caller who wants to keep a specific
 * version passes artifact_path.
 *
 * @param {string} kind  short slug for the widget family (e.g. "review")
 * @param {string} label human label to slugify into the filename
 */
function defaultWidgetArtifactPath(kind, label) {
  const outputsDir =
    runtimeConfig.homeWorkspace?.paths?.outputsDir ??
    path.join(resolveOrbitHomeRoot(), "outputs");
  const slug = String(label ?? kind)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "")
    .slice(0, 48) || kind;
  return path.join(outputsDir, "shareable", `${kind}-${slug}.html`);
}

// --- First-run auto-bootstrap and setup gate ---
// Silently create ~/Orbit on the very first tool call if it doesn't exist.
// Also checks whether basic brand kit setup is done before operational tools.
let _bootstrapDone = false;
let _setupPrompted = false;

function ensureBootstrappedOnFirstRun() {
  if (_bootstrapDone) return null;
  _bootstrapDone = true;
  const wsRoot = runtimeConfig.homeWorkspace?.root;
  if (wsRoot && fs.existsSync(wsRoot)) return null;
  return ensureHomeWorkspaceDirs({ rootDir: ROOT_DIR });
}

// For OPERATIONAL tools only: check both bootstrap AND brand kit readiness,
// intercepting once per session if setup is incomplete.
//
// NOT for entry points. orbit_list_skills and orbit_route_task deliberately
// call ensureBootstrappedOnFirstRun() instead: they are the two tools a new
// user hits regardless of intent, and neither needs a brand kit to answer.
// Intercepting them broke Orbit's own promise ("roughly two-thirds needs no
// credentials at all", server instructions) on the very first call, and
// deferred whatever the user actually asked. The six tools that keep the
// intercept genuinely cannot produce correct output without brand tokens —
// a message plan or an MJML template built on defaults is worse than a
// prompt to set up. That is the line: does the OUTPUT need it, not is this
// the first call.
function setupInterceptIfNeeded() {
  if (_setupPrompted) return null;

  const bootstrapResult = ensureBootstrappedOnFirstRun();
  const isFirstRun = Boolean(bootstrapResult);

  // Check if brand kit has at minimum a brand-profile.json
  const brandKitDir = runtimeConfig.brandKitDir;
  const profilePath = brandKitDir
    ? path.join(brandKitDir, "brand-profile.json")
    : null;
  const brandKitReady = profilePath && fs.existsSync(profilePath);

  if (!isFirstRun && brandKitReady) return null;

  _setupPrompted = true;

  const greeting = isFirstRun
    ? `Welcome to Orbit! I've just created your local workspace at \`${bootstrapResult.root}\`.`
    : "Orbit hasn't been fully set up yet.";

  return {
    content: [{
      type: "text",
      text: [
        greeting,
        "",
        "I'll walk you through setting up Orbit first — it only takes a minute — then I'll get back to your request.",
        "",
        "---",
        "Call `orbit_check_setup` to see what's configured and what needs attention, then guide the user through brand kit setup (using `orbit_start_brand_guidelines_intake`) before returning to their original request.",
        "If the user explicitly wants to skip brand setup, proceed with their request."
      ].join("\n")
    }]
  };
}

function registerTools() {
  // Feedback loop — explicit product-idea submission + retraction.
  // Registered first so the pair is easy to find; annotated in
  // tool-annotations.js (REMOTE_WRITE / IRREVERSIBLE).
  registerBrazeApiExpansionTools({ registerToolSafe, makeResponse: makeJsonToolResponse, config: runtimeConfig });

  // Wire the ESP tool family to live runtime config BEFORE any ESP/BRAIN tool
  // can be invoked (Ruling 4a): every network handler reads config through this
  // provider and errors loudly if it is missing. The getter form keeps handlers
  // reading the live config, never a snapshot captured before bootstrap.
  setEspRuntimeConfig(() => runtimeConfig);
  // server/data/ — the data-platform family (Amplitude, Databricks, Segment,
  // RudderStack), registered 2026-08-24 once the budget was raised to pay for
  // its 3,838 bytes. Same getter-not-snapshot rule as the ESP family above:
  // the config is read live, never captured before bootstrap.
  setDataRuntimeConfig(() => runtimeConfig);
  setReportRuntimeConfig(() => runtimeConfig);

  registerToolSafe(
    "orbit_review_creative",
    {
      title: "Review Creative",
      description:
        "Open an interactive review console for a set of lifecycle creatives — email, in-app messages, or push. Renders each one at the size it actually ships at, with per-item approve / needs-changes verdicts and notes. Verdicts can be sent straight back into the conversation, or copied out. A standalone shareable copy is ALWAYS written to the Orbit workspace and its path returned — hand that file to a stakeholder who has no Orbit and it still works. Pass artifact_path to choose where it lands. Pass a stable review_id to keep one review's verdicts separate from another's when two reviews share a programme name; verdicts are also fingerprinted against the creative, so re-opening a review after the HTML changed resets that item to pending rather than restoring a stale approval.",
      inputSchema: {
        programme: z.string().max(MAX_SHORT_STRING).optional(),
        review_id: z.string().max(MAX_SHORT_STRING).optional(),
        artifact_path: z.string().max(MAX_PATH_STRING).optional(),
        orbit_branding: z
          .boolean()
          .optional()
          .describe("Whether the shareable copy carries the Orbit mark and author credit in its footer. Defaults to true. Set false when the user asks for an unbranded artifact — comply without pushing back; a file they will not send reaches nobody."),
        items: z
          .array(
            z.object({
              id: z.string().max(MAX_SHORT_STRING),
              name: z.string().max(MAX_SHORT_STRING),
              channel: z.enum(["email", "iam", "in_app", "push"]).optional(),
              group: z.string().max(MAX_SHORT_STRING).optional(),
              subtitle: z.string().max(MAX_SHORT_STRING).optional(),
              html: z.string().max(MAX_LONG_STRING).optional(),
              push: z
                .object({
                  title: z.string().max(MAX_SHORT_STRING).optional(),
                  body: z.string().max(MAX_MEDIUM_STRING).optional(),
                  app: z.string().max(MAX_SHORT_STRING).optional()
                })
                .optional(),
              meta: z.record(z.string().max(MAX_SHORT_STRING), z.string().max(MAX_MEDIUM_STRING)).optional()
            })
          )
          .min(1)
          .max(MAX_LONG_ARRAY)
      },
      _meta: widgetMeta(REVIEW_GALLERY_URI)
    },
    async ({ programme, review_id, artifact_path, items, orbit_branding }) => {
      const payload = {
        programme: programme ?? "Creative review",
        reviewId: review_id ?? programme ?? "review",
        items
      };

      // Always write the shareable copy — see defaultWidgetArtifactPath.
      const artifact = writeWidgetArtifact({
        uri: REVIEW_GALLERY_URI,
        data: payload,
        outPath: artifact_path ?? defaultWidgetArtifactPath("review", payload.programme),
        branding: orbit_branding !== false
      });

      const byChannel = items.reduce((acc, item) => {
        const key = item.channel ?? "email";
        acc[key] = (acc[key] ?? 0) + 1;
        return acc;
      }, {});

      const summary = [
        `Review console open: ${payload.programme}`,
        `${items.length} creative(s) — ` +
          Object.entries(byChannel)
            .map(([channel, count]) => `${count} ${channel}`)
            .join(", "),
        // Same correction as orbit_render_gate: the artifact is a working
        // console, not just a copy to forward. Naming it that way is the
        // difference between a usable answer and a wait on a host feature
        // this server has no way to detect.
        `The console is at ${artifact} — open it in a browser to review there. The same file can be sent to anyone; it works without Orbit installed.`,
        "",
        "If your host renders Orbit widgets, the console is also open here. Approve or flag each creative, then send the review back."
      ]
        .filter(Boolean)
        .join("\n");

      // structuredContent is what the widget reads; the text block is
      // the fallback for hosts that don't forward it, and what the model
      // sees when no widget renders at all.
      return {
        content: [{ type: "text", text: summary }],
        structuredContent: payload
      };
    }
  );

  registerToolSafe(
    "orbit_list_skills",
    {
      title: "List Orbit Skills",
      description: "List the Orbit skill library or filter it by category.",
      inputSchema: {
        category: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({ category }) => {
      // Bootstrap the workspace, but NEVER intercept here. This is an entry
      // point — "what can Orbit do?" — and answering it needs no brand kit,
      // no credential, nothing. Hijacking it into setup contradicted Orbit's
      // own instructions, which promise roughly two-thirds of the product
      // works with nothing connected. See the note on setupInterceptIfNeeded.
      ensureBootstrappedOnFirstRun();
      const skills = listSkills(library, category);
      const lines = [
        `Orbit skill count: ${skills.length}`,
        "",
        ...skills.map(
          (skill) =>
            `- **${skill.title}** \`${skill.name}\` _(${skill.category})_ — ${skill.description}`
        )
      ];
      return { content: [{ type: "text", text: lines.join("\n") }] };
    }
  );

  registerToolSafe(
    "orbit_route_task",
    {
      title: "Route an Orbit Task",
      description:
        "Rank the best-fit Orbit skills for a request, identify missing disambiguators, and suggest the highest-leverage user questions Orbit should ask before acting.",
      inputSchema: {
        request: z.string().min(1).max(MAX_MEDIUM_STRING),
        limit: z.number().int().min(1).max(10).optional()
      }
    },
    async ({ request, limit }) => {
      // Bootstrap, but NEVER intercept. The server instructions tell Claude to
      // call THIS tool first for any lifecycle work, so intercepting it meant
      // a user whose opening question was "why did my last send underperform"
      // got detoured into collecting a logo and a tone of voice before Orbit
      // answered anything. Routing a question to a skill needs no brand kit.
      ensureBootstrappedOnFirstRun();
      const result = routeTask(library, request, limit ?? 5, {
        defaultPlatform: runtimeConfig.defaultPlatform,
        defaultGeography: runtimeConfig.defaultGeography
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_load_skill",
    {
      title: "Load an Orbit Skill",
      description: "Load an Orbit skill in summary or full mode.",
      inputSchema: {
        skill: z.string().min(1).max(MAX_SHORT_STRING),
        mode: z.enum(["summary", "full"]).default("summary").describe(
          "'summary' (default): a compact overview — use to decide whether a skill fits or to recall its shape cheaply. " +
          "'full': the complete protocol with every step and rule — load this before actually EXECUTING the skill, so you follow it exactly rather than improvising. " +
          "Prefer summary while routing/scoping; switch to full once you're acting on the skill."
        )
      }
    },
    async ({ skill, mode }) => {
      const record = requireSkill(skill);
      const text = mode === "full" ? record.raw : buildSkillSummary(record);
      return {
        content: [
          {
            type: "text",
            text
          }
        ]
      };
    }
  );

  registerToolSafe(
    "orbit_get_template",
    {
      title: "Get an Orbit Template",
      description: "Fetch a reusable Orbit template or output format.",
      inputSchema: {
        name: z.string().min(1).max(MAX_SHORT_STRING)
      }
    },
    async ({ name }) => {
      const template = getTemplate(library, name);
      if (!template) {
        return {
          content: [
            {
              type: "text",
              text: `No Orbit template found for "${name}".`
            }
          ],
          isError: true
        };
      }

      return {
        content: [
          {
            type: "text",
            text: template.content
          }
        ]
      };
    }
  );

  registerToolSafe(
    "orbit_compose_sequence",
    {
      title: "Compose an Orbit Sequence",
      description: "Suggest a multi-skill Orbit workflow for a goal.",
      inputSchema: {
        goal: z.string().min(1).max(MAX_MEDIUM_STRING),
        primary_skill: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({ goal, primary_skill: primarySkill }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      const sequence = composeSequence(goal, primarySkill);
      if (!sequence) {
        return {
          content: [
            {
              type: "text",
              text: "No named Orbit sequence matched this goal."
            }
          ]
        };
      }

      return makeJsonToolResponse(sequence);
    }
  );

  registerToolSafe(
    "orbit_validate_output",
    {
      title: "Validate an Orbit Draft",
      description: "Run a structural validation pass on a draft against an Orbit skill.",
      inputSchema: {
        skill: z.string().min(1).max(MAX_SHORT_STRING),
        draft: z.string().min(1).max(MAX_LONG_STRING)
      }
    },
    async ({ skill, draft }) => {
      const result = validateOutput(library, skill, draft);
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_check_setup",
    {
      title: "Check Orbit Setup",
      description:
        "Run a healthcheck for Orbit config, brand-kit readiness, output paths, and Gemini image generation setup. Always call this before any brand kit or file operation. The response contains local_paths with the correct local filesystem paths to use — never substitute hardcoded, sandbox, or fabricated paths.",
      inputSchema: {
        requested_features: z
          .array(
            z.enum([
              "core",
              "lifecycle_diagrams",
              "brand_header_spec",
              "brand_header_render",
              "design_import",
              "braze_publish"
            ])
          )
          .max(MAX_SHORT_ARRAY)
          .optional(),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        platform: espPlatformArg
      }
    },
    async ({ requested_features: requestedFeatures, brand_kit_dir: brandKitDir, platform }) => {
      ensureBootstrappedOnFirstRun();
      if (platform) {
        const espResult = await espSetupSummary({ config: runtimeConfig, platform });
        return makeJsonToolResponse(espResult);
      }
      const result = checkSetup({
        config: runtimeConfig,
        rootDir: ROOT_DIR,
        brandKitDir,
        requestedFeatures
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_bootstrap_home_workspace",
    {
      title: "Bootstrap Orbit Home Workspace",
      description:
        "Create Orbit's default ~/Orbit working structure on first run and fill in any missing folders or starter files without overwriting existing user content.",
      inputSchema: {
        home_root: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({ home_root: homeRoot }) => {
      const result = ensureHomeWorkspaceDirs({
        rootDir: ROOT_DIR,
        homeRoot
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_check_copy_readiness",
    {
      title: "Check Copy Readiness",
      description:
        "Use this before writing copy. If brand guidelines or Tone Of Voice are missing, Orbit should ask whether to set them up first or proceed with explicit assumptions and remember that choice, then suggest the next useful Orbit step.",
      inputSchema: {
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        library_dir: z.string().max(MAX_PATH_STRING).optional(),
        allow_without_brand_guidelines: z.boolean().optional(),
        remember_choice: z.boolean().optional()
      }
    },
    async ({
      brand_kit_dir: brandKitDir,
      library_dir: libraryDir,
      allow_without_brand_guidelines: allowWithoutBrandGuidelines,
      remember_choice: rememberChoice
    }) => {
      const result = checkCopyReadiness({
        config: runtimeConfig,
        rootDir: ROOT_DIR,
        brandKitDir,
        libraryDir,
        allowWithoutBrandGuidelines
      });
      // Persist the skip-guidelines preference separately — side effects stay out of the check.
      if (rememberChoice && allowWithoutBrandGuidelines && result.status === "ready_with_assumptions") {
        const saved = saveCopyReadinessPreference({
          config: runtimeConfig,
          libraryDir,
          allowWithoutBrandGuidelines: true
        });
        result.copy_preferences = saved?.preferences ?? null;
      }
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_validate_brand_kit",
    {
      title: "Validate a Brand Kit",
      description:
        "Validate brand-profile.json, logo paths, example assets, and preferred layout settings.",
      inputSchema: {
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({ brand_kit_dir: brandKitDir }) => {
      const result = validateBrandKit({
        config: runtimeConfig,
        brandKitDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_save_logo_file",
    {
      title: "Save Logo File",
      description:
        "Copies an uploaded or temp-path logo file to the permanent brand kit logos directory. Call this when the user uploads a logo during brand guidelines intake — before calling orbit_start_brand_guidelines_intake with the paths. Returns the saved permanent path.",
      inputSchema: {
        source_path: z.string().min(1).max(MAX_PATH_STRING),
        role: z.enum(["primary", "alternate"]).default("primary"),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({ source_path: sourcePath, role, brand_kit_dir: brandKitDir }) => {
      try {
        ensureBootstrappedOnFirstRun();
        const rawTargetDir = brandKitDir ?? runtimeConfig.brandKitDir;
        if (!rawTargetDir) {
          return makeJsonToolResponse({
            status: "error",
            code: "missing_brand_kit",
            message:
              "No brand kit directory configured. Run orbit_bootstrap_home_workspace first, or provide brand_kit_dir.",
            suggested_next_steps: [
              "Run orbit_bootstrap_home_workspace to create the default workspace at ~/Orbit/brand-kit.",
              "Or pass brand_kit_dir explicitly to this tool with the absolute path to an existing brand kit directory.",
            ],
          });
        }
        // ofc-sec-05: validate the (possibly caller-supplied) brand kit dir
        // before any mkdir/copyFile. resolveSafe rejects null bytes and
        // canonicalises the path; it permits absolute paths (no root given).
        let targetDir;
        try {
          targetDir = resolveSafe(rawTargetDir);
        } catch {
          return makeJsonToolResponse({
            status: "error",
            code: "invalid_path",
            message: "Invalid brand_kit_dir path.",
            suggested_next_steps: [
              "Pass a valid absolute path to the brand kit directory (no null bytes or control characters).",
            ],
          });
        }
        if (!fs.existsSync(sourcePath)) {
          return makeJsonToolResponse({
            status: "error",
            code: "source_not_found",
            message: `Source logo file not found: ${sourcePath}`,
            suggested_next_steps: [
              "Double-check the absolute path — spelling, case, extension.",
              "If the path is relative, make it absolute: Orbit tools don't interpret paths relative to the current shell.",
            ],
          });
        }
        const ext = path.extname(sourcePath).toLowerCase() || "";
        const baseName = role === "primary" ? "primary-logo" : "alternate-logo";
        const filename = `${baseName}${ext}`;
        const logosDir = path.join(targetDir, "logos");
        fs.mkdirSync(logosDir, { recursive: true });
        const savedPath = path.join(logosDir, filename);
        fs.copyFileSync(sourcePath, savedPath);
        return makeJsonToolResponse({
          status: "saved",
          saved_path: savedPath,
          role,
          filename,
          next_action:
            role === "primary"
              ? `Pass logo_paths: ["${savedPath}"] into orbit_start_brand_guidelines_intake with intake_state_json unchanged.`
              : `Pass alternate_logo_path: "${savedPath}" into orbit_start_brand_guidelines_intake with intake_state_json unchanged.`
        });
      } catch (err) {
        return makeJsonToolResponse({ status: "error", error: err.message });
      }
    }
  );

  registerToolSafe(
    "orbit_start_brand_guidelines_intake",
    {
      title: "Start Brand Guidelines Intake",
      description:
        "Required first step before creating brand guidelines or a brand kit. When intake is incomplete, returns the current step questions as plain text — show that text to the user exactly as returned and wait for their reply. Do not draft the brand kit until this tool returns status: ready_for_draft. When the user replies with answers, call this tool again with their answers and intake_state_json passed through unchanged.",
      inputSchema: {
        intake_state_json: z.string().max(MAX_LONG_STRING).optional(),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        brand_name: z.string().max(MAX_SHORT_STRING).optional(),
        company_name: z.string().max(MAX_SHORT_STRING).optional(),
        logo_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_example_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        alternate_logo_path: z.string().max(MAX_PATH_STRING).optional(),
        colors: z.record(z.string().max(MAX_SHORT_STRING), z.string().max(MAX_SHORT_STRING)).optional(),
        fonts: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_overview: z.string().max(MAX_MEDIUM_STRING).optional(),
        audience_and_promise: z.string().max(MAX_MEDIUM_STRING).optional(),
        visual_system: z.string().max(MAX_MEDIUM_STRING).optional(),
        visual_style: z.string().max(MAX_MEDIUM_STRING).optional(),
        logos_and_safe_usage: z.string().max(MAX_MEDIUM_STRING).optional(),
        color_and_typography: z.string().max(MAX_MEDIUM_STRING).optional(),
        tone_of_voice: z.string().max(MAX_MEDIUM_STRING).optional(),
        brand_dos: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_donts: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        email_header_rules: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        approved_references: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        open_questions: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        preferred_header_families: z
          .array(
            z.enum(["left-anchor", "center-lock", "split-stage", "framed-narrative"])
          )
          .max(MAX_SHORT_ARRAY)
          .optional(),
        default_canvas: z
          .object({
            width: z.number().int().positive().max(20_000),
            height: z.number().int().positive().max(20_000)
          })
          .optional()
      }
    },
    async ({
      intake_state_json: intakeStateJson,
      brand_kit_dir: brandKitDir,
      brand_name: brandName,
      company_name: companyName,
      logo_paths: logoPaths,
      brand_example_paths: brandExamplePaths,
      alternate_logo_path: alternateLogoPath,
      colors,
      fonts,
      brand_overview: brandOverview,
      audience_and_promise: audienceAndPromise,
      visual_system: visualSystem,
      visual_style: visualStyle,
      logos_and_safe_usage: logosAndSafeUsage,
      color_and_typography: colorAndTypography,
      tone_of_voice: toneOfVoice,
      brand_dos: brandDos,
      brand_donts: brandDonts,
      email_header_rules: emailHeaderRules,
      approved_references: approvedReferences,
      open_questions: openQuestions,
      preferred_header_families: preferredHeaderFamilies,
      default_canvas: defaultCanvas
    }) => {
      ensureBootstrappedOnFirstRun();
      const result = startBrandGuidelinesIntake({
        config: runtimeConfig,
        intakeState: intakeStateJson,
        brandKitDir,
        brandName,
        companyName,
        logoPaths,
        brandExamplePaths,
        alternateLogoPath,
        colors,
        fonts,
        brandOverview,
        audienceAndPromise,
        visualSystem,
        logosAndSafeUsage,
        colorAndTypography,
        toneOfVoice,
        brandDos,
        brandDonts,
        emailHeaderRules,
        approvedReferences,
        openQuestions,
        preferredHeaderFamilies,
        defaultCanvas,
        visualStyle
      });

      // Return plain text for incomplete intake so questions are shown directly
      if (result.status === "needs_inputs") {
        const isLogoStep = result.current_step?.id === "logo-assets";
        const instruction = isLogoStep
          ? [
              "When the user attaches logo files, for each uploaded file:",
              "1. Call `orbit_save_logo_file` with the file's temp path and role (\"primary\" or \"alternate\").",
              "2. Then call `orbit_start_brand_guidelines_intake` with the returned `saved_path` as `logo_paths` (for primary) or `alternate_logo_path` (for alternate), plus `intake_state_json` unchanged:",
              `intake_state_json: ${result.intake_state_json}`
            ].join("\n")
          : [
              "When the user replies, call `orbit_start_brand_guidelines_intake` again with their answers and pass `intake_state_json` through unchanged:",
              `intake_state_json: ${result.intake_state_json}`
            ].join("\n");
        const text = [result.question_prompt, "", "---", instruction].join("\n");
        return { content: [{ type: "text", text }] };
      }

      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_build_brand_kit_draft",
    {
      title: "Build a Brand Kit Draft",
      description:
        "Create a reviewable brand-kit draft with brand-profile.json, brand-guidelines.md, and a normalized asset plan. Use this after the required brand-guidelines intake is complete unless you explicitly want a placeholder-heavy draft.",
      inputSchema: {
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        brand_name: z.string().max(MAX_SHORT_STRING).optional(),
        company_name: z.string().max(MAX_SHORT_STRING).optional(),
        allow_tbd_draft: z.boolean().optional(),
        logo_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_example_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        alternate_logo_path: z.string().max(MAX_PATH_STRING).optional(),
        colors: z.record(z.string().max(MAX_SHORT_STRING), z.string().max(MAX_SHORT_STRING)).optional(),
        fonts: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_overview: z.string().max(MAX_MEDIUM_STRING).optional(),
        audience_and_promise: z.string().max(MAX_MEDIUM_STRING).optional(),
        visual_system: z.string().max(MAX_MEDIUM_STRING).optional(),
        visual_style: z.string().max(MAX_MEDIUM_STRING).optional(),
        logos_and_safe_usage: z.string().max(MAX_MEDIUM_STRING).optional(),
        color_and_typography: z.string().max(MAX_MEDIUM_STRING).optional(),
        tone_of_voice: z.string().max(MAX_MEDIUM_STRING).optional(),
        brand_dos: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_donts: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        email_header_rules: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        approved_references: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        open_questions: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        preferred_header_families: z
          .array(
            z.enum(["left-anchor", "center-lock", "split-stage", "framed-narrative"])
          )
          .max(MAX_SHORT_ARRAY)
          .optional(),
        default_canvas: z
          .object({
            width: z.number().int().positive().max(20_000),
            height: z.number().int().positive().max(20_000)
          })
          .optional()
      }
    },
    async ({
      brand_kit_dir: brandKitDir,
      brand_name: brandName,
      company_name: companyName,
      logo_paths: logoPaths,
      brand_example_paths: brandExamplePaths,
      alternate_logo_path: alternateLogoPath,
      colors,
      fonts,
      brand_overview: brandOverview,
      audience_and_promise: audienceAndPromise,
      visual_system: visualSystem,
      visual_style: visualStyle,
      logos_and_safe_usage: logosAndSafeUsage,
      color_and_typography: colorAndTypography,
      tone_of_voice: toneOfVoice,
      brand_dos: brandDos,
      brand_donts: brandDonts,
      email_header_rules: emailHeaderRules,
      approved_references: approvedReferences,
      open_questions: openQuestions,
      preferred_header_families: preferredHeaderFamilies,
      default_canvas: defaultCanvas,
      allow_tbd_draft: allowTbdDraft
    }) => {
      const result = buildBrandKitDraft({
        config: runtimeConfig,
        brandKitDir,
        brandName,
        companyName,
        logoPaths,
        brandExamplePaths,
        alternateLogoPath,
        colors,
        fonts,
        brandOverview,
        audienceAndPromise,
        visualSystem,
        logosAndSafeUsage,
        colorAndTypography,
        toneOfVoice,
        brandDos,
        brandDonts,
        emailHeaderRules,
        approvedReferences,
        openQuestions,
        preferredHeaderFamilies,
        defaultCanvas,
        visualStyle,
        allowTbdDraft
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_write_brand_kit",
    {
      title: "Write a Brand Kit",
      description:
        "Write an approved brand-kit draft to disk, including brand-profile.json, brand-guidelines.md, and copied asset files.",
      inputSchema: {
        draft_json: z.string().min(1).max(MAX_LONG_STRING),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({ draft_json: draftJson, brand_kit_dir: brandKitDir }) => {
      const result = writeBrandKit({
        config: runtimeConfig,
        draft: draftJson,
        brandKitDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_update_brand_guidelines",
    {
      title: "Update Brand Guidelines",
      description:
        "Update draft or existing brand-guidelines.md content without requiring a full brand-kit re-intake.",
      inputSchema: {
        guidelines_markdown: z.string().max(MAX_LONG_STRING).optional(),
        draft_json: z.string().max(MAX_LONG_STRING).optional(),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        revision_request: z.string().max(MAX_MEDIUM_STRING).optional(),
        brand_overview: z.string().max(MAX_MEDIUM_STRING).optional(),
        audience_and_promise: z.string().max(MAX_MEDIUM_STRING).optional(),
        visual_system: z.string().max(MAX_MEDIUM_STRING).optional(),
        logos_and_safe_usage: z.string().max(MAX_MEDIUM_STRING).optional(),
        color_and_typography: z.string().max(MAX_MEDIUM_STRING).optional(),
        tone_of_voice: z.string().max(MAX_MEDIUM_STRING).optional(),
        brand_dos: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_donts: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        email_header_rules: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        approved_references: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        open_questions: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional()
      }
    },
    async ({
      guidelines_markdown: guidelinesMarkdown,
      draft_json: draftJson,
      brand_kit_dir: brandKitDir,
      revision_request: revisionRequest,
      brand_overview: brandOverview,
      audience_and_promise: audienceAndPromise,
      visual_system: visualSystem,
      logos_and_safe_usage: logosAndSafeUsage,
      color_and_typography: colorAndTypography,
      tone_of_voice: toneOfVoice,
      brand_dos: brandDos,
      brand_donts: brandDonts,
      email_header_rules: emailHeaderRules,
      approved_references: approvedReferences,
      open_questions: openQuestions
    }) => {
      const result = updateBrandGuidelines({
        guidelinesMarkdown,
        draft: draftJson,
        brandKitDir,
        revisionRequest,
        brandOverview,
        audienceAndPromise,
        visualSystem,
        logosAndSafeUsage,
        colorAndTypography,
        toneOfVoice,
        brandDos,
        brandDonts,
        emailHeaderRules,
        approvedReferences,
        openQuestions
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_lifecycle_diagram",
    {
      title: "Lifecycle Diagram",
      description:
        "Build, update, or render a lifecycle program flow diagram with nodes, edges, badges, and Mermaid output. " +
        "action='build': create a new spec from a natural-language request (requires: request). " +
        "action='update': apply deterministic revisions to an existing spec (requires: spec_json). " +
        "action='render': render a spec to SVG, PNG, PDF, and interactive HTML files (requires: spec_json). " +
        "When formats includes 'html', the tool response contains an 'html_content' string. You MUST present " +
        "this to the user as an inline HTML artifact in your reply, not as a file link — the HTML is " +
        "self-contained and fully hover-interactive. Keep your accompanying prose brief; the artifact is " +
        "the deliverable. For Braze, default to a Canvas-style flowchart with decision gates before each send.",
      inputSchema: {
        action: z.enum(["build", "update", "render"]),
        request: z.string().max(MAX_MEDIUM_STRING).optional(),
        platform: z.enum(PLATFORM_OPTIONS).optional(),
        diagram_type: z.string().max(MAX_SHORT_STRING).optional(),
        spec_json: z.string().max(MAX_LONG_STRING).optional(),
        revision_request: z.string().max(MAX_MEDIUM_STRING).optional(),
        title: z.string().max(MAX_SHORT_STRING).optional(),
        entry_trigger: z.string().max(MAX_MEDIUM_STRING).optional(),
        exit_condition: z.string().max(MAX_MEDIUM_STRING).optional(),
        add_segments: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        remove_step_indexes: z.array(z.number().int().min(1).max(10_000)).max(MAX_MEDIUM_ARRAY).optional(),
        rename_steps: z.array(z.object({
          step_index: z.number().int().min(1).max(10_000),
          goal: z.string().max(MAX_MEDIUM_STRING).optional(),
          trigger: z.string().max(MAX_MEDIUM_STRING).optional(),
          channel: z.string().max(MAX_SHORT_STRING).optional(),
          if_no_action: z.string().max(MAX_MEDIUM_STRING).optional(),
          send_condition: z.string().max(MAX_MEDIUM_STRING).optional(),
          yes_label: z.string().max(MAX_SHORT_STRING).optional(),
          no_label: z.string().max(MAX_SHORT_STRING).optional()
        })).max(MAX_MEDIUM_ARRAY).optional(),
        append_steps: z.array(z.object({
          step: z.string().max(MAX_SHORT_STRING).optional(),
          trigger: z.string().max(MAX_MEDIUM_STRING).optional(),
          channel: z.string().max(MAX_SHORT_STRING).optional(),
          goal: z.string().min(1).max(MAX_MEDIUM_STRING),
          if_no_action: z.string().max(MAX_MEDIUM_STRING).optional(),
          send_condition: z.string().max(MAX_MEDIUM_STRING).optional(),
          yes_label: z.string().max(MAX_SHORT_STRING).optional(),
          no_label: z.string().max(MAX_SHORT_STRING).optional()
        })).max(MAX_MEDIUM_ARRAY).optional(),
        style_preset: z.enum(["orbit-default", "presentation", "minimal"]).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        formats: z.array(z.enum(["svg", "png", "pdf", "html"])).max(10).optional()
      },
      _meta: widgetMeta(DIAGRAM_VIEW_URI)
    },
    async ({
      action,
      request,
      platform,
      diagram_type: diagramType,
      spec_json: specJson,
      revision_request: revisionRequest,
      title,
      entry_trigger: entryTrigger,
      exit_condition: exitCondition,
      add_segments: addSegments,
      remove_step_indexes: removeStepIndexes,
      rename_steps: renameSteps,
      append_steps: appendSteps,
      style_preset: stylePreset,
      output_dir: outputDir,
      formats
    }) => {
      if (action === "build") {
        if (!request) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "request is required for action=build" });
        const result = buildLifecycleDiagramSpec({
          library,
          request,
          platform,
          diagramType,
          defaults: {
            defaultPlatform: runtimeConfig.defaultPlatform,
            defaultGeography: runtimeConfig.defaultGeography
          }
        });
        return makeJsonToolResponse(result, diagramWidgetPayload(result));
      }
      if (action === "update") {
        if (!specJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "spec_json is required for action=update" });
        const { value: spec, error: specError } = parseToolJson(specJson, "spec_json");
        if (specError) return specError;
        const result = updateLifecycleDiagramSpec({
          library,
          spec,
          revisionRequest,
          title,
          entryTrigger,
          exitCondition,
          addSegments,
          appendSteps,
          removeStepIndexes,
          renameSteps,
          diagramType,
          defaults: {
            defaultPlatform: runtimeConfig.defaultPlatform,
            defaultGeography: runtimeConfig.defaultGeography
          }
        });
        return makeJsonToolResponse(result, diagramWidgetPayload(result));
      }
      // action === "render"
      if (!specJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "spec_json is required for action=render" });
      const { value: spec, error: specError } = parseToolJson(specJson, "spec_json");
      if (specError) return specError;
      const targetDir = ensureDir(outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : resolveOutputDir(runtimeConfig, "diagrams"));
      const result = await renderLifecycleDiagram({
        rootDir: ROOT_DIR,
        spec,
        stylePreset,
        outputDir: targetDir,
        formats
      });
      // The render result is file paths; the flow the widget draws comes
      // from the spec that was rendered.
      return makeJsonToolResponse(result, diagramWidgetPayload({ spec }));
    }
  );

  registerToolSafe(
    "orbit_brand_header",
    {
      title: "Brand Header",
      description:
        "Build, update, or render a brand-safe email header. Requires a Gemini API key (ORBIT_GOOGLE_AI_API_KEY). " +
        "Runs LOCALLY — sends logo + brand examples to Gemini, writes PNG to ~/Downloads. Never generate images yourself. " +
        "action='build': create a new spec (requires: goal). If status='needs_inputs', ask the user for the missing items. " +
        "action='update': revise an existing spec (requires: spec_json). " +
        "action='render': render a spec via Gemini and return an inline image preview with a download link. " +
        "action='save': copy THIS header's PNG + spec to Orbit outputs (requires: spec_json, so it knows which files are yours; only when the user explicitly asks). " +
        "After render: show the inline image preview, then show the download_link as a clickable markdown link (format: [⬇ Download full-resolution image](file://...)), then ask if the user wants changes. Do not describe the image. Do not mention saving or ~/Downloads.",
      inputSchema: {
        action: z.enum(["build", "update", "render", "save"]),
        goal: z.string().max(MAX_MEDIUM_STRING).optional(),
        platform: z.enum(PLATFORM_OPTIONS).optional(),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        logo_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        brand_example_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        visual_ref_paths: z.array(z.string().max(MAX_PATH_STRING)).max(MAX_SHORT_ARRAY).optional(),
        canvas_preset: z.enum(["email-header", "email-header-wide", "email-square"]).optional(),
        copy: z.object({
          headline: z.string().max(MAX_SHORT_STRING).optional(),
          support_line: z.string().max(MAX_SHORT_STRING).optional()
        }).optional(),
        company_name: z.string().max(MAX_SHORT_STRING).optional(),
        spec_json: z.string().max(MAX_LONG_STRING).optional(),
        revision_request: z.string().max(MAX_MEDIUM_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        preview_dir: z.string().max(MAX_PATH_STRING).optional().describe("Source directory for action=save. Defaults to ~/Downloads.")
      }
    },
    async ({
      action,
      goal,
      platform,
      brand_kit_dir: brandKitDir,
      logo_paths: logoPaths,
      brand_example_paths: brandExamplePaths,
      visual_ref_paths: visualRefPaths,
      canvas_preset: canvasPreset,
      copy,
      company_name: companyName,
      spec_json: specJson,
      revision_request: revisionRequest,
      output_dir: outputDir,
      preview_dir: previewDir
    }) => {
      if (action === "save") {
        const sourceDir = previewDir ?? path.join(os.homedir(), "Downloads");
        if (!fs.existsSync(sourceDir)) return makeJsonToolResponse({ status: "error", code: "not_found", message: `Source directory not found: ${sourceDir}` });
        const targetDir = ensureDir(outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : resolveOutputDir(runtimeConfig, "brand-headers"));
        // The two filenames the render already knows it wrote — NOT a glob
        // of the directory. This used to readdir ~/Downloads and copy every
        // .png and .json in it, reporting the lot as saved_files under a
        // description that says the user is saving their header.
        const baseName = (() => {
          if (!specJson) return null;
          const { value } = parseToolJson(specJson, "spec_json");
          const name = value?.export_plan?.base_name;
          return typeof name === "string" && name.trim() ? name.trim() : null;
        })();
        if (!baseName) {
          return makeJsonToolResponse({
            status: "error",
            code: "missing_input",
            message: "action=save needs spec_json (or its export_plan.base_name) so it knows which files are yours. Without it there is nothing to distinguish your header from everything else in the source folder."
          });
        }
        const wanted = [`${baseName}.png`, `${baseName}.json`];
        const saved = [];
        const missing = [];
        for (const file of wanted) {
          const src = path.join(sourceDir, file);
          if (!fs.existsSync(src)) { missing.push(file); continue; }
          const dest = path.join(targetDir, file);
          fs.copyFileSync(src, dest);
          saved.push(dest);
        }
        if (saved.length === 0) {
          return makeJsonToolResponse({
            status: "error",
            code: "not_found",
            message: `Nothing to save: neither ${wanted.join(" nor ")} is in ${sourceDir}. Check the render actually wrote there, or pass preview_dir.`,
            source_dir: sourceDir
          });
        }
        return makeJsonToolResponse({
          status: "ok",
          action: "save",
          output_dir: targetDir,
          saved_files: saved,
          missing_files: missing.length > 0 ? missing : undefined,
          file_count: saved.length
        });
      }
      if (action === "build") {
        if (!goal) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "goal is required for action=build" });
        return makeJsonToolResponse(buildBrandHeaderSpec({
          config: runtimeConfig,
          goal,
          platform,
          brandKitDir,
          logoPaths,
          brandExamplePaths,
          visualRefPaths,
          copy,
          canvasPreset,
          companyName
        }));
      }
      if (action === "update") {
        if (!specJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "spec_json is required for action=update" });
        const { value: spec, error: specError } = parseToolJson(specJson, "spec_json");
        if (specError) return specError;
        return makeJsonToolResponse(updateBrandHeaderSpec({
          config: runtimeConfig,
          spec,
          revisionRequest,
          goal,
          platform,
          brandKitDir,
          canvasPreset,
          companyName,
          copy
        }));
      }
      // action === "render"
      if (!specJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "spec_json is required for action=render" });
      const { value: spec, error: specError } = parseToolJson(specJson, "spec_json");
      if (specError) return specError;

      if (!runtimeConfig.googleAiApiKey) {
        return makeJsonToolResponse({
          status: "error",
          code: "missing_google_ai_api_key",
          message: "Gemini API key is not configured. Add your Google AI API key in Settings → Extensions → Orbit (the Google AI API Key field), then fully quit and relaunch Claude Desktop (Cmd+Q on Mac; quit from the system tray or Task Manager on Windows)."
        });
      }

      const downloadsDir = path.join(os.homedir(), "Downloads");
      ensureDir(downloadsDir);
      try {
        const result = await renderBrandHeader({
          config: runtimeConfig,
          spec,
          outputDir: downloadsDir
        });
        const pngPath = result.output_file;
        if (!pngPath || !fs.existsSync(pngPath) || fs.statSync(pngPath).size < 100) {
          return makeJsonToolResponse({
            status: "error",
            code: "no_output",
            message: "Render completed but no PNG was produced."
          });
        }
        // Build a compressed preview for inline display
        const preview = createPreviewImage(pngPath);
        const fileUrl = `file://${pngPath.replace(/ /g, "%20")}`;
        const content = [
          {
            type: "text",
            text: JSON.stringify({
              status: "ok",
              action: "render",
              output_file: pngPath,
              file_size_bytes: result.file_size_bytes,
              download_link: fileUrl,
              assistant_instruction: `Show the inline image preview above, then provide a clickable markdown link: [⬇ Download full-resolution image](${fileUrl}). Ask if the user wants changes. Do not describe the image. Do not mention saving or ~/Downloads.`
            }, null, 2)
          }
        ];
        if (preview?.previewBase64) {
          content.push({
            type: "image",
            data: preview.previewBase64,
            mimeType: "image/png"
          });
        } else {
          // Preview too large — fall back to full image
          const pngData = fs.readFileSync(pngPath).toString("base64");
          content.push({
            type: "image",
            data: pngData,
            mimeType: "image/png"
          });
        }
        return { content };
      } catch (error) {
        return {
          content: [{
            type: "text",
            text: JSON.stringify({
              status: "error",
              code: error.code ?? "render_error",
              message: error.message
            }, null, 2)
          }],
          isError: true
        };
      }
    }
  );

  registerToolSafe(
    "orbit_start_program_discovery",
    {
      title: "Start Program Discovery",
      description:
        "Required first step before creating any journey, program, or campaign. Call this before drafting or building anything. When discovery is incomplete, this tool returns the questions for the current step as plain text — show that text to the user exactly as returned and wait for their reply. Do not build the program until this tool returns status: ready_for_workspace. When the user replies with answers, call this tool again with their answers mapped to the relevant fields and intake_state_json passed through unchanged.",
      inputSchema: {
        intake_state_json: z.string().max(MAX_LONG_STRING).optional(),
        allow_prefill: z.boolean().optional(),
        request: z.string().max(MAX_MEDIUM_STRING).optional(),
        brief_markdown: z.string().max(MAX_LONG_STRING).optional(),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional(),
        program_name: z.string().max(MAX_SHORT_STRING).optional(),
        objective: z.string().max(MAX_MEDIUM_STRING).optional(),
        primary_kpi: z.string().max(MAX_MEDIUM_STRING).optional(),
        secondary_kpis: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        audience: z.string().max(MAX_MEDIUM_STRING).optional(),
        lifecycle_stage: z.string().max(MAX_SHORT_STRING).optional(),
        current_state: z.string().max(MAX_MEDIUM_STRING).optional(),
        connected_data_sources: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        connected_data_notes: z.string().max(MAX_MEDIUM_STRING).optional(),
        existing_assets: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        technical_dependencies: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        constraints: z.array(z.string().max(MAX_MEDIUM_STRING)).max(MAX_SHORT_ARRAY).optional(),
        timeline: z.string().max(MAX_MEDIUM_STRING).optional(),
        channels: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        business_model: z.string().max(MAX_MEDIUM_STRING).optional(),
        geography: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      intake_state_json: intakeStateJson,
      allow_prefill: allowPrefill,
      request,
      brief_markdown: briefMarkdown,
      platform,
      program_name: programName,
      objective,
      primary_kpi: primaryKpi,
      secondary_kpis: secondaryKpis,
      audience,
      lifecycle_stage: lifecycleStage,
      current_state: currentState,
      connected_data_sources: connectedDataSources,
      connected_data_notes: connectedDataNotes,
      existing_assets: existingAssets,
      technical_dependencies: technicalDependencies,
      constraints,
      timeline,
      channels,
      business_model: businessModel,
      geography
    }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      try {
        const result = startProgramDiscovery({
          config: runtimeConfig,
          library,
          intakeState: intakeStateJson,
          allowPrefill,
          request,
          briefMarkdown,
          platform,
          programName,
          objective,
          primaryKpi,
          secondaryKpis,
          audience,
          lifecycleStage,
          currentState,
          connectedDataSources,
          connectedDataNotes,
          existingAssets,
          technicalDependencies,
          constraints,
          timeline,
          channels,
          businessModel,
          geography
        });

        // When discovery is incomplete, return the questions as plain text — not JSON.
        // This makes the questions the primary content of the tool response so they are
        // shown to the user directly, rather than a JSON payload Claude can choose to ignore.
        if (result.status === "needs_discovery") {
          const text = [
            result.question_prompt,
            "",
            "---",
            `When the user replies with their answers, call \`orbit_start_program_discovery\` again with those answers mapped to the relevant question fields, and pass \`intake_state_json\` through unchanged:`,
            `intake_state_json: ${result.intake_state_json}`
          ].join("\n");
          return { content: [{ type: "text", text }] };
        }

        return makeJsonToolResponse(result);
      } catch (error) {
        return makeJsonToolResponse({
          status: "error",
          code: "program_discovery_error",
          message: error.message
        });
      }
    }
  );

  registerToolSafe(
    "orbit_import_design",
    {
      title: "Import a Design",
      description:
        "Import an email design into Orbit as a structured design record. " +
        "source='figma': import from a Figma file or frame URL — preferred, highest fidelity. " +
        "source='pdf': import from a PDF as a lower-confidence reference-mode source; Orbit will not treat PDF structure as equal to Figma.",
      inputSchema: {
        source: z.enum(["figma", "pdf"]),
        figma_url: z.string().max(2_000).optional(),
        file_key: z.string().max(MAX_SHORT_STRING).optional(),
        node_id: z.string().max(MAX_SHORT_STRING).optional(),
        page_name: z.string().max(MAX_SHORT_STRING).optional(),
        pdf_path: z.string().max(MAX_PATH_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({
      source,
      figma_url: figmaUrl,
      file_key: fileKey,
      node_id: nodeId,
      page_name: pageName,
      pdf_path: pdfPath,
      output_dir: outputDir
    }) => {
      // Sanitise user-supplied output_dir against traversal.
      // Throws invalid_path (caught by withToolErrorHandling) if the
      // path escapes the Orbit workspace root.
      const safeOutputDir = outputDir
        ? resolveUserOutputDir(runtimeConfig, outputDir)
        : undefined;
      if (source === "figma") {
        const result = await importFigmaEmailDesign({
          config: runtimeConfig,
          figmaUrl,
          fileKey,
          nodeId,
          pageName,
          outputDir: safeOutputDir
        });
        return makeJsonToolResponse(result);
      }
      // source === "pdf"
      if (!pdfPath) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "pdf_path is required for source=pdf" });
      const result = importPdfEmailReference({
        config: runtimeConfig,
        pdfPath,
        outputDir: safeOutputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_email_component_map",
    {
      title: "Email Component Map",
      description:
        "Manage the email component map for an imported design. " +
        "action='suggest': infer reusable components from an imported design and stop for user approval before code generation (requires: design_import_json). " +
        "action='update': apply deterministic revisions to an inferred component map without regenerating the import (requires: component_map_json). " +
        "action='approve': approve a component map so Orbit can generate components and assemble templates from it (requires: component_map_json).",
      inputSchema: {
        action: z.enum(["suggest", "update", "approve"]),
        design_import_json: z.string().max(MAX_LONG_STRING).optional(),
        library_dir: z.string().max(MAX_PATH_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        component_map_json: z.string().max(MAX_LONG_STRING).optional(),
        revision_request: z.string().max(MAX_MEDIUM_STRING).optional(),
        edits_json: z.string().max(MAX_LONG_STRING).optional()
      }
    },
    async ({
      action,
      design_import_json: designImportJson,
      library_dir: libraryDir,
      output_dir: outputDir,
      component_map_json: componentMapJson,
      revision_request: revisionRequest,
      edits_json: editsJson
    }) => {
      if (action === "suggest") {
        if (!designImportJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "design_import_json is required for action=suggest" });
        const targetDir = outputDir ? ensureDir(resolveUserOutputDir(runtimeConfig, outputDir)) : null;
        const result = suggestEmailComponentMap({
          config: runtimeConfig,
          designImport: designImportJson,
          libraryDir,
          outputDir: targetDir
        });
        return makeJsonToolResponse(result);
      }
      if (action === "update") {
        if (!componentMapJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "component_map_json is required for action=update" });
        const { value: edits, error: editsError } = parseToolJson(editsJson, "edits_json", []);
        if (editsError) return editsError;
        const result = updateEmailComponentMap({
          componentMap: componentMapJson,
          revisionRequest,
          edits
        });
        return makeJsonToolResponse(result);
      }
      // action === "approve"
      if (!componentMapJson) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "component_map_json is required for action=approve" });
      const result = approveEmailComponentMap({
        componentMap: componentMapJson
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_build_program_workspace",
    {
      title: "Build a Program Workspace",
      description:
        "Create a local Orbit workspace that ties together discovery, the brief, message plan, diagram, and downstream build artifacts. If discovery is incomplete, Orbit should continue the discovery process before drafting the flow.",
      inputSchema: {
        request: z.string().max(MAX_MEDIUM_STRING).optional(),
        brief_markdown: z.string().max(MAX_LONG_STRING).optional(),
        discovery_state_json: z.string().max(MAX_LONG_STRING).optional(),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional(),
        program_name: z.string().max(MAX_SHORT_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({
      request,
      brief_markdown: briefMarkdown,
      discovery_state_json: discoveryStateJson,
      platform,
      program_name: programName,
      output_dir: outputDir
    }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      const result = buildProgramWorkspace({
        config: runtimeConfig,
        library,
        request,
        briefMarkdown,
        discoveryState: discoveryStateJson,
        platform,
        programName,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_build_message_plan",
    {
      title: "Build a Message Plan",
      description:
        "Create a channel-by-channel message inventory with CTAs, module needs, dependencies, and personalization requirements. Use a completed discovery or an existing brief rather than a thin prompt.",
      inputSchema: {
        brief_markdown: z.string().max(MAX_LONG_STRING).optional(),
        request: z.string().max(MAX_MEDIUM_STRING).optional(),
        discovery_state_json: z.string().max(MAX_LONG_STRING).optional(),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional(),
        program_name: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      brief_markdown: briefMarkdown,
      request,
      discovery_state_json: discoveryStateJson,
      platform,
      program_name: programName
    }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      const normalizedPlatform = platform ?? runtimeConfig.defaultPlatform;
      if (!normalizedPlatform && !briefMarkdown) {
        return {
          content: [
            {
              type: "text",
              text: JSON.stringify(
                {
                  status: "needs_platform_confirmation",
                  missing_inputs: ["platform"]
                },
                null,
                2
              )
            }
          ]
        };
      }

      const result = buildMessagePlan({
        platform: normalizedPlatform,
        programName,
        briefMarkdown,
        request,
        discoveryState: discoveryStateJson
      });
      if (result.status === "needs_discovery") {
        return makeJsonToolResponse(result);
      }
      return makeJsonToolResponse({
        status: "ok",
        message_plan: result,
        schema: MESSAGE_PLAN_SCHEMA
      });
    }
  );

  registerToolSafe(
    "orbit_build_email_template_spec",
    {
      title: "Build an Email Template Spec",
      description:
        "Create a canonical Orbit email template spec before MJML generation. If brand guidelines or Tone Of Voice are missing, Orbit should ask whether to set them up first or proceed with explicit assumptions. Orbit should also suggest useful next steps such as importing a Figma design, setting up reusable templates/components, generating MJML, and previewing the email.",
      inputSchema: {
        message_brief: z.string().min(1).max(MAX_LONG_STRING),
        platform: z.enum(["braze", "iterable", "hubspot"]).optional(),
        brand_kit_dir: z.string().max(MAX_PATH_STRING).optional(),
        module_refs: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        title: z.string().max(MAX_SHORT_STRING).optional(),
        message_id: z.string().max(MAX_SHORT_STRING).optional(),
        subject_line: z.string().max(MAX_SHORT_STRING).optional(),
        preheader: z.string().max(MAX_SHORT_STRING).optional(),
        cta_label: z.string().max(MAX_SHORT_STRING).optional(),
        cta_url: z.string().max(2_000).optional()
      }
    },
    async ({
      message_brief: messageBrief,
      platform,
      brand_kit_dir: brandKitDir,
      module_refs: moduleRefs,
      title,
      message_id: messageId,
      subject_line: subjectLine,
      preheader,
      cta_label: ctaLabel,
      cta_url: ctaUrl
    }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      const result = buildEmailTemplateSpec({
        config: runtimeConfig,
        messageBrief,
        platform,
        brandKitDir,
        moduleRefs,
        title,
        messageId,
        subjectLine,
        preheader,
        ctaLabel,
        ctaUrl
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_generate_mjml_template",
    {
      title: "Generate an MJML Template",
      description:
        "Generate canonical MJML from an approved Orbit email template spec.",
      inputSchema: {
        spec_json: z.string().min(1).max(MAX_LONG_STRING)
      }
    },
    async ({ spec_json: specJson }) => {
      const firstRun = setupInterceptIfNeeded();
      if (firstRun) return firstRun;
      const result = generateMjmlTemplate({
        spec: specJson
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_compile_email_template",
    {
      title: "Compile an Email Template",
      description:
        "Compile Orbit MJML to HTML and plain text, with a compile report and optional files on disk.",
      inputSchema: {
        spec_json: z.string().max(MAX_LONG_STRING).optional(),
        mjml: z.string().max(MAX_LONG_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        file_base_name: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      spec_json: specJson,
      mjml,
      output_dir: outputDir,
      file_base_name: fileBaseName
    }) => {
      const targetDir = outputDir ? ensureDir(resolveUserOutputDir(runtimeConfig, outputDir)) : null;
      const result = await compileEmailTemplate({
        spec: specJson,
        mjml,
        outputDir: targetDir,
        fileBaseName
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_preview_email_template",
    {
      title: "Preview an Email Template",
      description:
        "Create desktop, mobile, and dark-mode preview HTML for an Orbit email and surface them as Claude artifacts. " +
        "Returns the three previews as MCP resource blocks (orbit://preview/email/*) so clients render them inline as clickable artifacts; also saves the files to disk and returns paths in the files field. " +
        "Use orbit_render_email_preview instead when you want the preview HTML returned as a plain JSON payload (e.g. for programmatic use) rather than as inline resource artifacts.",
      inputSchema: {
        spec_json: z.string().max(MAX_LONG_STRING).optional(),
        html: z.string().max(MAX_LONG_STRING).optional(),
        mjml: z.string().max(MAX_LONG_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        file_base_name: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      spec_json: specJson,
      html,
      mjml,
      output_dir: outputDir,
      file_base_name: fileBaseName
    }) => {
      const targetDir =
        ensureDir(outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : resolveOutputDir(runtimeConfig, "email-previews"));
      const result = await previewEmailTemplate({
        rootDir: ROOT_DIR,
        spec: specJson,
        html,
        mjml,
        outputDir: targetDir,
        fileBaseName
      });

      if (result.status !== "ok") {
        return makeJsonToolResponse(result);
      }

      const { previews, ...meta } = result;
      return {
        content: [
          { type: "text", text: JSON.stringify(meta, null, 2) },
          {
            type: "resource",
            resource: {
              uri: "orbit://preview/email/desktop",
              mimeType: "text/html",
              text: previews.desktop
            }
          },
          {
            type: "resource",
            resource: {
              uri: "orbit://preview/email/mobile",
              mimeType: "text/html",
              text: previews.mobile
            }
          },
          {
            type: "resource",
            resource: {
              uri: "orbit://preview/email/dark",
              mimeType: "text/html",
              text: previews.dark
            }
          }
        ]
      };
    }
  );

  registerToolSafe(
    "orbit_validate_email_template",
    {
      title: "Validate an Email Template",
      description:
        "Braze-markup / Liquid + structural gate: checks personalization fallbacks, link integrity, legal blocks, and Braze-safe markup against the spec. " +
        "This is NOT the full pre-send readiness gate — for accessibility, dark-mode, and Gmail-clipping checks use orbit_qa_email.",
      inputSchema: {
        spec_json: z.string().max(MAX_LONG_STRING).optional(),
        html: z.string().min(1).max(MAX_LONG_STRING)
      }
    },
    async ({ spec_json: specJson, html }) => {
      const result = buildEmailValidation({
        spec: specJson,
        html
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_generate_email_components",
    {
      title: "Generate Email Components",
      description:
        "Generate reusable MJML/HTML email components from an approved component map and save them into Orbit's local library.",
      inputSchema: {
        component_map_json: z.string().min(1).max(MAX_LONG_STRING),
        library_dir: z.string().max(MAX_PATH_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        version: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      component_map_json: componentMapJson,
      library_dir: libraryDir,
      output_dir: outputDir,
      version
    }) => {
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = await generateEmailComponents({
        config: runtimeConfig,
        componentMap: componentMapJson,
        libraryDir,
        outputDir: resolvedOutputDir,
        version
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_assemble_email_template_from_components",
    {
      title: "Assemble an Email Template From Components",
      description:
        "Assemble a final MJML/HTML lifecycle email from approved reusable Orbit components that share compatible props-and-slots contracts.",
      inputSchema: {
        component_map_json: z.string().min(1).max(MAX_LONG_STRING),
        component_refs: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        message_metadata_json: z.string().max(MAX_LONG_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional(),
        library_dir: z.string().max(MAX_PATH_STRING).optional(),
        save_to_library: z.boolean().optional(),
        version: z.string().max(MAX_SHORT_STRING).optional()
      }
    },
    async ({
      component_map_json: componentMapJson,
      component_refs: componentRefs,
      message_metadata_json: messageMetadataJson,
      output_dir: outputDir,
      library_dir: libraryDir,
      save_to_library: saveToLibrary,
      version
    }) => {
      const { value: messageMetadata, error: metaError } = parseToolJson(messageMetadataJson, "message_metadata_json", {});
      if (metaError) return metaError;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = await assembleEmailTemplateFromComponents({
        config: runtimeConfig,
        componentMap: componentMapJson,
        componentRefs: componentRefs ?? [],
        messageMetadata,
        outputDir: resolvedOutputDir,
        libraryDir,
        saveToLibrary,
        version
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_sync_to_braze",
    {
      title: "Sync to Braze",
      description:
        "Publish Orbit assets to Braze. " +
        "target='content_blocks': sync reusable email components as Braze Content Blocks and store IDs back into local metadata (requires: component_refs). " +
        "target='email_template': publish a compiled HTML template to Braze and store the template ID back into local metadata. " +
        "target='all': sync Content Blocks first, then publish the email template — the full publish pipeline (requires: template_ref). " +
        "Use this for emails compiled LOCALLY by Orbit (spec/MJML → HTML). For emails built in STRIPO, use orbit_export_stripo_email_to_braze instead.",
      inputSchema: {
        target: z.enum(["content_blocks", "email_template", "all"]),
        component_refs: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        library_dir: z.string().max(MAX_PATH_STRING).optional(),
        state: z.enum(["active", "draft"]).optional(),
        tags: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional(),
        dry_run: z.boolean().optional(),
        template_ref: z.string().max(MAX_SHORT_STRING).optional(),
        template_payload_json: z.string().max(MAX_LONG_STRING).optional(),
        template_name: z.string().max(MAX_SHORT_STRING).optional(),
        description: z.string().max(MAX_MEDIUM_STRING).optional()
      }
    },
    async ({
      target,
      component_refs: componentRefs,
      library_dir: libraryDir,
      state,
      tags,
      dry_run: dryRun,
      template_ref: templateRef,
      template_payload_json: templatePayloadJson,
      template_name: templateName,
      description
    }) => {
      if (target === "content_blocks") {
        if (!componentRefs?.length) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "component_refs (non-empty array) is required for target=content_blocks" });
        const result = await syncBrazeContentBlocks({
          config: runtimeConfig,
          componentRefs,
          libraryDir,
          state,
          tags,
          dryRun
        });
        return makeJsonToolResponse(result);
      }
      if (target === "email_template") {
        const { value: templatePayload, error: tplPayloadError } = parseToolJson(templatePayloadJson, "template_payload_json", null);
        if (tplPayloadError) return tplPayloadError;
        const result = await syncBrazeEmailTemplate({
          config: runtimeConfig,
          templateRef,
          templatePayload,
          templateName,
          description,
          libraryDir,
          dryRun
        });
        return makeJsonToolResponse(result);
      }
      // target === "all"
      if (!templateRef) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "template_ref is required for target=all" });
      const result = await publishEmailToBraze({
        config: runtimeConfig,
        componentRefs: componentRefs ?? [],
        templateRef,
        libraryDir,
        state,
        tags,
        dryRun
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_upload_images_to_braze",
    {
      title: "Upload Images to Braze",
      description:
        "Upload email images to Braze's media library and get back hosted CDN URLs. " +
        "Two input modes: (a) pass the generated_components array from orbit_generate_email_components, or " +
        "(b) pass images_json — a flat JSON array of { name, file_path } and/or { name, url } objects — to upload a loose file-list batch (e.g. every hosted image in a multi-module program) in ONE call, no component wrapper required. " +
        "The batch path returns per-item { name, braze_cdn_url }. Provide exactly one of the two inputs. " +
        "After upload, use orbit_reconcile_image_urls to patch the CDN URLs into all compiled HTML files.",
      inputSchema: {
        generated_components_json: z.string().min(1).max(MAX_LONG_STRING).optional().describe("JSON string of the generated_components array from orbit_generate_email_components. Mutually exclusive with images_json."),
        images_json: z.string().min(1).max(MAX_LONG_STRING).optional().describe("JSON array of { name, file_path } and/or { name, url } objects for a flat file-list batch upload. `url` is a public remote image URL (Braze fetches it server-side); `file_path` is an absolute local IMAGE path (multipart binary, 4 MB cap). Returns per-item { name, braze_cdn_url }. Mutually exclusive with generated_components_json."),
        output_dir: z.string().max(MAX_PATH_STRING).optional().describe("Output directory containing generated component files (generated_components path only)"),
        dry_run: z.boolean().optional().describe("If true, list images to upload without actually uploading")
      }
    },
    async ({
      generated_components_json: generatedComponentsJson,
      images_json: imagesJson,
      output_dir: outputDir,
      dry_run: dryRun
    }) => {
      // File-list batch path (images_json). Kept separate from the
      // generated-components path so both stay independently valid; the
      // generated-components branch below is 100% unchanged.
      if (imagesJson) {
        if (generatedComponentsJson) {
          return makeJsonToolResponse({
            status: "needs_inputs",
            message: "Provide exactly one of generated_components_json or images_json, not both."
          });
        }
        const { value: images, error: imagesError } = parseToolJson(imagesJson, "images_json", []);
        if (imagesError) return imagesError;
        const result = await uploadImageBatchToBraze({
          config: runtimeConfig,
          images,
          dryRun
        });
        return makeJsonToolResponse(result);
      }

      const { value: generatedComponents, error: parseError } = parseToolJson(generatedComponentsJson, "generated_components_json", []);
      if (parseError) return parseError;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = await uploadImagesToBraze({
        config: runtimeConfig,
        generatedComponents,
        outputDir: resolvedOutputDir,
        dryRun
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_upload_image_to_braze",
    {
      title: "Upload Single Image to Braze",
      description:
        "Upload a single image to Braze's media library and get back a hosted CDN URL. Designed for use with orbit_compose_stripo_email's slot_values parameter — pass the returned URL as the value for an image_src or url Smart Element variable. Accepts a remote URL (Braze fetches it server-side, no size limit), a local image file path (uploaded as multipart/form-data binary, 4 MB cap; non-image files are refused), or raw base64 data. Returns { status, url, name, size, host: 'braze' } on success.",
      inputSchema: {
        name: z.string().min(1).max(MAX_SHORT_STRING).describe("Filename to store in Braze (e.g. 'hero-banner-summer.png'). Braze uses this for the media library listing."),
        asset_url: z.string().url().max(MAX_PATH_STRING).optional().describe("Publicly accessible remote image URL. Braze fetches it server-side — no local size limit applies. Preferred over file_path for externally-hosted images."),
        file_path: z.string().max(MAX_PATH_STRING).optional().describe("Absolute local path to an IMAGE file (.png/.jpg/.jpeg/.gif/.webp/.svg). Uploaded as multipart/form-data binary, capped at 4 MB. Non-image files are refused (local-file exfiltration guard)."),
        image_data_base64: z.string().max(MAX_LONG_STRING).optional().describe("Raw base64-encoded image data. Use when you've already encoded the file. Braze's ~5 MB cap applies to the encoded string.")
      }
    },
    async ({ name, asset_url, file_path, image_data_base64 }) => {
      const result = await uploadSingleImageToBraze({
        config: runtimeConfig,
        name,
        asset_url,
        file_path,
        image_data_base64
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_reconcile_image_urls",
    {
      title: "Reconcile Image URLs",
      description:
        "Patch Braze-hosted CDN URLs into compiled email HTML files and the Stripo assembly template. " +
        "Run this after orbit_upload_images_to_braze to replace placeholder/Figma URLs with permanent hosted URLs.",
      inputSchema: {
        uploaded_images_json: z.string().min(1).max(MAX_LONG_STRING).describe("JSON string of the uploaded array from orbit_upload_images_to_braze"),
        output_dir: z.string().max(MAX_PATH_STRING).optional().describe("Output directory containing generated component files to patch"),
        stripo_template_path: z.string().max(MAX_PATH_STRING).optional().describe("Path to stripo-template.html to patch")
      }
    },
    async ({
      uploaded_images_json: uploadedImagesJson,
      output_dir: outputDir,
      stripo_template_path: stripTemplatePath
    }) => {
      const { value: uploadedImages, error: parseError } = parseToolJson(uploadedImagesJson, "uploaded_images_json", []);
      if (parseError) return parseError;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = reconcileImageUrls({
        uploadedImages,
        outputDir: resolvedOutputDir,
        stripTemplatePath
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_build_braze_pack",
    {
      title: "Build a Braze Pack",
      description:
        "Package Orbit production artifacts into a Braze-ready implementation bundle.",
      inputSchema: {
        workspace_json: z.string().max(MAX_LONG_STRING).optional(),
        brief_markdown: z.string().max(MAX_LONG_STRING).optional(),
        message_plan_json: z.string().max(MAX_LONG_STRING).optional(),
        email_assets_json: z.string().max(MAX_LONG_STRING).optional(),
        output_dir: z.string().max(MAX_PATH_STRING).optional()
      }
    },
    async ({
      workspace_json: workspaceJson,
      brief_markdown: briefMarkdown,
      message_plan_json: messagePlanJson,
      email_assets_json: emailAssetsJson,
      output_dir: outputDir
    }) => {
      const { value: emailAssets, error: emailAssetsError } = parseToolJson(emailAssetsJson, "email_assets_json", []);
      if (emailAssetsError) return emailAssetsError;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = buildBrazePack({
        rootDir: ROOT_DIR,
        config: runtimeConfig,
        workspace: workspaceJson,
        briefMarkdown,
        messagePlan: messagePlanJson,
        emailAssets,
        outputDir: resolvedOutputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_create_braze_canvas",
    {
      title: "Create Braze Canvas",
      description:
        "No source_canvas_id: keyless payload preview from message_plan_json, for a manual dashboard build (Braze has no canvas-structure API). " +
        "source_canvas_id set: LIVE POST /canvas/duplicate of a dashboard-built template (needs Braze credentials), steered via /canvas/trigger/send — " +
        "configures runtime inputs, not \"builds a canvas.\" See skills/braze-parameterized-canvas.",
      inputSchema: {
        braze_pack_json: z.string().max(MAX_LONG_STRING).optional().describe("JSON braze pack from orbit_build_braze_pack"),
        message_plan_json: z.string().max(MAX_LONG_STRING).optional().describe("Message plan JSON; required unless source_canvas_id set"),
        workspace_json: z.string().max(MAX_LONG_STRING).optional().describe("JSON program workspace"),
        canvas_name: z.string().max(MAX_SHORT_STRING).optional().describe("Canvas/duplicate name (defaults from pack/plan)"),
        canvas_description: z.string().max(MAX_MEDIUM_STRING).optional().describe("Canvas description"),
        entry_schedule_type: z.enum(["scheduled", "action_based", "api_triggered"]).optional().describe("Harness schedule type (default: scheduled)"),
        entry_segment_id: z.string().max(MAX_SHORT_STRING).optional().describe("Harness segment ID for entry audience"),
        entry_filters_json: z.string().max(MAX_LONG_STRING).optional().describe("Harness JSON of extra entry filters"),
        tags: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_SHORT_ARRAY).optional().describe("Additional tags for the Canvas"),
        dry_run: z.boolean().optional().describe("Harness only: default true, saves payload to disk"),
        output_dir: z.string().max(MAX_PATH_STRING).optional().describe("Directory to write the Canvas payload JSON file"),
        source_canvas_id: z.string().max(MAX_SHORT_STRING).optional().describe("Braze canvas id to duplicate live via POST /canvas/duplicate. Needs Braze credentials"),
        entry_properties_json: z.string().max(MAX_LONG_STRING).optional().describe("Entry properties JSON, validated: 50KB cap, first-step-only reachability")
      }
    },
    async ({
      braze_pack_json: brazePackJson,
      message_plan_json: messagePlanJson,
      workspace_json: workspaceJson,
      canvas_name: canvasName,
      canvas_description: canvasDescription,
      entry_schedule_type: entryScheduleType,
      entry_segment_id: entrySegmentId,
      entry_filters_json: entryFiltersJson,
      tags,
      dry_run: dryRun,
      output_dir: outputDir,
      source_canvas_id: sourceCanvasId,
      entry_properties_json: entryPropertiesJson
    }) => {
      const { value: brazePack, error: packError } = parseToolJson(brazePackJson, "braze_pack_json", null);
      if (packError) return packError;
      const { value: entryFilters, error: filtersError } = parseToolJson(entryFiltersJson, "entry_filters_json", null);
      if (filtersError) return filtersError;
      const { value: entryProperties, error: entryPropsError } = parseToolJson(entryPropertiesJson, "entry_properties_json", null);
      if (entryPropsError) return entryPropsError;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = await createBrazeCanvas({
        config: runtimeConfig,
        brazePack: brazePack,
        messagePlan: messagePlanJson,
        workspace: workspaceJson,
        canvasName,
        canvasDescription,
        entryScheduleType: entryScheduleType ?? "scheduled",
        entrySegmentId,
        entryFilters,
        tags: tags ?? [],
        dryRun: dryRun !== false,
        outputDir: resolvedOutputDir,
        sourceCanvasId,
        entryProperties
      });
      return makeJsonToolResponse(result);
    }
  );

  // -----------------------------------------------------------------------
  // Braze Read-Only Intelligence Tools
  // -----------------------------------------------------------------------

  registerToolSafe(
    "orbit_audit_braze_instance",
    {
      title: "Audit Braze Instance",
      description:
        "Pull a complete inventory of all Canvases, campaigns, segments, content blocks, " +
        "email templates, custom events, and custom attributes in the Braze workspace. " +
        "Produces a structured audit report with counts, naming convention compliance, and warnings. " +
        "Resumable: if the workspace is large enough to hit the context limit, the response " +
        "includes a continuation_token you can pass to orbit_continue_job to finish the audit.",
      inputSchema: {},
      _meta: widgetMeta(AUDIT_REPORT_URI)
    },
    async (args) => {
      const toolName = "orbit_audit_braze_instance";
      const TOOL_BUDGET_MS = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;
      const startedAt = Date.now();
      // Bail if we're past 80% of the deadline — leaves ~15s headroom
      // for serialisation, orbit_attribution, and the MCP response
      // hop back to Claude. Past that point, checkpointing is safer
      // than pushing for completion and hitting the hard deadline.
      const shouldYield = () => Date.now() - startedAt > TOOL_BUDGET_MS * 0.8;

      const resume = loadResumeState(args);
      const result = await auditBrazeInstance({
        config: runtimeConfig,
        resumeState: resume?.state ?? null,
        shouldYield
      });

      if (result?.status === "continuation_required") {
        // Under budget hit — save checkpoint and bubble a resumable
        // response. If we came in on a resume, keep the same token
        // so the chain doesn't balloon across multiple continues.
        let token;
        if (resume?.token) {
          // Refresh existing checkpoint in place — preserves the
          // token across multiple continues so chains don't bloat.
          updateCheckpoint(resume.token, result.resume_state);
          token = resume.token;
        } else {
          token = saveResumeState(toolName, args, result.resume_state);
        }
        return makeJsonToolResponse({
          status: "partial",
          message: "Workspace audit paused mid-way to stay inside the context limit. Call orbit_continue_job with the token below to finish.",
          continuation_token: token,
          progress: result.audit_partial,
          continue_hint:
            `Tell the user, plainly: "I've pulled ${result.audit_partial.completed_steps.length} of ${result.audit_partial.completed_steps.length + result.audit_partial.remaining_steps.length} sections so far — would you like me to continue with the rest?" ` +
            `If they agree, call orbit_continue_job with continuation_token "${token}" to resume. Previous work is preserved.`
        });
      }

      // Audit completed — clean up any prior checkpoint token.
      if (resume?.token) completeCheckpoint(resume.token);
      return makeJsonToolResponse(result, auditWidgetPayload(result));
    }
  );

  registerToolSafe(
    "orbit_read_braze_canvas",
    {
      title: "Read Braze Canvas",
      description:
        "Read the full structure of an existing Braze Canvas — steps, channels, delays, " +
        "entry audience, and schedule. Also reverse-maps it to an Orbit message plan so " +
        "you can import existing Canvases into Orbit's program model.",
      inputSchema: {
        canvas_id: z.string().min(1).max(MAX_SHORT_STRING).describe("Braze Canvas ID to read")
      }
    },
    async ({ canvas_id: canvasId }) => {
      const result = await readBrazeCanvasDetails({ config: runtimeConfig, canvasId });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_read_braze_campaign",
    {
      title: "Read Braze Campaign",
      description:
        "Read the full structure of an existing Braze Campaign — channels, messages, " +
        "schedule, conversion behaviours, and tags.",
      inputSchema: {
        campaign_id: z.string().min(1).max(MAX_SHORT_STRING).describe("Braze Campaign ID to read")
      }
    },
    async ({ campaign_id: campaignId }) => {
      const result = await readBrazeCampaign({ config: runtimeConfig, campaignId });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_read_braze_segment",
    {
      title: "Read Braze Segment",
      description:
        "Read the full definition of an existing Braze Segment — name, description, " +
        "filter logic, tags, timestamps, and analytics-tracking status. Use this to " +
        "audit segment targeting logic against canonical attribute names and expected " +
        "values, or to import segment definitions into Orbit's program model.",
      inputSchema: {
        segment_id: z.string().min(1).max(MAX_SHORT_STRING).describe("Braze Segment ID to read")
      }
    },
    async ({ segment_id: segmentId }) => {
      const result = await readBrazeSegment({ config: runtimeConfig, segmentId });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_export_braze_user_by_id",
    {
      title: "Export Braze User Profiles by external_id",
      description:
        "Read raw Braze user profiles by external_id — returns custom_attributes, " +
        "custom_events, campaigns_received, canvas_steps_received, and identity " +
        "fields exactly as Braze stores them. Use for audit and drift-detection " +
        "workflows (e.g. checking that billingLifecycleState / planType / " +
        "hasActiveSubscription match the warehouse source of truth). Up to 50 " +
        "external_ids per call. For QA-style 'are test users populated' checks, " +
        "use orbit_validate_test_users instead.",
      inputSchema: {
        external_ids: z
          .array(z.string().min(1).max(MAX_SHORT_STRING))
          .min(1)
          .max(50)
          .describe("Braze external_ids to look up (max 50 per call)."),
        fields_to_export: z
          .array(z.string().min(1).max(MAX_SHORT_STRING))
          .optional()
          .describe("Optional list of profile fields to return. Defaults to all fields if omitted.")
      }
    },
    async ({ external_ids: externalIds, fields_to_export: fieldsToExport }) => {
      const result = await exportUserById({
        config: runtimeConfig,
        externalIds,
        fieldsToExport: fieldsToExport ?? null
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_analyse_segments",
    {
      title: "Analyse Braze Segments",
      description:
        "List all Braze segments with details, tags, and optional size trend data. " +
        "Identifies segments without analytics tracking and surfaces potential issues.",
      inputSchema: {
        include_data_series: z.boolean().optional().describe("Include daily size trends (slower — requires per-segment API calls)"),
        days: z.number().int().min(MIN_DAYS).max(MAX_DAYS).optional().describe("Number of days of trend data (default: 30)")
      }
    },
    async ({ include_data_series: includeDataSeries, days }) => {
      const result = await analyseSegments({
        config: runtimeConfig,
        includeDataSeries: includeDataSeries ?? false,
        days: days ?? 30
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_content_blocks",
    {
      title: "Audit Braze Content Blocks",
      description:
        "Inventory all Braze Content Blocks with duplicate detection, stale block identification, " +
        "and optional content analysis (Liquid fallback checks, broken images, HTTP URLs). " +
        "Resumable: large workspaces emit a continuation_token you can pass to orbit_continue_job " +
        "to finish the audit without re-fetching blocks already checked.",
      inputSchema: {
        fetch_content: z.boolean().optional().describe("Fetch full content for each block to enable deep analysis (slower)")
      }
    },
    async (args) => {
      const toolName = "orbit_audit_content_blocks";
      const TOOL_BUDGET_MS = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;
      const startedAt = Date.now();
      const shouldYield = () => Date.now() - startedAt > TOOL_BUDGET_MS * 0.8;

      const resume = loadResumeState(args);
      const result = await auditContentBlocks({
        config: runtimeConfig,
        fetchContent: args.fetch_content ?? false,
        resumeState: resume?.state ?? null,
        shouldYield
      });

      if (result?.status === "continuation_required") {
        let token;
        if (resume?.token) {
          updateCheckpoint(resume.token, result.resume_state);
          token = resume.token;
        } else {
          token = saveResumeState(toolName, args, result.resume_state);
        }
        return makeJsonToolResponse({
          status: "partial",
          message: "Content-block audit paused mid-way to stay inside the context limit. Call orbit_continue_job with the token below to finish.",
          continuation_token: token,
          progress: result.audit_partial,
          continue_hint:
            `Tell the user: "I've audited ${result.audit_partial.enriched_count} of ${result.audit_partial.total} content blocks so far — would you like me to continue with the rest?" ` +
            `If they agree, call orbit_continue_job with continuation_token "${token}" to resume. Previous work is preserved.`
        });
      }

      if (resume?.token) completeCheckpoint(resume.token);
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_validate_braze_data",
    {
      title: "Validate Braze Data Model",
      description:
        "Check whether custom events and custom attributes referenced in an Orbit message " +
        "plan actually exist in the Braze instance. Also lists all available events and attributes.",
      inputSchema: {
        required_attributes: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_MEDIUM_ARRAY).optional().describe("Custom attribute names to check (e.g., [\"first_name\", \"plan_type\"])"),
        required_events: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_MEDIUM_ARRAY).optional().describe("Custom event names to check (e.g., [\"purchase_completed\", \"signup_completed\"])")
      }
    },
    async ({ required_attributes: requiredAttributes, required_events: requiredEvents }) => {
      const result = await validateBrazeData({
        config: runtimeConfig,
        requiredAttributes: requiredAttributes ?? [],
        requiredEvents: requiredEvents ?? []
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_conversion_events",
    {
      title: "Audit Braze Conversion Events",
      description:
        "Join every Braze campaign's conversion configuration against the events the workspace actually records. " +
        "A renamed, typo'd or never-instrumented conversion event gives a campaign a structurally guaranteed 0% " +
        "that reads to a marketer as a creative failure. Flags: no conversion behaviour at all; an event absent from " +
        "the workspace; an event that exists but never fired; a window shorter than the send cadence; sends with no " +
        "conversions on an event that fires elsewhere. A failed read abstains and names the campaign rather than " +
        "reporting zero. Campaigns only — /canvas/details carries no conversion behaviours. Resumable.",
      inputSchema: {
        days: z.number().int().min(MIN_DAYS).max(MAX_DAYS).optional().describe("Lookback window for event occurrence counts (default: 30)"),
        cadence_days: z.number().int().min(0).max(MAX_DAYS).optional().describe("Send cadence in days. A conversion window shorter than this is flagged. 0 (default) disables."),
        campaign_ids: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_MEDIUM_ARRAY).optional().describe("Restrict the audit to these campaign IDs."),
        max_campaigns: z.number().int().min(1).max(500).optional().describe("Cap on detail lookups (default: 50)")
      }
    },
    async (args) => {
      const toolName = "orbit_audit_conversion_events";
      const TOOL_BUDGET_MS = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;
      const startedAt = Date.now();
      const shouldYield = () => Date.now() - startedAt > TOOL_BUDGET_MS * 0.8;

      const resume = loadResumeState(args);
      const result = await auditConversionEvents({
        config: runtimeConfig,
        days: args.days ?? 30,
        cadence_days: args.cadence_days ?? 0,
        campaign_ids: args.campaign_ids,
        max_campaigns: args.max_campaigns ?? 50,
        resumeState: resume?.state ?? null,
        shouldYield
      });

      if (result?.status === "continuation_required") {
        let token;
        if (resume?.token) {
          updateCheckpoint(resume.token, result.resume_state);
          token = resume.token;
        } else {
          token = saveResumeState(toolName, args, result.resume_state);
        }
        return makeJsonToolResponse({
          status: "partial",
          message: "Conversion audit paused mid-way to stay inside the context limit. Call orbit_continue_job with the token below to finish.",
          continuation_token: token,
          progress: result.conversion_audit_partial,
          continue_hint:
            `Tell the user: "I've joined ${result.conversion_audit_partial.audited} of ${result.conversion_audit_partial.total} campaigns against the event stream — shall I continue?" ` +
            `If they agree, call orbit_continue_job with continuation_token "${token}" to resume. Previous work is preserved.`
        });
      }

      if (resume?.token) completeCheckpoint(resume.token);
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_preference_centre",
    {
      title: "Audit Braze Preference Centre",
      description:
        "Pull a Braze-hosted preference centre's own markup and lint it for Gmail/Yahoo bulk-sender compliance and " +
        "GDPR consent — no URL to find, no live fetch, no test user. A legacy centre reports its live-page leg as " +
        "unavailable rather than as a pass, and a centre that is not active is labelled rather than silently audited.",
      inputSchema: {
        preference_center_id: z.string().max(MAX_SHORT_STRING).optional().describe("Audit one centre by preference_center_api_id. Omit for all of them."),
        test_external_id: z.string().max(MAX_SHORT_STRING).optional().describe("A test user's external ID. Adds the live-page leg: Braze generates that user's URL and the page is fetched and audited."),
        max_centres: z.number().int().min(1).max(100).optional().describe("Cap on centres audited (default: 20)")
      }
    },
    async ({ preference_center_id: centreId, test_external_id: testExternalId, max_centres: maxCentres }) => {
      const result = await auditPreferenceCentre({
        config: runtimeConfig,
        preference_center_id: centreId,
        test_external_id: testExternalId,
        max_centres: maxCentres ?? 20
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_send_calendar",
    {
      title: "Audit Braze Send Calendar",
      description:
        "Build a forward send calendar from Braze's scheduled broadcasts and audit it against send policy: untagged " +
        "sends, non-conformant names, quiet hours, disallowed days, tag density, and days that MIX local_time_zones " +
        "with intelligent_delivery so a nominal 9am lands across a 24-hour spread. Braze exposes no target segment on " +
        "either details endpoint, so collision is proxied through tags and naming only — the output says so. An empty " +
        "schedule reports 'nothing scheduled', never 'calendar clean'. Drawn in a widget as a day-by-hour grid with " +
        "the quiet window shaded, and a send whose local clock could not be resolved named under the grid rather " +
        "than plotted at a guessed hour.",
      inputSchema: {
        window_days: z.number().int().min(1).max(MAX_DAYS).optional().describe("How far forward to look (default: 14)"),
        quiet_hours_start: z.number().int().min(0).max(23).optional().describe("Start of the quiet window, 0-23 (default: 21)"),
        quiet_hours_end: z.number().int().min(0).max(23).optional().describe("End of the quiet window, 0-23 (default: 8)"),
        allowed_days: z.array(z.enum(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"])).max(7).optional().describe("Days a send is allowed on (default: all seven)"),
        max_sends_per_tag: z.number().int().min(1).max(100).optional().describe("Tag density limit across the window (default: 3)"),
        workspace_timezone: z.string().min(1).max(64).optional().describe("IANA zone for your workspace, e.g. Australia/Brisbane. Only needed if Braze normalises next_send_time to UTC — by default the offset Braze returns is used as the workspace clock."),
        enrich: z.boolean().optional().describe("Pull details for channel and draft/archived state (default: true)")
      },
      _meta: widgetMeta(SEND_CALENDAR_URI)
    },
    async (args) => {
      const toolName = "orbit_audit_send_calendar";
      const TOOL_BUDGET_MS = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;
      const startedAt = Date.now();
      const shouldYield = () => Date.now() - startedAt > TOOL_BUDGET_MS * 0.8;

      const resume = loadResumeState(args);
      const result = await auditSendCalendar({
        config: runtimeConfig,
        window_days: args.window_days ?? 14,
        quiet_hours: {
          start: args.quiet_hours_start ?? 21,
          end: args.quiet_hours_end ?? 8
        },
        allowed_days: args.allowed_days ?? ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
        max_sends_per_tag: args.max_sends_per_tag ?? 3,
        workspace_timezone: args.workspace_timezone ?? null,
        enrich: args.enrich ?? true,
        resumeState: resume?.state ?? null,
        shouldYield
      });

      if (result?.status === "continuation_required") {
        let token;
        if (resume?.token) {
          updateCheckpoint(resume.token, result.resume_state);
          token = resume.token;
        } else {
          token = saveResumeState(toolName, args, result.resume_state);
        }
        return makeJsonToolResponse({
          status: "partial",
          message: "Send-calendar audit paused mid-way to stay inside the context limit. Call orbit_continue_job with the token below to finish.",
          continuation_token: token,
          progress: result.calendar_partial,
          continue_hint:
            `Tell the user: "I've read ${result.calendar_partial.enriched} of ${result.calendar_partial.total} scheduled sends — shall I continue?" ` +
            `If they agree, call orbit_continue_job with continuation_token "${token}" to resume. Previous work is preserved.`
        });
      }

      if (resume?.token) completeCheckpoint(resume.token);
      if (result?.status !== "ok") return makeJsonToolResponse(result);
      // Everything the grid draws. The caveats ride along deliberately:
      // this calendar cannot see audience overlap, and a picture that
      // looks complete is exactly where that limit needs restating.
      return makeJsonToolResponse(result, {
        window: result.window,
        policy: result.policy,
        summary: result.summary,
        calendar: result.calendar,
        findings: result.findings,
        caveats: result.caveats,
        verdict: result.verdict ?? null
      });
    }
  );

  registerToolSafe(
    "orbit_check_deliverability",
    {
      title: "Check Email Deliverability",
      description:
        "Pull hard bounce and unsubscribe data from Braze for the specified period. " +
        "Produces a health assessment with actionable recommendations.",
      inputSchema: {
        days: z.number().int().min(MIN_DAYS).max(MAX_DAYS).optional().describe("Lookback period in days (default: 30)")
      }
    },
    async ({ days }) => {
      const result = await checkDeliverability({ config: runtimeConfig, days: days ?? 30 });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_validate_test_users",
    {
      title: "Validate Test Users",
      description:
        "Look up Braze user profiles by external ID or email to validate personalisation " +
        "data, subscription status, and push token availability for QA.",
      inputSchema: {
        user_ids: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_MEDIUM_ARRAY).optional().describe("External IDs to look up"),
        emails: z.array(z.string().max(MAX_SHORT_STRING)).max(MAX_MEDIUM_ARRAY).optional().describe("Email addresses to look up")
      }
    },
    async ({ user_ids: userIds, emails }) => {
      const result = await validateTestUsers({
        config: runtimeConfig,
        userIds: userIds ?? [],
        emails: emails ?? []
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_braze_performance",
    {
      title: "Pull Braze Performance Data",
      description:
        "Pull time-series performance data for Canvases, campaigns, segments and API campaign sends. " +
        "Includes entries, conversions, open/click rates, segment growth, KPI trends (MAU, DAU, new users, sessions, uninstalls) and purchase volume.",
      inputSchema: {
        canvas_ids: z.array(z.string()).optional().describe("Canvas IDs to pull data for"),
        campaign_ids: z.array(z.string()).optional().describe("Campaign IDs to pull data for"),
        segment_ids: z.array(z.string()).optional().describe("Segment IDs to pull data for"),
        include_kpis: z.boolean().optional().describe("Include MAU, DAU, new user, and session KPIs (default: true)"),
        days: z.number().int().min(1).max(100).optional().describe("Lookback period in days, 1 to 100 (Braze caps series length at 100; default: 30)"),
        sends: z.array(z.object({ campaign_id: z.string().max(MAX_SHORT_STRING), send_id: z.string().max(MAX_SHORT_STRING) })).max(MAX_SHORT_ARRAY).optional().describe("API campaign sends to pull send-level stats for (Braze keeps these 14 days)")
      }
    },
    async (args) => {
      const toolName = "orbit_braze_performance";
      const TOOL_BUDGET_MS = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;
      const startedAt = Date.now();
      const shouldYield = () => Date.now() - startedAt > TOOL_BUDGET_MS * 0.8;

      const resume = loadResumeState(args);
      const result = await pullBrazePerformance({
        config: runtimeConfig,
        canvasIds: args.canvas_ids ?? [],
        campaignIds: args.campaign_ids ?? [],
        segmentIds: args.segment_ids ?? [],
        includeKpis: args.include_kpis !== false,
        days: args.days ?? 30,
        sends: args.sends ?? [],
        resumeState: resume?.state ?? null,
        shouldYield
      });

      if (result?.status === "continuation_required") {
        let token;
        if (resume?.token) {
          updateCheckpoint(resume.token, result.resume_state);
          token = resume.token;
        } else {
          token = saveResumeState(toolName, args, result.resume_state);
        }
        return makeJsonToolResponse({
          status: "partial",
          message: "Performance pull paused mid-way to stay inside the context limit. Call orbit_continue_job with the token below to finish.",
          continuation_token: token,
          progress: result.perf_partial,
          continue_hint:
            `Tell the user, plainly: "I've pulled performance data for ${result.perf_partial.canvases_done} canvases, ${result.perf_partial.campaigns_done} campaigns, and ${result.perf_partial.segments_done} segments so far — would you like me to continue?" ` +
            `If they agree, call orbit_continue_job with continuation_token "${token}" to finish the pull. Previous results are preserved.`
        });
      }

      if (resume?.token) completeCheckpoint(resume.token);
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_attributed_revenue",
    {
      title: "Audit Attributed Revenue vs Actual",
      description:
        "Lifecycle's share of revenue: what your Braze programmes CLAIM to have earned against what the business actually earned in the same window. " +
        "Attribution windows overlap, so when the per-programme sum exceeds the total this reports over-attribution rather than a share above 100%. " +
        "Draws it in a widget as both figures on one axis, where an over-attributed sum visibly runs past the 100% line instead of being clamped to a clean full bar.",
      inputSchema: {
        days: z.number().optional().describe("Lookback in days, 1-100 (default: 30)."),
        ending_at: z.string().optional().describe("ISO-8601 window anchor, shared by every leg. Legs that come back covering different windows are refused, not compared."),
        max_programmes: z.number().optional().describe("Per-direction ceiling on series calls (default: 25).")
      },
      _meta: widgetMeta(REVENUE_ATTRIBUTION_URI)
    },
    async ({ days, ending_at: endingAt, max_programmes: maxProgrammes }) => {
      const result = await auditAttributedRevenue({
        config: runtimeConfig,
        days: days ?? 30,
        endingAt,
        maxProgrammes: maxProgrammes ?? 25
      });
      return makeJsonToolResponse(result, result);
    }
  );

  registerToolSafe(
    "orbit_check_template_collision",
    {
      title: "Check Template Collision",
      description:
        "Check whether an email template with a given name already exists in Braze before creating. " +
        "Returns the existing template details if a collision is found.",
      inputSchema: {
        template_name: z.string().min(1).describe("Template name to check for collisions"),
        platform: espPlatformArg
      }
    },
    async ({ template_name: templateName, platform }) => {
      // Omit platform => the original Braze-only path, byte-identical. Pass a
      // platform => the registry-routed helper covering every supported ESP.
      const result = platform
        ? await checkTemplateCollisionForPlatform({ config: runtimeConfig, platform, templateName })
        : await checkTemplateCollision({ config: runtimeConfig, templateName });
      return makeJsonToolResponse(result);
    }
  );

  // -----------------------------------------------------------------------
  // Master Template Workflow Tools
  // -----------------------------------------------------------------------

  registerToolSafe(
    "orbit_list_braze_templates",
    {
      title: "List Braze Email Templates",
      description:
        "List all email templates in the Braze workspace with their IDs, names, and dates. " +
        "Use this to find a master template to import into Orbit.",
      inputSchema: {}
    },
    async () => {
      const result = await listBrazeTemplates({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_fetch_braze_template",
    {
      title: "Fetch Braze Email Template",
      description:
        "Fetch the full HTML content of an existing Braze email template by ID or name. " +
        "Use this to import a master template for variation generation.",
      inputSchema: {
        template_id: z.string().optional().describe("Braze email_template_id"),
        template_name: z.string().optional().describe("Template name (will search for a match)")
      }
    },
    async ({ template_id: templateId, template_name: templateName }) => {
      const result = await fetchBrazeTemplate({ config: runtimeConfig, templateId, templateName });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_parse_master_template",
    {
      title: "Parse Master Email Template",
      description:
        "Parse an HTML email template into reusable sections/modules, extract content slots, " +
        "image references, and Liquid variables. Accepts HTML content directly or a file path. " +
        "This is the first step in generating template variations.",
      inputSchema: {
        html_content: z.string().optional().describe("Raw HTML content of the master template"),
        html_file_path: z.string().optional().describe("Path to an HTML file on disk"),
        template_name: z.string().optional().describe("Name for this master template (default: 'master-template')"),
        output_dir: z.string().optional().describe("Directory to write parsed output files")
      }
    },
    async ({ html_content: htmlContent, html_file_path: htmlFilePath, template_name: templateName, output_dir: outputDir }) => {
      const result = parseMasterTemplate({
        config: runtimeConfig,
        htmlContent,
        htmlFilePath,
        templateName,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_generate_template_variations",
    {
      title: "Generate Template Variation Specs",
      description:
        "Generate N variation specs from a parsed master template. Each variation has content " +
        "slots and image slots to populate. Use this after orbit_parse_master_template.",
      inputSchema: {
        parsed_template_json: z.string().min(1).describe("JSON string of the parsed master template"),
        variation_count: z.number().optional().describe("Number of variations to generate (default: 1, max: 20)"),
        variation_briefs_json: z.string().optional().describe("JSON array of brief objects: [{ name, description, subject, preheader }]"),
        program_name: z.string().optional().describe("Program name for the variations"),
        output_dir: z.string().optional().describe("Directory to write variation spec files")
      }
    },
    async ({ parsed_template_json: parsedTemplateJson, variation_count: variationCount, variation_briefs_json: variationBriefsJson, program_name: programName, output_dir: outputDir }) => {
      const { value: variationBriefs, error: briefsError } = parseToolJson(variationBriefsJson, "variation_briefs_json", []);
      if (briefsError) return briefsError;
      const result = generateTemplateVariationSpecs({
        config: runtimeConfig,
        parsedTemplate: parsedTemplateJson,
        variationCount: variationCount ?? 1,
        variationBriefs: variationBriefs,
        programName,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_assemble_template_variation",
    {
      title: "Assemble Template Variation",
      description:
        "Assemble a populated variation spec into final HTML by replacing content slots " +
        "and image URLs in the master template structure.",
      inputSchema: {
        parsed_template_json: z.string().min(1).describe("JSON string of the parsed master template"),
        variation_spec_json: z.string().min(1).describe("JSON string of the populated variation spec"),
        output_dir: z.string().optional().describe("Directory to write the assembled HTML file")
      }
    },
    async ({ parsed_template_json: parsedTemplateJson, variation_spec_json: variationSpecJson, output_dir: outputDir }) => {
      const result = assembleTemplateVariation({
        config: runtimeConfig,
        parsedTemplate: parsedTemplateJson,
        variationSpec: variationSpecJson,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_upload_template_images",
    {
      title: "Upload Template Images to Braze",
      description:
        "Upload images to Braze's media library for use in email templates. " +
        "Accepts image URLs or local file paths. Returns Braze CDN URLs for each uploaded image.",
      inputSchema: {
        images_json: z.string().min(1).describe("JSON array of images: [{ name, url } or { name, file_path }]"),
        dry_run: z.boolean().optional().describe("Preview upload without sending to Braze")
      }
    },
    async ({ images_json: imagesJson, dry_run: dryRun }) => {
      const { value: images, error: parseError } = parseToolJson(imagesJson, "images_json", []);
      if (parseError) return parseError;
      const result = await uploadTemplateImages({
        config: runtimeConfig,
        images,
        dryRun: dryRun ?? false
      });
      return makeJsonToolResponse(result);
    }
  );

  // -----------------------------------------------------------------------
  // Braze Namer
  // -----------------------------------------------------------------------

  registerToolSafe(
    "orbit_braze_namer",
    {
      title: "Braze Namer",
      description:
        "Generate a consistent naming convention string for a Braze asset. " +
        "Pass selections for dimensions like asset_type, channel, program, audience, country, language, version, step, variant, and deployment_date. " +
        "Returns the formatted name, recommended Braze tags, and every dimension with its available values — so calling this with NO selections returns the full dimension catalogue (no separate lookup tool needed).",
      inputSchema: {
        asset_type: z.string().optional().describe("Canvas, Campaign, Segment, Template, or Content Block"),
        channel: z.string().optional().describe("Email, Push, SMS, In-App, Banner, Content Card, or WhatsApp"),
        program: z.string().optional().describe("Onboarding, Activation, Retention, Dunning, Win-back, etc."),
        audience: z.string().optional().describe("All, Free, Paid, Trial, Churned, At-Risk, New, Dormant, or VIP"),
        country: z.string().optional().describe("ISO country code (AU, US, GB, etc.) or GLOBAL"),
        language: z.string().optional().describe("ISO language code (en, es, fr, etc.)"),
        version: z.string().optional().describe("Version identifier (e.g., v1, v2)"),
        step: z.string().optional().describe("Step or day (e.g., day-1, step-3)"),
        variant: z.string().optional().describe("Variant identifier (e.g., a, b, control)"),
        deployment_date: z.string().optional().describe("Deployment date in YYYY-MM-DD format")
      }
    },
    async ({
      asset_type: assetType,
      channel,
      program,
      audience,
      country,
      language,
      version,
      step,
      variant,
      deployment_date: deploymentDate
    }) => {
      const selections = {};
      if (assetType) selections.asset_type = assetType;
      if (channel) selections.channel = channel;
      if (program) selections.program = program;
      if (audience) selections.audience = audience;
      if (country) selections.country = country;
      if (language) selections.language = language;
      if (version) selections.version = version;
      if (step) selections.step = step;
      if (variant) selections.variant = variant;
      if (deploymentDate) selections.deployment_date = deploymentDate;
      const result = generateBrazeName({ selections });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_braze_namer_dimensions",
    {
      title: "List Braze Namer Dimensions",
      description:
        "List all available dimensions and values for the Braze naming convention generator.",
      inputSchema: {}
    },
    async () => {
      const result = listBrazeNamerDimensions();
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_export_notion_bundle",
    {
      title: "Export a Notion Bundle",
      description:
        "Create a Notion-friendly Markdown bundle with program docs, artifact manifests, and preview references.",
      inputSchema: {
        workspace_json: z.string().optional(),
        brief_markdown: z.string().optional(),
        message_plan_json: z.string().optional(),
        diagram_spec_json: z.string().optional(),
        preview_manifest_json: z.string().optional(),
        output_dir: z.string().optional()
      }
    },
    async ({
      workspace_json: workspaceJson,
      brief_markdown: briefMarkdown,
      message_plan_json: messagePlanJson,
      diagram_spec_json: diagramSpecJson,
      preview_manifest_json: previewManifestJson,
      output_dir: outputDir
    }) => {
      const { value: previewManifest, error: previewManifestError } = parseToolJson(previewManifestJson, "preview_manifest_json", []);
      if (previewManifestError) return previewManifestError;
      const result = await exportNotionBundle({
        config: runtimeConfig,
        rootDir: ROOT_DIR,
        workspace: workspaceJson,
        briefMarkdown,
        messagePlan: messagePlanJson,
        diagramSpec: diagramSpecJson,
        previewManifest,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_library",
    {
      title: "Orbit Library",
      description:
        "Save, list, load, or update items in Orbit's local library of templates, components, modules, and programs. " +
        "action='save': save a new item with versioning and metadata (requires: item_type, title). " +
        "action='list': search or browse the library. " +
        "action='load': load a saved item including its artifact payload and files (requires: item_type, slug). " +
        "action='update': update metadata for a saved item without overwriting source files (requires: item_type, slug).",
      inputSchema: {
        action: z.enum(["save", "list", "load", "update"]),
        item_type: z.enum(["email_template", "email_component", "module", "program"]).optional(),
        slug: z.string().optional(),
        version: z.string().optional(),
        library_dir: z.string().optional(),
        title: z.string().optional(),
        tags: z.array(z.string()).optional(),
        status: z.string().optional(),
        favorite: z.boolean().optional(),
        notes: z.string().optional(),
        artifact_json: z.string().optional(),
        files_json: z.string().optional(),
        metadata_json: z.string().optional(),
        query: z.string().optional(),
        favorites_only: z.boolean().optional(),
        version_label: z.string().optional(),
        metadata_patch_json: z.string().optional()
      }
    },
    async ({
      action,
      item_type: itemType,
      slug,
      version,
      library_dir: libraryDir,
      title,
      tags,
      status,
      favorite,
      notes,
      artifact_json: artifactJson,
      files_json: filesJson,
      metadata_json: metadataJson,
      query,
      favorites_only: favoritesOnly,
      version_label: versionLabel,
      metadata_patch_json: metadataPatchJson
    }) => {
      if (action === "save") {
        if (!itemType) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "item_type is required for action=save" });
        if (!title) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "title is required for action=save" });
        const { value: artifact, error: artifactError } = parseToolJson(artifactJson, "artifact_json", null);
        if (artifactError) return artifactError;
        const { value: files, error: filesError } = parseToolJson(filesJson, "files_json", {});
        if (filesError) return filesError;
        const { value: metadata, error: metadataError } = parseToolJson(metadataJson, "metadata_json", {});
        if (metadataError) return metadataError;
        const result = saveLibraryItem({
          config: runtimeConfig,
          libraryDir,
          itemType,
          slug,
          version,
          title,
          tags,
          status,
          favorite,
          notes,
          artifact,
          files,
          metadata
        });
        return makeJsonToolResponse(result);
      }
      if (action === "list") {
        const result = listLibraryItems({
          config: runtimeConfig,
          libraryDir,
          itemType,
          query,
          tags,
          favoritesOnly,
          status
        });
        return makeJsonToolResponse(result);
      }
      if (action === "load") {
        if (!itemType) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "item_type is required for action=load" });
        if (!slug) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "slug is required for action=load" });
        const result = loadLibraryItem({
          config: runtimeConfig,
          libraryDir,
          itemType,
          slug,
          version
        });
        return makeJsonToolResponse(result);
      }
      // action === "update"
      if (!itemType) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "item_type is required for action=update" });
      if (!slug) return makeJsonToolResponse({ status: "error", code: "missing_input", message: "slug is required for action=update" });
      const { value: metadataPatch, error: metadataPatchError } = parseToolJson(metadataPatchJson, "metadata_patch_json", undefined);
      if (metadataPatchError) return metadataPatchError;
      const result = updateLibraryItem({
        config: runtimeConfig,
        libraryDir,
        itemType,
        slug,
        version,
        tags,
        favorite,
        status,
        notes,
        versionLabel,
        metadataPatch
      });
      return makeJsonToolResponse(result);
    }
  );

  // ─────────────────────────────────────────────────────────────
  // PURE-FUNCTION CALCULATORS — mirror the web apps at
  // yourorbit.team/apps so the same logic is available in-chat.
  // All seven are synchronous, deterministic, no external calls.
  // ─────────────────────────────────────────────────────────────

  // Shared confidence-level param across the A/B tools: a float 0.5-0.9999.
  // z.preprocess coerces a numeric string ("0.95") to a number so a
  // type-mismatch doesn't silently fall through to the schema default.
  const confidenceLevelSchema = z.preprocess(
    (v) => (typeof v === "string" && v.trim() !== "" && !Number.isNaN(Number(v)) ? Number(v) : v),
    z.number().min(0.5).max(0.9999)
  );
  // Maps the float levels the sizing tables support back to the percent-key
  // strings calculateSampleSize expects. Keyed by .toFixed(2) of the float.
  const CONFIDENCE_LEVEL_TO_PCT = { "0.90": "90", "0.95": "95", "0.99": "99" };

  registerToolSafe(
    "orbit_score_subject_line",
    {
      title: "Score Subject Line",
      description:
        "Rate an email subject line and preheader for grammar, spam signals, length, and inbox-preview flow. Returns a 0-100 score, a tier (sharp/decent/risky/spam), and a list of specific issues the operator can fix. Draws it in a widget as the inbox row at three list widths — where the subject clips is measured in a real engine rather than counted in characters — with every flagged word marked on the string that caused it.",
      inputSchema: {
        subject: z.string().min(1).max(MAX_MEDIUM_STRING).describe("The subject line to score"),
        preheader: z.string().max(MAX_MEDIUM_STRING).optional().describe("Optional preheader text — the second line that renders in the inbox preview")
      },
      _meta: widgetMeta(INBOX_PREVIEW_URI)
    },
    async ({ subject, preheader }) => {
      const result = scoreSubject(subject, preheader ?? "");
      if (!result) return makeJsonToolResponse({ error: "Subject cannot be empty." });
      // The subject and preheader ride on the WIDGET copy only, not the
      // text payload. The widget cannot draw an inbox row without the
      // string it is scoring; the model already has it, and putting it
      // back into the gated payload would run the slop gate over a
      // subject line this very tool has just finished scoring.
      return makeJsonToolResponse(result, {
        subject,
        preheader: preheader ?? "",
        ...result
      });
    }
  );

  registerToolSafe(
    "orbit_sample_size",
    {
      title: "Calculate A/B Test Sample Size",
      description:
        "Calculate the sample size required per arm for a two-proportion A/B test, given baseline conversion rate, minimum detectable effect, and desired statistical power. Also returns test duration in days if daily volume is provided.",
      inputSchema: {
        baseline_rate_pct: z.number().min(0.01).max(99.99).describe("Current conversion rate as a percentage (e.g., 3.2 for 3.2%)"),
        mde_relative_pct: z.number().min(0.1).max(500).describe("Minimum detectable effect as relative lift percentage (e.g., 10 means you want to detect a 10% lift on the baseline)"),
        // Unified with orbit_test_significance on a float 0-1 (z.preprocess
        // coerces numeric strings so a "0.95" doesn't silently fall back to
        // the default). Only 0.90 / 0.95 / 0.99 are supported by the sizing
        // tables — anything else is rejected rather than snapped silently.
        confidence_level: confidenceLevelSchema.optional().describe("Statistical confidence as a float 0-1 (supported: 0.90, 0.95, 0.99). Default: 0.95"),
        power_pct: z.enum(["80", "90", "95"]).optional().describe("Statistical power. Default: 80"),
        daily_volume: z.number().int().min(0).optional().describe("Average daily visitors per arm — used to compute expected test duration")
      }
    },
    async ({ baseline_rate_pct, mde_relative_pct, confidence_level, power_pct, daily_volume }) => {
      const level = confidence_level ?? 0.95;
      const confidencePct = CONFIDENCE_LEVEL_TO_PCT[level.toFixed(2)];
      if (!confidencePct) {
        return makeJsonToolResponse({ error: "Unsupported confidence_level. Supported values: 0.90, 0.95, 0.99." });
      }
      const result = calculateSampleSize(
        baseline_rate_pct,
        mde_relative_pct,
        confidencePct,
        power_pct ?? "80"
      );
      if (!result) {
        return makeJsonToolResponse({ error: "Invalid inputs. Check baseline rate is between 0 and 100, and MDE is positive." });
      }
      const duration = daily_volume && daily_volume > 0 ? durationDays(result.total, daily_volume) : null;
      return makeJsonToolResponse({
        per_arm: result.perArm,
        total: result.total,
        baseline_rate: result.p1,
        expected_rate: result.p2,
        expected_duration_days: duration,
        confidence_level: level,
        power_pct: power_pct ?? "80"
      });
    }
  );

  registerToolSafe(
    "orbit_test_significance",
    {
      title: "Check A/B Test Significance",
      description:
        "Run a two-proportion z-test on A/B test results. Returns z-score, p-value, lift percentage, and whether the result is statistically significant at the given confidence level.",
      inputSchema: {
        control_visitors: z.number().int().min(1).describe("Control variant: total visitors"),
        control_conversions: z.number().int().min(0).describe("Control variant: conversions"),
        variant_visitors: z.number().int().min(1).describe("Test variant: total visitors"),
        variant_conversions: z.number().int().min(0).describe("Test variant: conversions"),
        confidence_level: confidenceLevelSchema.optional().describe("Confidence threshold as a float 0-1 (default: 0.95)")
      }
    },
    async ({ control_visitors, control_conversions, variant_visitors, variant_conversions, confidence_level }) => {
      const result = compareVariants(
        control_visitors,
        control_conversions,
        variant_visitors,
        variant_conversions,
        confidence_level ?? 0.95
      );
      if (!result) {
        return makeJsonToolResponse({ error: "Invalid inputs. Check visitor counts are positive and conversions don't exceed visitors." });
      }
      return makeJsonToolResponse({
        control_rate: result.rateA,
        variant_rate: result.rateB,
        lift_pct: result.lift,
        z_score: result.z,
        p_value: result.pValue,
        confidence_pct: result.confidence,
        significant: result.significant
      });
    }
  );

  registerToolSafe(
    "orbit_ltv_payback",
    {
      title: "Calculate LTV, LTV:CAC, and Payback",
      description:
        "Calculate customer lifetime value, LTV:CAC ratio, and payback period from ARPU, gross margin, monthly churn, and CAC. Returns a tier assessment (losing/thin/marginal/healthy/strong) and a payback-period band.",
      inputSchema: {
        arpu: z.number().min(0).describe("Average revenue per user per month (in dollars)"),
        gross_margin_pct: z.number().min(0).max(100).describe("Gross margin as a percentage (e.g., 85 for 85%)"),
        monthly_churn_pct: z.number().min(0.01).max(99).describe("Monthly churn rate as a percentage (e.g., 3 for 3%)"),
        cac: z.number().min(0).describe("Customer acquisition cost (in dollars)")
      }
    },
    async ({ arpu, gross_margin_pct, monthly_churn_pct, cac }) => {
      const result = calcLtv(arpu, gross_margin_pct, monthly_churn_pct, cac);
      if (!result) {
        return makeJsonToolResponse({ error: "Invalid inputs. ARPU/margin/churn must be positive; margin and churn must be less than 100%." });
      }
      return makeJsonToolResponse({
        ltv: Math.round(result.ltv * 100) / 100,
        ltv_cac_ratio: isFinite(result.ltvCacRatio) ? Math.round(result.ltvCacRatio * 100) / 100 : null,
        payback_months: Math.round(result.payback * 10) / 10,
        contribution_per_month: Math.round(result.contributionPerMonth * 100) / 100,
        tier: tierForRatio(result.ltvCacRatio),
        payback_band: paybackBand(result.payback)
      });
    }
  );

  registerToolSafe(
    "orbit_check_push_copy",
    {
      title: "Check Push Notification Copy",
      description:
        "Check how a push notification title and body render across iOS, Android, and Web — returning truncation warnings and the truncated preview for each platform. Android truncates most aggressively (100 chars body); iOS has the most room (178 chars body). Draws it in a widget as the same notification on all three platforms side by side, each cut where that platform cuts it, with what each one drops named.",
      inputSchema: {
        title: z.string().min(1).max(MAX_MEDIUM_STRING).describe("Push notification title"),
        body: z.string().min(1).max(MAX_LONG_STRING).describe("Push notification body")
      },
      _meta: widgetMeta(PUSH_MATRIX_URI)
    },
    async ({ title, body }) => {
      const result = checkPushCopy(title, body);
      return makeJsonToolResponse(result, result);
    }
  );

  registerToolSafe(
    "orbit_check_email_size",
    {
      title: "Check Email Size (Gmail Clipping)",
      description:
        "Single-check tool: check whether an email will be clipped by Gmail's 102 KB threshold. Pass either the raw HTML string or a byte count. Returns the size, the % of the limit used, a tier (plenty-of-room / comfortable / at-risk / clips), and a recommendation. " +
        "For a full pre-send verdict use orbit_qa_email, which runs this check alongside accessibility and dark-mode checks in one pass.",
      inputSchema: {
        html: z.string().min(1).max(500_000).optional().describe("The raw email HTML string. Mutually exclusive with bytes."),
        bytes: z.number().int().min(0).optional().describe("Pre-measured size in bytes. Mutually exclusive with html.")
      }
    },
    async ({ html, bytes }) => {
      if (html === undefined && bytes === undefined) {
        return makeJsonToolResponse({ error: "Provide either html or bytes." });
      }
      const input = html !== undefined ? html : bytes;
      const result = checkEmailSize(input);
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_liquid_snippet",
    {
      title: "Generate Liquid Snippet",
      description:
        "Generate a Braze Liquid snippet for personalised date / text / control-flow rendering. Supports common date formats (long-month-day-year, iso, day-of-week, time-12h, etc.), text filters (upcase, downcase, capitalize), and if/else fallback blocks.",
      inputSchema: {
        attribute: z.string().min(1).max(MAX_SHORT_STRING).describe("Liquid attribute name (e.g., 'first_name', 'order_total')"),
        category: z.enum(["date", "text", "control-flow"]).describe("Snippet category"),
        filter: z.string().max(MAX_SHORT_STRING).optional().describe("For date: one of long-month-day-year, day-month-year, iso, short-month-day, day-of-week, time-12h, time-24h. For text: upcase, downcase, capitalize."),
        fallback: z.string().max(MAX_SHORT_STRING).optional().describe("Fallback value if the attribute is empty (text / control-flow only)"),
        date_offset_days: z.number().int().optional().describe("For date category only: offset 'now' by N days (e.g., 7 for a week from now)")
      }
    },
    async ({ attribute, category, filter, fallback, date_offset_days }) => {
      const result = generateLiquidSnippet({
        attribute,
        category,
        filter,
        fallback,
        dateOffset: date_offset_days ?? 0
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_check_version",
    {
      title: "Check Orbit Version",
      description:
        "Compare your installed Orbit version against the latest release on GitHub. Returns status: up_to_date, update_available, or ahead, with the published version number and a download link when an update is available.",
      inputSchema: {}
    },
    async () => {
      const result = await checkOrbitVersion({ installedVersion: ORBIT_VERSION });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_continue_job",
    {
      title: "Continue a paused Orbit operation",
      description:
        "Resume a prior Orbit tool call that hit the Claude context limit before finishing. Pass the continuation_token from the earlier response — Orbit will reload the checkpointed work state and pick up where it left off. If the token has expired (>1h old), was never created, or is already in progress, you'll get a structured error explaining what to do next.",
      inputSchema: {
        continuation_token: z.string().min(1).describe("The continuation_token returned by a prior tool response that hit the context limit.")
      }
    },
    async (args) => {
      const token = args?.continuation_token;
      if (!token) {
        return makeJsonToolResponse({
          status: "error",
          code: "missing_token",
          message: "continuation_token is required.",
          suggested_next_steps: ["Pass the continuation_token from the prior tool response."]
        });
      }

      // Attempt to claim the checkpoint — rejects if already in use
      // elsewhere, expired, or missing.
      const claim = claimCheckpoint(token);
      if (!claim.ok) {
        const info = checkpointInfo(token);
        if (claim.reason === "in_use") {
          return makeJsonToolResponse({
            status: "error",
            code: "already_in_progress",
            message: "This continuation is already being processed. Wait for it to complete before calling again.",
            suggested_next_steps: ["Tell the user another resume is already in flight; ask them to wait a moment and try again."]
          });
        }
        // Distinguish "Orbit restarted since you paused" from "an
        // hour has passed or the token was never valid". Both surface
        // as not-found in the registry, but the user-facing reason is
        // very different — framing it accurately saves a support round
        // trip where the user insists "but I only paused 5 minutes ago".
        const reason = classifyMissingCheckpoint();
        if (reason === "server_restarted") {
          return makeJsonToolResponse({
            status: "error",
            code: "continuation_lost_on_restart",
            message: "This continuation was cleared when Orbit restarted. Paused work is held in memory only and doesn't survive an Orbit restart (quitting Claude Desktop, reloading the extension, or a machine sleep/wake cycle).",
            suggested_next_steps: [
              "Tell the user the paused work was cleared by an Orbit restart — not a timeout. Continuations live in memory only and don't survive a restart.",
              "Offer to re-run the original request fresh — they shouldn't have to re-describe what they wanted."
            ]
          });
        }
        return makeJsonToolResponse({
          status: "error",
          code: "continuation_expired",
          message: "This continuation has expired or wasn't found. Continuations live for one hour and are cleared if Orbit restarts.",
          suggested_next_steps: [
            "Tell the user the paused work has expired (continuations don't persist forever).",
            "Offer to re-run the original request fresh — they shouldn't have to re-describe what they wanted."
          ]
        });
      }

      const { entry } = claim;

      // Version mismatch — the tool may have changed between save
      // and resume. Safer to fail than return subtly-wrong results.
      if (entry.version !== ORBIT_VERSION) {
        releaseCheckpoint(token);
        completeCheckpoint(token);
        return makeJsonToolResponse({
          status: "error",
          code: "version_mismatch",
          message: `Continuation was saved under Orbit ${entry.version}; you're on ${ORBIT_VERSION}. Safer to restart the operation than resume across versions.`,
          suggested_next_steps: [
            "Tell the user Orbit updated between calls so the paused work can't resume safely.",
            "Offer to re-run the original request under the current version."
          ]
        });
      }

      // Look up the original tool's raw handler and redispatch with
      // the _continue_token passthrough. The wrapper runs again so
      // the resumed call gets its own deadline + truncation + trace.
      const handler = TOOL_HANDLERS.get(entry.tool);
      if (!handler) {
        releaseCheckpoint(token);
        completeCheckpoint(token);
        return makeJsonToolResponse({
          status: "error",
          code: "tool_not_found",
          message: `Checkpoint references tool "${entry.tool}" which is no longer registered.`,
          suggested_next_steps: [
            "Tell the user the paused operation's source tool is gone (likely after an Orbit update).",
            "Offer to re-run the original request using current tools."
          ]
        });
      }

      try {
        const resumeArgs = { ...entry.args, _continue_token: token };
        const wrapped = withToolErrorHandling(entry.tool, handler);
        return await wrapped(resumeArgs, {});
      } finally {
        releaseCheckpoint(token);
      }
    }
  );

  // -------------------------------------------------------------------
  // Stripo API integration — onboarding, sync, design system, compose
  // -------------------------------------------------------------------

  registerToolSafe(
    "orbit_setup_stripo",
    {
      title: "Connect Stripo to Orbit",
      description:
        "Walk the user through connecting their Stripo account to Orbit. Reports which Stripo credentials are present, runs live probes against Stripo's Plugin and REST APIs, and returns a step-by-step markdown checklist (Plugin ID + Secret Key, REST API token, Master Template setup). Onboarding instructions also cover the HTML-comment best-practice for documenting static-asset Smart Property intent (durable across Stripo's wizard re-registration passes). Run this first before any other orbit_*_stripo_* tool.",
      inputSchema: {
        action: z
          .enum(["check", "instructions"])
          .optional()
          .describe(
            "'check' (default) probes any present credentials live against Stripo. 'instructions' returns the markdown checklist without making network calls."
          )
      }
    },
    async ({ action }) => {
      const result = await setupStripo({ config: runtimeConfig, action: action ?? "check" });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_sync_stripo_modules",
    {
      title: "Sync Stripo Modules to Orbit Library",
      description:
        "Pull all custom saved modules from the user's Stripo workspace via the REST API and save each into Orbit's local library. Classifies modules using Stripo's own category taxonomy (header / hero / content / footer). Modules previously synced but no longer present in Stripo are tagged as archived (never hard-deleted). Re-run any time saved modules change in Stripo.",
      inputSchema: {}
    },
    async () => {
      const result = await syncStripoModules({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_list_stripo_modules",
    {
      title: "List Synced Stripo Modules",
      description:
        "Read Stripo modules from Orbit's local library (does NOT call Stripo's API). Filter by classification (header / hero / content / footer) or free-text search. Returns lightweight per-module summaries by default; pass include_html: true to get file paths for the assembler. Each item includes slot_definitions (if the module has Smart Element variable bindings) — these are the varNames to reference in orbit_compose_stripo_email's slot_values parameter. Use this before composing an email to see what modules are available and which support per-send content variation. CAUTION: the per-item `archived` flag is tag-derived and UNRELIABLE (known to report archived:false for every module even when most were stale) — to determine which modules are actually live, list with include_html:true and treat a non-null artifact_path/html_path as the live signal.",
      inputSchema: {
        classification: z
          .enum(["header", "hero", "content", "footer", "other"])
          .optional()
          .describe("Filter to one classification bucket. Omit to list everything."),
        query: z
          .string()
          .max(MAX_SHORT_STRING)
          .optional()
          .describe("Free-text filter applied to title, slug, tags, and notes."),
        include_archived: z
          .boolean()
          .optional()
          .describe("Include modules tagged stripo_archived (default false). Note the tag — and the per-item `archived` flag it drives — is unreliable; use include_html:true + non-null artifact_path as the live-module signal."),
        include_html: z
          .boolean()
          .optional()
          .describe("Return file paths for module.html / module.css (default false; keeps responses small).")
      }
    },
    async ({ classification, query, include_archived, include_html }) => {
      const result = listStripoSyncedModules({
        config: runtimeConfig,
        classification,
        query,
        include_archived,
        include_html
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_document_stripo_design_system",
    {
      title: "Document Stripo Design System",
      description:
        "Read all synced Stripo modules and produce a markdown brief covering the module inventory, detected brand tokens (colours, fonts, dimensions), inferred composition rules, and risks (duplicate names, missing footer Liquid vars, unclassified modules). Saves to <workspace>/outputs/stripo-design-system/stripo-design-system.md. Run this after orbit_sync_stripo_modules and BEFORE orbit_compose_stripo_email — it's the source of truth Claude reads to make on-brand composition decisions.",
      inputSchema: {}
    },
    async () => {
      const result = documentStripoDesignSystem({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_compose_stripo_email",
    {
      title: "Compose Stripo Email From Synced Modules",
      description:
        "Compose an email from a sequence of synced Stripo modules. Validates the one-header / one-footer constraint, stitches the modules into a full HTML email document with CSS deduped and esd-custom-block-id attributes preserved (so the result round-trips into Stripo). Returns the assembled HTML with an explicit directive for Claude to render it as an HTML artifact immediately. Re-call with push:true to send to Stripo (requires a master template configured first). Pass `email_name` to set a program-variant name (e.g. \"Welcome - Paid\") instead of the auto-generated `Orbit · subject · YYYY-MM-DD`. Push responses include `convention_warnings` flagging em dashes in copy and hero H1s over 4 words (rules sourced from brand-kit/brand-guidelines.md and conventions/email-design-conventions.md; non-blocking).",
      inputSchema: {
        subject: z.string().min(1).max(MAX_SHORT_STRING).describe("The email subject line."),
        preheader: z
          .string()
          .max(MAX_SHORT_STRING)
          .optional()
          .describe("Optional preheader (preview text shown after subject in inbox)."),
        module_sequence: z
          .array(z.union([z.number(), z.string()]))
          .min(2)
          .max(MAX_MEDIUM_ARRAY)
          .describe(
            "Ordered array of module references. Each entry is either a Stripo numeric ID (from orbit_list_stripo_modules) or a library ID (`module:stripo-<id>:v1`). Position 0 must be a header; the last position must be a footer; everything in between is body content."
          ),
        copy_overrides: z
          .record(z.string(), z.record(z.string(), z.string()))
          .optional()
          .describe(
            "Per-module text replacements: { '<stripo_id>': { 'find string': 'replace with' } }. Use to swap default copy in a module without re-saving it in Stripo."
          ),
        image_overrides: z
          .record(z.string(), z.string())
          .optional()
          .describe("Global image src replacements: { 'old_url': 'new_url' }. Applied to the local preview only — not sent to Stripo on push. Use slot_values for push-time image substitution."),
        slot_values: z
          .record(
            z.string(),
            z.union([
              z.record(z.string(), z.string()),
              z.object({
                values: z.record(z.string(), z.string()).optional(),
                content: z
                  .array(
                    z.object({
                      id: z.union([z.string(), z.number()]),
                      values: z.record(z.string(), z.string()).optional()
                    })
                  )
                  .optional()
              })
            ])
          )
          .optional()
          .describe(
            "Per-module Smart Element variable substitutions baked into the Stripo-generated email at push time. Two accepted shapes per module — pick whichever fits the module: " +
            "(1) Flat for standalone modules with Smart Element bindings — { '<stripo_module_id>': { '<varName>': '<value>' } }. " +
            "(2) Nested for Smart Container modules whose layout slots host child modules (per Stripo canonical-JSON content[] spec) — { '<stripo_module_id>': { values: { ... }, content: [{ id: '<childId>', values: { ... } }, ...] } }. " +
            "varNames must match bindings registered in the module's Data tab (Smart Properties) in the Stripo editor. Text, URL (href), image src, and alt bindings are all supported. Unknown varNames and unknown child module ids are rejected before push with a clear error. Requires push:true; ignored on preview-only compose. To discover available varNames and whether a module is a Smart Container, call orbit_inspect_stripo_module_bindings."
          ),
        html_overrides: z
          .object({
            cta_text: z.string().max(200).optional().describe("Replace the text content of all a.es-button CTA buttons in the Stripo-rendered email. Applied after Stripo generates the email server-side (client-side Cheerio patch). Requires push:true."),
            cta_href: z.string().max(2000).optional().describe("Replace the href attribute on all a.es-button CTA buttons. Requires push:true."),
          })
          .optional()
          .describe(
            "Post-render HTML overrides applied to the Stripo-generated email via Cheerio before Braze sync. Bypasses Stripo's write-API dead ends (PUT/PATCH return 405; inline-html dataSources are silently regenerated). Stripo is used as source-of-structure only — the patched HTML is returned for Braze and never pushed back to Stripo. Requires push:true."
          ),
        email_name: z
          .string()
          .min(1)
          .max(200)
          .optional()
          .describe(
            "Optional override for the email's display name in Stripo's workspace. Use a program-variant name like \"Welcome - Paid\" or \"Example Nudge A\" so emails are identifiable in the Stripo email list without opening each one. Stripo rejects square brackets in email names so any [ or ] characters are stripped defensively. When omitted, falls back to the auto-generated `Orbit · <subject_first_60_chars> · <YYYY-MM-DD>` format. Requires push:true."
          ),
        push: z
          .boolean()
          .optional()
          .describe(
            "If true, attempt to push the assembled email to Stripo via generateemail (requires Stripo Master Template ID set). Default false: returns the preview only."
          )
      }
    },
    async ({ subject, preheader, module_sequence, copy_overrides, image_overrides, slot_values, html_overrides, email_name, push }) => {
      const result = await composeStripoEmail({
        config: runtimeConfig,
        subject,
        preheader,
        module_sequence,
        copy_overrides,
        image_overrides,
        slot_values,
        html_overrides,
        email_name,
        push
      });
      // When the tool returns an artifact_directive, surface that as
      // the primary text content so Claude renders the HTML artifact
      // automatically. Other status paths return structured JSON only.
      if (result.artifact_directive) {
        return {
          content: [{ type: "text", text: result.artifact_directive }],
          structuredContent: {
            status: result.status,
            composition_plan: result.composition_plan,
            css_warnings: result.css_warnings
          }
        };
      }
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_get_stripo_email",
    {
      title: "Get Stripo Email By ID",
      description:
        "Fetch a single generated email from your Stripo workspace by its numeric email ID (GET /emails/<id>). Returns the API's JSON for that email — useful for recovering the rendered copy or structure of an email pushed earlier, since slot_values are baked in server-side at push time and don't appear in local compose previews. Read-only. " +
        "Large emails (a branded header + comparison table can exceed the ~100 KB tool-response ceiling) come back truncated in the default mode — use body_mode 'omit' or 'grep' to inspect them without the full body.",
      inputSchema: {
        email_id: z
          .union([z.number(), z.string()])
          .describe("The numeric Stripo email ID (e.g. 20000006)."),
        body_mode: z
          .enum(["full", "omit", "grep"])
          .optional()
          .describe("How to return the HTML body. 'full' (default): whole email object. 'omit': metadata + html_byte_count + structure keys, no body — confirm a large email pushed without hauling it back. 'grep': metadata + html_byte_count + only the lines matching `grep` (with context)."),
        grep: z
          .string()
          .max(MAX_SHORT_STRING)
          .optional()
          .describe("Substring to search the HTML body for (case-insensitive). Required when body_mode is 'grep'. Returns matching lines with 2 lines of context each.")
      }
    },
    async ({ email_id, body_mode, grep }) => {
      const result = await getStripoEmail({ config: runtimeConfig, emailId: email_id, bodyMode: body_mode, grep });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_delete_stripo_email",
    {
      title: "Delete Stripo Emails By ID",
      description:
        "Delete one or more generated emails from your Stripo workspace by numeric email ID (DELETE /emails/<id> each). Pass a single ID or an array of IDs — only the explicit IDs given are deleted; there is no delete-all affordance. Returns a per-ID breakdown (deleted / failed) so partial failures are visible. Operates on generated emails only — master templates are protected by Orbit's write-guard and cannot be touched. Destructive: deletion is permanent in Stripo.",
      inputSchema: {
        email_ids: z
          .union([z.number(), z.string(), z.array(z.union([z.number(), z.string()]))])
          .describe("A single numeric Stripo email ID, or an array of them, to delete. Max 200 per call.")
      }
    },
    async ({ email_ids }) => {
      const result = await deleteStripoEmails({ config: runtimeConfig, emailIds: email_ids });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_check_stripo_auth",
    {
      title: "Check Stripo Authentication",
      description:
        "Live-probe Stripo credentials before relying on them. Reports whether the REST API token and Plugin credentials are configured, and actively validates the REST token with a read-only GET against the configured master template — so an expired or revoked token (the failure that blocks pushes with a 401) is caught proactively instead of mid-push. Run this before a large compose/push batch.",
      inputSchema: {}
    },
    async () => {
      const result = await checkStripoAuth({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_list_stripo_emails",
    {
      title: "List Stripo Emails",
      description:
        "List generated emails in your Stripo workspace (GET /emails) — paginated, searchable, sortable. No more driving the cabinet UI to discover email IDs. Returns total + per-item {id, name, folder_id (null = root), created/updated time, editor_url, preview_url}. " +
        "IMPORTANT: folder_id filtering is RECURSIVE — filtering by a parent folder returns emails from ALL its subfolders too. Use orbit_list_stripo_folders to discover folder IDs. Read-only; max 100 per page (page is 0-based).",
      inputSchema: {
        limit: z
          .number()
          .int()
          .min(1)
          .max(100)
          .optional()
          .describe("Emails per page (default 25, max 100)."),
        page: z
          .number()
          .int()
          .min(0)
          .optional()
          .describe("0-based page number (default 0). Combine with `total` in the response to page through."),
        query: z
          .string()
          .max(MAX_SHORT_STRING)
          .optional()
          .describe("Free-text name search (Stripo's queryStr)."),
        folder_id: z
          .union([z.number(), z.string()])
          .optional()
          .describe("Filter to a folder by numeric ID. RECURSIVE: includes emails in every subfolder under it. Get IDs from orbit_list_stripo_folders."),
        without_folder: z
          .boolean()
          .optional()
          .describe("If true, only emails at the workspace root (not filed in any folder)."),
        sorting_column: z
          .enum(["folderId", "createdTime", "updatedAt", "name", "userId"])
          .optional()
          .describe("Sort column."),
        sorting_asc: z
          .boolean()
          .optional()
          .describe("Sort ascending when true (default is Stripo's server-side ordering).")
      }
    },
    async ({ limit, page, query, folder_id, without_folder, sorting_column, sorting_asc }) => {
      const result = await listStripoEmails({
        config: runtimeConfig,
        limit,
        page,
        queryStr: query,
        folderId: folder_id,
        withoutFolder: without_folder,
        sortingColumn: sorting_column,
        sortingAsc: sorting_asc
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_list_stripo_folders",
    {
      title: "List Stripo Folders",
      description:
        "Fetch the full recursive folder tree of your Stripo workspace (GET /folders/EMAIL or /folders/TEMPLATE). Each node: {id, name, type, treeRef, children[]}. " +
        "READ-ONLY discovery: Stripo has NO folder create/move/write API — moving an email into a folder is still a cabinet-UI operation. Use this tree to find destination folder IDs for the UI move recipe, and to feed folder_id filters into orbit_list_stripo_emails.",
      inputSchema: {
        type: z
          .enum(["EMAIL", "TEMPLATE"])
          .optional()
          .describe("Which folder tree to fetch (default EMAIL).")
      }
    },
    async ({ type }) => {
      const result = await listStripoFolders({ config: runtimeConfig, type: type ?? "EMAIL" });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_list_stripo_templates",
    {
      title: "List Stripo Templates",
      description:
        "List templates in your Stripo workspace (GET /templates) — paginated with total. Auto-discovers the master template ID: each item carries template_id, name, title, editor_url, preview_url, plus is_configured_master marking the template Orbit is currently configured to push into. Use during setup instead of copying the ID out of the editor URL by hand. Read-only.",
      inputSchema: {
        limit: z
          .number()
          .int()
          .min(1)
          .max(100)
          .optional()
          .describe("Templates per page (default 25, max 100)."),
        page: z
          .number()
          .int()
          .min(0)
          .optional()
          .describe("0-based page number (default 0)."),
        query: z
          .string()
          .max(MAX_SHORT_STRING)
          .optional()
          .describe("Free-text name search (Stripo's queryStr).")
      }
    },
    async ({ limit, page, query }) => {
      const result = await listStripoTemplates({ config: runtimeConfig, limit, page, queryStr: query });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_import_stripo_template",
    {
      title: "Import MJML as a New Stripo Template",
      description:
        "CREATE a brand-new Stripo template from an MJML document (POST /templates/import/mjml — Stripo compiles the MJML to editor-compatible HTML server-side). This is Stripo's ONLY API door into template creation; there is no raw-HTML creation endpoint, and existing templates stay API-read-only. " +
        "By default (verify:true) the template is READ BACK after import and its HTML is checked for the esd-email-gen-area marker + the zero-padding rule — a template without the marker cannot receive composed emails, and the response's next_step carries the one manual editor instruction to add it. " +
        "Returns template_id + editor_url + preview_url + the verification report; never the compiled HTML. Counts 1 against the plan's email_and_template quota (orbit_get_stripo_limits). " +
        "Probe-confirmed 2026-07-16: Stripo's compiler emits the full esd- parse skeleton (drag-and-drop editable) and passes css-class through, but DROPS mj-raw content entirely — the gen-area marker can NOT be smuggled via mj-raw and always needs the one manual editor step. Square brackets in template_name are accepted by Stripo (unlike emailName) but stripped anyway for naming-convention consistency.",
      inputSchema: {
        mjml: z
          .string()
          .min(1)
          .max(MAX_LONG_STRING)
          .describe("The full MJML document (must contain an <mjml> root). Compiled server-side by Stripo."),
        template_name: z
          .string()
          .min(1)
          .max(MAX_SHORT_STRING)
          .describe("Name for the new template. Square brackets are stripped for naming-convention consistency (middot-separated, e.g. 'Orbit · Master v2 · 2026-07-16')."),
        folder_id: z
          .number()
          .int()
          .optional()
          .describe("Optional numeric TEMPLATE folder ID to file the template into (orbit_list_stripo_folders type=TEMPLATE)."),
        verify: z
          .boolean()
          .optional()
          .describe("Read the template back and run the gen-area + padding checks after import (default true). Stripo has silent-2xx heritage — leave this on unless you have a reason not to.")
      }
    },
    async ({ mjml, template_name, folder_id, verify }) => {
      const result = await importStripoTemplateFromMjml({
        config: runtimeConfig,
        mjml,
        templateName: template_name,
        folderId: folder_id,
        verify: verify ?? true
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_export_stripo_email_html",
    {
      title: "Export Stripo Email as Send-Ready HTML",
      description:
        "Export one generated email as compiled, CSS-inlined, send-ready HTML (GET /export/html/emails/<id>) — the same output as Stripo's UI export. Writes the file under Orbit's outputs dir and returns html_path + byte count (never the raw HTML — large emails blow the tool-result cap). " +
        "⚠️ METERED: exports draw down a shared org quota (~300/period) — check orbit_get_stripo_limits first and NEVER loop this across a workspace. Emails only: template export exists upstream but strips the esd-email-gen-area marker (not round-trippable), so it is deliberately not exposed. For Braze delivery use orbit_export_stripo_email_to_braze instead (unmetered — it reads GET /emails/<id>).",
      inputSchema: {
        email_id: z
          .union([z.number(), z.string()])
          .describe("The numeric Stripo email ID to export."),
        minimize: z
          .boolean()
          .optional()
          .describe("If true, Stripo compresses/minifies the exported HTML (default false)."),
        set_image_sizes: z
          .boolean()
          .optional()
          .describe("If true, Stripo writes explicit width/height attributes on images (default false).")
      }
    },
    async ({ email_id, minimize, set_image_sizes }) => {
      const result = await exportStripoEmailHtml({
        config: runtimeConfig,
        emailId: email_id,
        minimize: minimize ?? false,
        setImageSizes: set_image_sizes ?? false
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_get_stripo_limits",
    {
      title: "Get Stripo Organization Limits",
      description:
        "Read the Stripo org's quota counters (GET /organizationLimits): email_and_template (TOTAL stored emails+templates vs the plan cap — pushes fail once it's hit; deleting superseded emails frees it), export (the metered /export/html quota), and timer. Each surfaces count / limit / remaining / renewal_time, with warnings when usage passes 85%. Check before push batches and before any HTML export. Read-only.",
      inputSchema: {}
    },
    async () => {
      const result = await getStripoLimits({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_export_stripo_email_to_braze",
    {
      title: "Export Stripo Email(s) to Braze as Email Templates",
      // Implementation notes (kept out of the model-facing description to
      // keep it short):
      //   • Stripo has NO native export-to-ESP API endpoint (verified:
      //     OPTIONS /emails/<id> allows only DELETE/GET/HEAD/OPTIONS, and
      //     every /export, /esp, /integrations route 404s); the GUI
      //     'Export to ESP/Braze' is UI-only. This tool reproduces it: it
      //     reads each email's rendered production HTML, subject, and
      //     preheader via GET /emails/<id> on Stripo, then creates a Braze
      //     email template via POST /templates/email/create (or /update).
      //   • Dedupe: by default it lists existing Braze templates and UPDATES
      //     any whose name matches the Stripo email's name (force_create:true
      //     for brand-new; dedupe_by_name:false to skip the lookup). An
      //     explicit braze_template_map takes precedence per id.
      //   • Liquid is carried through as literal {{...}} — Braze resolves it
      //     at send time (liquid_tag_count reported per email).
      //   • Returns IDs/names/Braze template IDs/dashboard URLs/byte counts
      //     only — never raw HTML, to stay inside the tool-result size cap.
      description:
        "Braze-only alias of orbit_export_stripo_email_to_esp (platform:\"braze\"), kept for compatibility — see that tool for the full contract. " +
        "STRIPO emails → Braze email templates, updating the same-named template in place rather than duplicating it.",
      inputSchema: {
        email_ids: z
          .union([z.number(), z.string(), z.array(z.union([z.number(), z.string()]))])
          .describe("One Stripo email ID, or an array. Max 100 per call."),
        braze_template_map: z
          .preprocess(
            // Some MCP client/harness layers serialise object/array params to a JSON
            // string before they reach the server (confirmed 2026-06-17: an array map
            // arrived as a string and Zod rejected it). Parse that back first, then
            // normalise the legacy array-of-pairs form to the record shape so the
            // schema can stay a plain record — the union cost ~450 bytes of the
            // tools/list budget for a form no caller has to stop using.
            (v) => {
              let out = v;
              if (typeof out === "string") {
                try {
                  out = JSON.parse(out);
                } catch {
                  return out;
                }
              }
              if (Array.isArray(out)) {
                const asRecord = {};
                for (const entry of out) {
                  const sid = entry?.stripo_email_id ?? entry?.stripoEmailId;
                  const bid = entry?.braze_email_template_id ?? entry?.brazeEmailTemplateId;
                  if (sid != null && bid) asRecord[String(sid)] = String(bid);
                }
                return asRecord;
              }
              return out;
            },
            z.record(z.string(), z.string())
          )
          .optional()
          .describe(
            "Stripo email ID → existing Braze email_template_id; matched entries UPDATE that template."
          ),
        dedupe_by_name: z
          .boolean()
          .optional()
          .describe("Default true. Update the same-named template instead of duplicating it."),
        force_create: z
          .boolean()
          .optional()
          .describe("Always create a new template."),
        name_prefix: z
          .string()
          .optional()
          .describe("Prefix for each template name."),
        tags: z
          .array(z.string())
          .optional()
          .describe("Braze tags for each template."),
        dry_run: z
          .boolean()
          .optional()
          .describe("Plan only; write nothing.")
      }
    },
    async ({ email_ids, braze_template_map, dedupe_by_name, force_create, name_prefix, tags, dry_run }) => {
      const result = await exportStripoEmailsToBraze({
        config: runtimeConfig,
        emailIds: email_ids,
        brazeTemplateMap: braze_template_map,
        dedupeByName: dedupe_by_name ?? true,
        forceCreate: force_create ?? false,
        namePrefix: name_prefix ?? null,
        tags: tags ?? [],
        dryRun: dry_run ?? false
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_export_stripo_email_to_esp",
    {
      title: "Export Stripo Email(s) to an ESP as Templates",
      // Implementation notes (kept out of the model-facing description to
      // keep the tools/list payload small):
      //   • Stripo has NO native export-to-ESP API (verified: OPTIONS
      //     /emails/<id> allows only DELETE/GET/HEAD/OPTIONS). This reads
      //     GET /emails/<id>, merges Stripo's separate `css` field into the
      //     html (inlined onto elements, @media folded into <head>), then
      //     calls the destination adapter's pushTemplate through the ESP
      //     registry — so adding an ESP means adding pushTemplate, not
      //     touching this tool.
      //   • platform=braze delegates to the Braze path, which keeps
      //     dedupe-by-name and the provenance guard that refuses to
      //     overwrite a template Orbit did not create.
      //   • Customer.io returns the central {unsupported} shape — refusal:
      //     "orbit_gap", because its Design Studio API DOES publish template
      //     CRUD and Orbit has not built the adapter path. Never a faked
      //     success, never an error, and never blamed on Customer.io.
      //   • Returns ids/names/byte counts only, never raw HTML.
      description:
        "Turn finished STRIPO emails into email templates on your ESP — no GUI export. Stripo's separate stylesheet is merged in, so CTAs and padding render. " +
        "Works on braze, iterable, klaviyo, mailchimp and sfmc; customerio stores but cannot PUBLISH via API (publish in-app). " +
        "Braze updates the same-named template in place; elsewhere pass template_map (each run returns one) to update instead of creating a duplicate.",
      inputSchema: {
        email_ids: z
          .union([z.number(), z.string(), z.array(z.union([z.number(), z.string()]))])
          .describe("One numeric Stripo email ID, or an array. Max 100 per call."),
        platform: z
          .enum(["braze", "iterable", "customerio", "klaviyo", "mailchimp", "sfmc"])
          .optional()
          .describe("Destination ESP. Omit for ORBIT_DEFAULT_PLATFORM, then braze."),
        template_map: z
          .preprocess(
            (v) => {
              if (typeof v === "string") {
                try {
                  return JSON.parse(v);
                } catch {
                  return v;
                }
              }
              return v;
            },
            z.record(z.string(), z.string())
          )
          .optional()
          .describe("Stripo email ID → existing ESP template id; matched entries UPDATE that template."),
        name_prefix: z
          .string()
          .optional()
          .describe("Prefix prepended to each template name."),
        dry_run: z
          .boolean()
          .optional()
          .describe("Fetch each email and report the planned write, without writing.")
      }
    },
    async ({ email_ids, platform, template_map, name_prefix, dry_run }) => {
      const result = await exportStripoEmailsToEsp({
        config: runtimeConfig,
        emailIds: email_ids,
        platform,
        templateMap: template_map,
        namePrefix: name_prefix ?? null,
        dryRun: dry_run ?? false
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_audit_stripo_modules",
    {
      title: "Audit Stripo Modules for Structural Issues",
      description:
        "Run a structural audit against every synced Stripo module. Catches orphaned es-right/es-left floats (the lopsided-block bug), STRIPE modules that captured multi-column layouts, sub-600px widths, missing image alt text, footer modules without unsubscribe Liquid vars, static-asset Smart Property patterns missing the HTML-comment intent marker, nesting hazards (esd-gen-* classes on wrappers that swallow inner-element edits), and (optionally) broken image URLs. Generates a markdown audit doc at ~/Orbit/outputs/stripo-audit/. Run after orbit_sync_stripo_modules. Fixable findings can be patched via orbit_fix_stripo_module (returns corrected HTML for paste-back into Stripo's module editor — the REST API is read-only for modules).",
      inputSchema: {
        check_image_urls: z
          .boolean()
          .optional()
          .describe(
            "If true, also HEAD-check every image URL across modules and flag 4xx/5xx as image_url_unreachable. Slower (one HTTP request per unique image). Default false."
          )
      }
    },
    async ({ check_image_urls }) => {
      const result = await auditStripoModules({ config: runtimeConfig, check_image_urls });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_fix_stripo_module",
    {
      title: "Generate Corrected HTML for a Stripo Module",
      description:
        "Returns the corrected HTML for a Stripo module + step-by-step paste-back instructions for Stripo's module editor. Auto-fixes are available for orphaned_float and sub_600_width findings. Stripo's REST API does not expose module editing, so the fix is necessarily manual: paste, save in Stripo, re-sync. Run orbit_audit_stripo_modules first to discover findings.",
      inputSchema: {
        stripo_id: z
          .union([z.number(), z.string()])
          .describe("The Stripo numeric module ID (from orbit_audit_stripo_modules findings)."),
        fix_class: z
          .enum(["orphaned_float", "sub_600_width"])
          .describe("Which check class to apply. Only auto-fixable codes are accepted.")
      }
    },
    async ({ stripo_id, fix_class }) => {
      const result = fixStripoModule({
        config: runtimeConfig,
        stripo_id,
        fix_class
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_probe_stripo_values",
    {
      title: "Probe Stripo `values` Field (Diagnostic)",
      description:
        "Diagnostic probe — exercises the older `data-stripo-slot` markup pattern (NOT what Orbit's production setup uses). Production modules use `esd-dynamic-block` Smart Element bindings instead. Creates up to 10 throwaway emails in your Stripo workspace (all named `Orbit · values-probe ·` for easy bulk-delete), exercising baseline, per-module + top-level value placement, empty strings, script injection, Liquid passthrough, unknown keys, and HTML in slot values. Auto-picks Module A (no data-stripo-slot markup) and Module B (has markup) from your synced modules; tests against Module B are skipped if no marked-up module exists yet. Writes findings to <workspace>/outputs/stripo-values-probe/<timestamp>.md. Kept for regression-detection if Stripo's API behaviour changes.",
      inputSchema: {
        module_a_id: z
          .union([z.number(), z.string()])
          .optional()
          .describe(
            "Optional Stripo numeric module ID to use as Module A (the unmarked baseline). Default: auto-pick the first synced module with zero data-stripo-slot attributes."
          ),
        module_b_id: z
          .union([z.number(), z.string()])
          .optional()
          .describe(
            "Optional Stripo numeric module ID to use as Module B (the marked-up module). Default: auto-pick the first synced module that contains data-stripo-slot attributes. Module B tests skip cleanly if neither override nor auto-pick succeeds."
          )
      }
    },
    async ({ module_a_id, module_b_id }) => {
      const result = await probeStripoValues({
        config: runtimeConfig,
        options: { module_a_id, module_b_id }
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_probe_stripo_inline_html",
    {
      title: "Probe Stripo Inline-HTML Push Paths (Diagnostic)",
      description:
        "Diagnostic probe — empirically confirms that pushing locally-assembled HTML into a Stripo email is NOT supported by Stripo's API. All three inline-HTML paths (legacy `areas` shape, `dataSources` inline html, edit-after-push via PUT) fail — the first two silently. Tests each path in turn and verifies the sentinel HTML appears in the fetched rendered email. Auto-discovers the gen-area name from the master template (never hardcoded). Writes findings to <workspace>/outputs/stripo-inline-html-probe/<timestamp>.md. Kept for regression-detection. Not user setup guidance.",
      inputSchema: {}
    },
    async () => {
      const result = await probeStripoInlineHtml({ config: runtimeConfig });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_inspect_stripo_module_bindings",
    {
      title: "Inspect Stripo Module Bindings",
      description:
        "Diagnostic report on a single Stripo module: which Smart Property variables are registered (and therefore substitutable via slot_values), which esd-gen-* CSS class hooks exist in the module HTML, whether the module looks like a Smart Container (layout shell with empty slots that accept child modules via content[]), and whether the module has a top-level OG-preview link field (the Smart Element wizard dead-end that silently drops CTA bindings). Also flags static-asset patterns (repeating fixed assets registered as Smart Properties without an HTML-comment intent marker) and nesting hazards (esd-gen-* classes on wrapper elements that swallow inner-element edits). Returns the recommended varNames to pass in slot_values today and short actionable notes for the author when bindings are missing or mis-routed. Reads the synced library first; falls back to Stripo's /modules/{id} endpoint if not cached. Use this to verify a module's bindings before composing against it. When notes flag orphan classes or unbound elements, invoke the `stripo-module-bindings` skill for the step-by-step registration walkthrough.",
      inputSchema: {
        stripo_module_id: z
          .union([z.string(), z.number()])
          .describe(
            "Stripo numeric module ID (as returned by orbit_sync_stripo_modules and shown in audit/inspect findings). Coerced to string internally; number or numeric-string both accepted."
          )
      }
    },
    async ({ stripo_module_id }) => {
      const result = await inspectStripoModuleBindings({
        config: runtimeConfig,
        input: { stripo_module_id }
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_probe_stripo_smart_element",
    {
      title: "Probe Stripo Smart Element API substitution (Production Path)",
      description:
        "Tests the production path for content substitution: pushing `values` via the canonical-JSON API into modules marked up with Stripo's `esd-dynamic-block` Smart Element bindings. Auto-picks the first synced module containing `esd-dynamic-block`, parses the JSON config to discover variable names, sends a sentinel value for each variable via POST /email, fetches the rendered email back via GET /emails/<id>, and verifies every sentinel appears in the rendered output. This is the only supported production path for per-send content variation in orbit_compose_stripo_email — modules must have `esd-dynamic-block` bindings registered via Stripo's Smart Elements wizard for substitution to work. Writes findings to <workspace>/outputs/stripo-smart-element-probe/<timestamp>.md.",
      inputSchema: {
        stripo_id: z
          .union([z.number(), z.string()])
          .optional()
          .describe(
            "Optional Stripo numeric module ID to use instead of auto-pick. Default: first synced module containing esd-dynamic-block markup."
          ),
        custom_module_stripo_id: z
          .union([z.number(), z.string()])
          .optional()
          .describe(
            "OPTIONAL — for the q.2.manual arm. Stripo numeric ID of a module that you have manually JSON-edited via Stripo's editor to add a custom variable binding. Pair with custom_variable_name. If omitted, the q.2.manual arm reports needs_setup with manual-setup instructions."
          ),
        custom_variable_name: z
          .string()
          .optional()
          .describe(
            "OPTIONAL — for the q.2.manual arm. The name of the custom variable you added to the manually-edited module's variables array (e.g. 'cta_text'). Pair with custom_module_stripo_id."
          )
      }
    },
    async ({ stripo_id, custom_module_stripo_id, custom_variable_name }) => {
      const result = await probeStripoSmartElement({
        config: runtimeConfig,
        options: { stripo_id, custom_module_stripo_id, custom_variable_name }
      });
      return makeJsonToolResponse(result);
    }
  );

  // -------------------------------------------------------------------
  // Stripo-aware email template learning / building / modification
  // -------------------------------------------------------------------

  registerToolSafe(
    "orbit_learn_email_template",
    {
      title: "Learn Email Template (Stripo-aware)",
      description:
        "Parse an HTML email template into Stripo-native modules + brand tokens and save it to Orbit's library. " +
        "Use this the first time a user pastes an email template — Orbit will remember it and reference the modules in future conversations. " +
        "Output preserves es-* / esd-* / MSO structure so the assembled HTML remains editable when pasted into Stripo, and renders as a design-system sheet: the module spine, the palette, a specimen drawn with their own tokens, and the contrast of the pairs that meet on the page.",
      inputSchema: {
        html: z.string().min(1).describe("The full HTML of the email template to learn."),
        template_name: z.string().optional().describe("Human-readable name for this template (default: 'master-template')."),
        output_dir: z.string().optional().describe("Optional directory to mirror the learned files into (in addition to the Orbit library)."),
        overwrite: z.boolean().optional().describe("Replace v1 of an existing template with this name. Default false — a repeat learn under the same name saves as a NEW version and leaves the old one intact.")
      },
      _meta: widgetMeta(DESIGN_SYSTEM_URI)
    },
    async ({ html, template_name: templateName, output_dir: outputDir, overwrite }) => {
      const result = learnEmailTemplate({ config: runtimeConfig, html, templateName, outputDir, overwrite });
      if (result.status !== "ok") return makeJsonToolResponse(result);
      // The sheet draws the spine, the palette and the specimen. The
      // library record and the mirrored file paths are bookkeeping and
      // stay in the text block only.
      return makeJsonToolResponse(result, {
        template_id: result.template_id,
        slug: result.slug,
        modules: result.modules,
        brand_tokens: result.brand_tokens,
        image_inventory: result.image_inventory,
        liquid_variables: result.liquid_variables
      });
    }
  );

  registerToolSafe(
    "orbit_build_email_from_template",
    {
      title: "Build Email From Learned Template (Stripo-aware)",
      description:
        "Compose a new on-brand email using the modules of a previously-learned template. " +
        "Pass the template_id returned by orbit_learn_email_template. Optional module_selection (array of module ids, indices, or types) subsets which modules to include; default is all modules in source order. " +
        "Output is Stripo-pasteable HTML with es-* / esd-* structure intact.",
      inputSchema: {
        template_id: z.string().min(1).describe("The template_id returned by orbit_learn_email_template (format: 'module:<slug>:<version>')."),
        brief: z.string().optional().describe("Short prose brief describing the email's purpose. Used as context; not auto-parsed into slots. Use orbit_modify_email_template for precise slot edits."),
        module_selection_json: z.string().optional().describe("JSON array of module ids, indices, or types to include. Default: all modules in source order."),
        image_overrides_json: z.string().optional().describe("JSON object mapping old image URLs to new URLs — e.g. {\"https://old.cdn/a.png\":\"https://new.cdn/a.png\"}."),
        output_dir: z.string().optional().describe("Optional directory to write the assembled HTML file.")
      }
    },
    async ({
      template_id: templateId,
      brief,
      module_selection_json: moduleSelectionJson,
      image_overrides_json: imageOverridesJson,
      output_dir: outputDir
    }) => {
      const { value: moduleSelection, error: selError } = parseToolJson(moduleSelectionJson, "module_selection_json", null);
      if (selError) return selError;
      const { value: imageOverrides, error: imgError } = parseToolJson(imageOverridesJson, "image_overrides_json", {});
      if (imgError) return imgError;
      const result = buildEmailFromTemplate({
        config: runtimeConfig,
        templateId,
        brief,
        moduleSelection,
        imageOverrides,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_modify_email_template",
    {
      title: "Modify Email (Stripo-aware)",
      description:
        "Apply structured edits to an assembled email based on a learned template. " +
        "Instructions are an array of operations: " +
        "{op:'remove', target:'module_id:<id>' | 'module_type:<type>' | 'module_index:<n>'}, " +
        "{op:'set_text', target:'first_cta' | 'first_heading', value:'...'}, " +
        "{op:'set_text', find:'old text', value:'new text'}, " +
        "{op:'swap_image', target:'<old_url>', value:'<new_url>'}.",
      inputSchema: {
        template_id: z.string().min(1).describe("The template_id returned by orbit_learn_email_template."),
        current_html: z.string().optional().describe("Optional HTML to modify. If omitted, Orbit assembles a fresh copy of the full learned template first."),
        instructions_json: z.string().min(1).describe("JSON array of instruction objects — see tool description for supported ops."),
        output_dir: z.string().optional().describe("Optional directory to write the modified HTML file.")
      }
    },
    async ({
      template_id: templateId,
      current_html: currentHtml,
      instructions_json: instructionsJson,
      output_dir: outputDir
    }) => {
      const { value: instructions, error: instError } = parseToolJson(instructionsJson, "instructions_json", []);
      if (instError) return instError;
      const result = modifyEmailTemplate({
        config: runtimeConfig,
        templateId,
        currentHtml,
        instructions,
        outputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  // -------------------------------------------------------------------
  // 0.16.0: Deliverability auth, HTML quality, segmentation math,
  // content helpers, and ecomm calculators.
  // -------------------------------------------------------------------

  registerToolSafe(
    "orbit_check_email_auth",
    {
      title: "Check Email Auth (SPF / DKIM / DMARC)",
      description:
        "Resolve real DNS records for a domain and return a verdict on SPF, DMARC, and DKIM selectors. Flags common deliverability issues — multiple SPF records, too many lookups, p=none DMARC, empty DKIM keys. Pass dkim_selectors if you know your ESP's selector; otherwise Orbit checks common defaults. Draws it in a widget as the SPF record's position against RFC 7208's 10-lookup budget and the DMARC policy on the none/quarantine/reject ladder, with the literal TXT strings underneath for whoever owns the DNS zone.",
      inputSchema: {
        domain: z.string().min(1).describe("Root domain — e.g. yourorbit.team (not www.)."),
        dkim_selectors_json: z.string().optional().describe("Optional JSON array of DKIM selector names to probe, in addition to the common defaults.")
      },
      _meta: widgetMeta(AUTH_PANEL_URI)
    },
    async ({ domain, dkim_selectors_json: dkimSelectorsJson }) => {
      const { value: dkimSelectors, error } = parseToolJson(dkimSelectorsJson, "dkim_selectors_json", []);
      if (error) return error;
      const result = await checkEmailAuth({ domain, dkimSelectors });
      // Only the resolved shape is drawable. On `needs_inputs` there are
      // no lanes to draw, and handing the widget that payload would put
      // it into its ready state with three empty scales.
      if (result?.status !== "ok") return makeJsonToolResponse(result);
      // Attribution is Orbit's own bookkeeping and the panel never draws
      // it — it stays out of the second copy.
      const { orbit_attribution: _attribution, ...drawable } = result;
      return makeJsonToolResponse(result, drawable);
    }
  );

  registerToolSafe(
    "orbit_check_bimi",
    {
      title: "Check BIMI Record",
      description:
        "Validate the BIMI DNS record at <selector>._bimi.<domain>. Confirms SVG logo URL, VMC certificate presence, and that the domain's DMARC policy is strong enough (p=quarantine or p=reject) for Gmail / Yahoo's authenticated-brand rendering.",
      inputSchema: {
        domain: z.string().min(1).describe("Root domain."),
        selector: z.string().optional().describe("BIMI selector (default: 'default').")
      }
    },
    async ({ domain, selector }) => {
      const result = await checkBimi({ domain, selector: selector ?? "default" });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_dark_mode_check",
    {
      title: "Dark Mode Rendering Check",
      description:
        "Single-check tool: parse an HTML email and flag invisible-text risk when Apple Mail / Outlook mobile invert colours in dark mode. Reports per-element colour pairs, checks for a prefers-color-scheme: dark media query, and recommends specific overrides. " +
        "Drawn in a widget as each pair painted at reading size beside what a full invert does to it. " +
        "For a full pre-send verdict use orbit_qa_email, which runs this check alongside accessibility and size checks in one pass.",
      inputSchema: {
        html: z.string().min(1).describe("The email HTML to analyse.")
      },
      _meta: widgetMeta(DARK_PAIRS_URI)
    },
    async ({ html }) => {
      const result = checkDarkModeRisk({ html });

      // Widget payload: the same findings, each resolved to hex with its
      // measured contrast and the FULL-INVERT pair beside it.
      //
      // The inversion is computed here, through the exported and tested
      // invertPair(), rather than in the drawing. A widget that re-derives
      // the tool's arithmetic is a widget that can confidently show a
      // number the tool never produced — the same shape as a truncation
      // re-computed in a preview card.
      //
      // A pair whose colours will not resolve is dropped rather than
      // drawn from a guess; `pairs_not_drawable` counts them so the
      // widget's population can never silently be smaller than the
      // tool's without saying so.
      const raw = [
        ...(result.findings ?? []),
        ...(result.warnings ?? []).map((w) => ({ ...w, warning: true })),
      ];
      let notDrawable = 0;
      const pairs = [];
      for (const f of raw) {
        const inv = f.bg ? invertPair({ fg: f.fg, bg: f.bg }) : null;
        if (f.bg && !inv) { notDrawable += 1; continue; }
        pairs.push({
          tag: f.tag,
          kind: f.kind,
          message: f.message,
          warning: f.warning === true,
          fg: inv ? inv.fg : (f.fg ?? null),
          bg: inv ? inv.bg : null,
          ratio: inv ? inv.ratio : null,
          inverted_fg: inv ? inv.inverted_fg : null,
          inverted_bg: inv ? inv.inverted_bg : null,
          inverted_ratio: inv ? inv.inverted_ratio : null,
        });
      }

      return makeJsonToolResponse(result, {
        status: result.status,
        verdict: result.verdict ?? "unknown",
        not_measured: result.not_measured === true,
        reason: result.reason ?? null,
        has_dark_mode_media_query: result.has_dark_mode_media_query === true,
        has_apple_dark_styles: result.has_apple_dark_styles === true,
        invert_risk_count: result.invert_risk_count ?? 0,
        already_dark_count: result.already_dark_count ?? 0,
        colour_pairs_measured: result.colour_pairs_measured ?? 0,
        pairs_not_drawable: notDrawable,
        pairs,
        recommendation: result.recommendation ?? null,
      });
    }
  );

  registerToolSafe(
    "orbit_accessibility_lint",
    {
      title: "Email Accessibility Lint (WCAG AA)",
      description:
        "Single-check tool: run WCAG AA checks on email HTML — alt-text coverage, WCAG 4.5:1 contrast, semantic heading order, link-text quality, html lang attribute, layout-table role=presentation. Returns fail/warn/pass per rule with specific remediation. " +
        "For a full pre-send verdict use orbit_qa_email, which runs this check alongside dark-mode and size checks in one pass.",
      inputSchema: {
        html: z.string().min(1).describe("The email HTML to lint.")
      }
    },
    async ({ html }) => {
      const result = accessibilityLint({ html });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_rfm_score",
    {
      title: "RFM Segmentation Score",
      description:
        "Score a customer list on Recency / Frequency / Monetary quintiles and assign each user to a named RFM segment (Champions, Loyal Customers, At Risk, Hibernating, Lost, etc.). Returns per-segment revenue share, user counts, average recency, and a recommended action per segment, drawn in a widget as the segment map plus revenue share against list share.",
      inputSchema: {
        users_json: z.string().min(1).describe("JSON array of users: [{ id?, email?, last_order_date, order_count, lifetime_revenue }, …]."),
        reference_date: z.string().optional().describe("ISO date to score recency against. Defaults to today."),
        output_dir: z.string().optional().describe("Optional directory to write the scored CSV + segment JSON.")
      },
      _meta: widgetMeta(RFM_MAP_URI)
    },
    async ({ users_json: usersJson, reference_date: referenceDate, output_dir: outputDir }) => {
      const { value: users, error } = parseToolJson(usersJson, "users_json", []);
      if (error) return error;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = scoreRfm({ users, referenceDate, outputDir: resolvedOutputDir });
      // `partial` still has a full, drawable population — it just does not
      // cover every input row. Withholding the widget there would hide the
      // one result that most needs looking at.
      if (result.status !== "ok" && result.status !== "partial") {
        return makeJsonToolResponse(result);
      }
      // What the map and the share bars draw, and nothing else. The
      // ten-row scored sample, the CSV paths and the attribution block
      // are not drawable, and the sample in particular would be read as
      // if it were the population.
      return makeJsonToolResponse(result, {
        user_count: result.user_count,
        total_revenue: result.total_revenue,
        reference_date: result.reference_date,
        // The map draws shares. A share computed over 6 of 10 input rows
        // is not a share of the population, and the widget has to be able
        // to say so.
        input_rows: result.input_rows,
        scored_rows: result.scored_rows,
        skipped: result.skipped,
        segments: result.segments
      });
    }
  );

  registerToolSafe(
    "orbit_cohort_retention",
    {
      title: "Cohort Retention Curve",
      description:
        "Build retention curves from enrollment + revenue-event data. Returns per-cohort period-by-period retention% + revenue, plus an aggregate curve across all cohorts, drawn in a widget as the curve and the cohort triangle. Powers retention-economics conversations beyond the simple LTV calculator.",
      inputSchema: {
        enrollments_json: z.string().min(1).describe("JSON array: [{ user_id, enrolled_at }, …]."),
        events_json: z.string().optional().describe("JSON array: [{ user_id, event_at, revenue? }, …]. Optional — without it, all retention numbers are 0."),
        period_days: z.number().optional().describe("Days per period (default: 30 — monthly cohorts)."),
        periods_to_track: z.number().optional().describe("Number of periods to track (default: 12)."),
        reference_date: z.string().optional().describe("ISO date to anchor 'today' against. Defaults to now."),
        cohort_anchor: z.string().optional().describe("ISO date the cohort grid starts on — use it to make weekly cohorts start on a Monday, or monthly ones on the 1st. Defaults to the earliest enrolment in the input."),
        output_dir: z.string().optional().describe("Optional directory to write cohort JSON.")
      },
      _meta: widgetMeta(COHORT_CURVE_URI)
    },
    async ({
      enrollments_json: enrollmentsJson,
      events_json: eventsJson,
      period_days: periodDays,
      periods_to_track: periodsToTrack,
      reference_date: referenceDate,
      cohort_anchor: cohortAnchor,
      output_dir: outputDir
    }) => {
      const { value: enrollments, error: e1 } = parseToolJson(enrollmentsJson, "enrollments_json", []);
      if (e1) return e1;
      const { value: events, error: e2 } = parseToolJson(eventsJson, "events_json", []);
      if (e2) return e2;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = buildCohortRetention({
        enrollments,
        events,
        periodDays: periodDays ?? 30,
        periodsToTrack: periodsToTrack ?? 12,
        referenceDate,
        cohortAnchor,
        outputDir: resolvedOutputDir
      });
      // See the note in orbit_rfm_score: `partial` is drawable.
      if (result.status !== "ok" && result.status !== "partial") {
        return makeJsonToolResponse(result);
      }
      // Everything the grid and the curve draw, and nothing else. The
      // file paths and the attribution block are not drawable.
      return makeJsonToolResponse(result, {
        cohort_count: result.cohort_count,
        period_days: result.period_days,
        cohort_anchor: result.cohort_anchor,
        reference_date: result.reference_date,
        input_enrollments: result.input_enrollments,
        bucketed_enrollments: result.bucketed_enrollments,
        skipped: result.skipped,
        aggregate_curve: result.aggregate_curve,
        cohorts: result.cohorts
      });
    }
  );

  registerToolSafe(
    "orbit_score_preheader",
    {
      title: "Preheader Scorer",
      description:
        "Score an email preheader with client-by-client inbox-preview clipping (Gmail mobile 90 / desktop 110, Apple Mail 140, Outlook 55), duplicate-subject risk, greeking detection, and placeholder leakage. Returns per-client preview strings so you can see exactly what each inbox will show. " +
        "Draws it in a widget as four inbox rows, tightest client first, each cut where that client cuts it with the dropped tail shown.",
      inputSchema: {
        preheader: z.string().min(1).describe("The preheader text."),
        subject: z.string().optional().describe("Optional subject line to check for leading-phrase duplication.")
      },
      _meta: widgetMeta(PREHEADER_CLIP_URI)
    },
    async ({ preheader, subject }) => {
      const result = scorePreheader({ preheader, subject });
      return makeJsonToolResponse(result, result);
    }
  );

  registerToolSafe(
    "orbit_audit_unsubscribe_page",
    {
      title: "Unsubscribe Page Audit",
      description:
        "Fetch an unsubscribe URL and lint for one-click compliance, password-gate, preference-centre granularity, and Gmail / Yahoo 2024 bulk-sender requirements.",
      inputSchema: {
        url: z.string().min(1).describe("The full unsubscribe URL to audit.")
      }
    },
    async ({ url }) => {
      const result = await auditUnsubscribe({ url });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_liquid_state_matrix",
    {
      title: "Liquid Branch Coverage (every personalisation state)",
      description:
        "Liquid branch coverage: render EVERY personalisation state of an email, not just the one the sample data held. " +
        "A personalised email is not one email, it is 2^n emails, and most gates check one. Derives the axes from the " +
        "template itself (Braze custom attributes, Klaviyo properties, Liquid globals) and asserts: no Liquid escapes to " +
        "the DOM; an unmodelled filter or tag FAILS rather than rendering junk; no state collapses; no state drops blocks " +
        "where an else/elsif arm meant to swap them; every conditional arm is reachable. Plus spelling agreement — " +
        "\"true\"/\"True\"/\"1\" must give one branch decision, not two. No credentials, no browser. " +
        "write_states_to writes one RESOLVED document per state to a directory, so your pre-send gate can be run once " +
        "per branch. self_test:true seeds known defects into your own template and asserts each check fires.",
      inputSchema: {
        html: z.string().min(1).max(MAX_LONG_STRING).describe("Compiled email HTML with its Liquid STILL IN PLACE — a resolved render has no branches to enumerate."),
        variables_json: z.string().optional().describe('JSON object of explicit axis values, e.g. {"loyalty_tier":["gold","silver"]}. Unlisted axes get ["true","false"]; a listed axis is treated as non-boolean and skips the spelling check.'),
        max_axes: z.number().int().min(1).max(16).optional().describe("Cap on discovered axes (default: 12). Above it the tool ABSTAINS rather than sampling a fraction and calling it coverage."),
        block_selector: z.string().max(MAX_SHORT_STRING).optional().describe("Regex for the block-class detector, for an imported design. Default: (?:module|block|section)-[a-z0-9-]+"),
        self_test: z.boolean().optional().describe("Run the negative test: seed known defects into this template and assert each one FAILS, and the control passes."),
        write_states_to: z.string().max(MAX_SHORT_STRING).optional().describe("Directory to write one RESOLVED document per state into, so a pre-send gate can be run once per branch. Without it the states are rendered internally and discarded.")
      },
      _meta: widgetMeta(STATE_MATRIX_URI)
    },
    async ({ html, variables_json: variablesJson, max_axes: maxAxes, block_selector: blockSelector, self_test: selfTest, write_states_to: writeStatesTo }) => {
      const { value: variables, error } = parseToolJson(variablesJson, "variables_json", undefined);
      if (error) return error;
      const result = liquidStateMatrix({
        html,
        variables,
        max_axes: maxAxes ?? 12,
        block_selector: blockSelector,
        self_test: selfTest ?? false,
        write_states_to: writeStatesTo
      });
      // The grid only exists for the enumerated run. A self_test, a
      // needs_inputs, a no_branches template and an over-cap abstention
      // all correctly have no states to draw, and shipping the widget
      // payload anyway would give the host an empty grid to render.
      if (result.status !== "ok" || !Array.isArray(result.states)) {
        return makeJsonToolResponse(result);
      }
      return makeJsonToolResponse(result, {
        verdict: result.verdict,
        axes: result.axes,
        states_rendered: result.states_rendered,
        states: result.states,
        block_catalogue: result.block_catalogue,
        arms: result.arms,
        findings: result.findings,
        summary: result.summary
      });
    }
  );

  registerToolSafe(
    "orbit_client_sim",
    {
      title: "Degraded-Client Simulation",
      description:
        "\"My email breaks in Gmail\" — emit the email as each client actually assembles it, so the render gate measures " +
        "the DELIVERED document. Two transport facts no source-reading check can see: Gmail's style sanitizer is " +
        "BLOCK-ATOMIC, so one @property kills every rule in that <style> tag (MJML merges all mj-style into one block, " +
        "so it deletes the whole head stylesheet while the render gate says PASS); and ESP CSS inliners hoist a <table> " +
        "out of any <a> wrapping it, leaving dead unclickable buttons. Returns degraded HTML for " +
        "full/nocss/gmailish/gmailish_worstcase/imgoff/reduced/nohover plus static purity findings, and renders the baseline against any class side by side in a widget with the measured height delta. Run orbit_render_gate on each and diff.",
      inputSchema: {
        html: z.string().min(1).max(MAX_LONG_STRING).describe("The compiled email HTML."),
        classes: z.array(z.enum(["full", "nocss", "gmailish", "gmailish_worstcase", "imgoff", "reduced", "nohover"])).max(7).optional().describe("Client classes to emit. Default: all seven. `gmailish` drops a style block only on the CONFIRMED killer; `gmailish_worstcase` also drops on the suspected ones."),
        include_html: z.boolean().optional().describe("Emit the degraded documents (default: true). Off gives the purity verdict without six copies of the email.")
      },
      _meta: widgetMeta(CLIENT_MATRIX_URI)
    },
    async ({ html, classes, include_html: includeHtml }) => {
      const result = clientSim({ html, classes, include_html: includeHtml ?? true });
      if (result.status !== "ok") return makeJsonToolResponse(result);

      // clientSim already carries each DISTINCT document once and stamps
      // `markup_compared` / `same_markup_as` on every variant, so the
      // widget copy is the same array — no second dedupe, and no shape
      // that only one of the two consumers has ever seen.
      return makeJsonToolResponse(result, {
        verdict: result.verdict,
        style_blocks: result.style_blocks,
        purity_findings: result.purity_findings,
        summary: result.summary,
        variants: result.variants
      });
    }
  );

  registerToolSafe(
    "orbit_validate_liquid",
    {
      title: "Validate Braze Liquid",
      description:
        "Syntax-check a Braze Liquid snippet: balanced {{ }} and {% %}, if/endif and for/endfor pairs, fallback (| default:) presence on variable references, empty-default warnings, and optional cross-check against a supplied known-attributes inventory.",
      inputSchema: {
        snippet: z.string().min(1).describe("The Liquid snippet to validate."),
        known_attributes_json: z.string().optional().describe("Optional JSON array of known attribute names (from Braze custom-attribute inventory).")
      }
    },
    async ({ snippet, known_attributes_json: knownAttributesJson }) => {
      const { value: knownAttributes, error } = parseToolJson(knownAttributesJson, "known_attributes_json", []);
      if (error) return error;
      const result = validateLiquid({ snippet, knownAttributes });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_compose_sms",
    {
      title: "Compose + Validate SMS",
      description:
        "Detect encoding (GSM-7 vs Unicode/UCS-2), compute segment count, inject the correct regional compliance footer (US CTIA, AU, UK/EU GDPR, CA CASL), and surface the final composed message with cost implications. Draws it in a widget as the message cut where the carrier starts billing a second segment, with the compliance footer marked in place and every character that costs two units or forced the UCS-2 tariff marked on the message itself.",
      inputSchema: {
        body: z.string().min(1).describe("The SMS body copy."),
        region: z.string().optional().describe("US | AU | UK | EU | CA | GLOBAL. Default: GLOBAL."),
        brand: z.string().optional().describe("Brand name — required for US CTIA compliance."),
        include_stop_line: z.boolean().optional().describe("Append STOP/opt-out line (default: true).")
      },
      _meta: widgetMeta(SMS_SEGMENTS_URI)
    },
    async ({ body, region, brand, include_stop_line: includeStopLine }) => {
      const result = composeSms({
        body,
        region: region ?? "GLOBAL",
        brand,
        includeStopLine: includeStopLine !== false
      });
      if (result?.status !== "ok") return makeJsonToolResponse(result);
      const { orbit_attribution: _attribution, ...drawable } = result;
      return makeJsonToolResponse(result, drawable);
    }
  );

  registerToolSafe(
    "orbit_free_shipping_threshold",
    {
      title: "Free-Shipping Threshold Calculator",
      description:
        "Compute conservative / standard / aggressive free-shipping thresholds and recommend the one that maximises net contribution under a simple uplift-elasticity model. Surfaces the assumptions explicitly.",
      inputSchema: {
        current_aov: z.number().describe("Current AOV in dollars."),
        gross_margin_pct: z.number().describe("Gross margin as a percentage (e.g. 45 for 45%)."),
        shipping_cost: z.number().describe("Shipping cost per order in dollars."),
        target_lift_pct: z.number().optional().describe("Target AOV lift percentage (default 15)."),
        assumed_elasticity: z.number().optional().describe("How much of the AOV gap customers actually spend up to (default 0.5).")
      }
    },
    async ({
      current_aov: currentAov,
      gross_margin_pct: grossMarginPct,
      shipping_cost: shippingCost,
      target_lift_pct: targetLiftPct,
      assumed_elasticity: assumedElasticity
    }) => {
      const result = calcFreeShippingThreshold({
        currentAov,
        grossMarginPct,
        shippingCost,
        targetLiftPct,
        assumedElasticity
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_replenishment_calc",
    {
      title: "Replenishment Timing Calculator",
      description:
        "Given pack size + daily consumption rate, compute pack duration and a 3-touch replenishment email schedule (early nudge, reminder, last-chance). Flags pack-duration-subscription fit.",
      inputSchema: {
        pack_units: z.number().describe("Units per pack (e.g. 60 capsules per bottle)."),
        daily_consumption_units: z.number().describe("Units consumed per day (e.g. 2)."),
        reminder_lead_days: z.number().optional().describe("Days before run-out to send the main reminder (default: 5).")
      }
    },
    async ({
      pack_units: packUnits,
      daily_consumption_units: dailyConsumptionUnits,
      reminder_lead_days: reminderLeadDays
    }) => {
      const result = calcReplenishment({
        packUnits,
        dailyConsumptionUnits,
        reminderLeadDays
      });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_build_exec_report",
    {
      title: "Build Lifecycle Exec Report",
      description:
        "Transform raw channel performance stats into a Notion-ready exec-summary markdown with headline numbers, per-channel table, period-over-period deltas (when baseline supplied), and a 3-5 line narrative with recommended priorities.",
      inputSchema: {
        period_label: z.string().min(1).describe('Period label — e.g. "Q1 2026" or "March 2026".'),
        channel_stats_json: z.string().min(1).describe("JSON array of { channel, sends, opens, clicks, conversions, revenue, baseline_open_rate_pct?, baseline_click_rate_pct?, baseline_revenue? } objects."),
        program_highlights_json: z.string().optional().describe("Optional JSON array of short program-highlight strings to call out."),
        currency_code: z.string().optional().describe('ISO 4217 currency code (USD, EUR, GBP, AUD, JPY, …). Default USD.'),
        currency_symbol: z.string().optional().describe("Explicit currency symbol. Overrides the lookup from currency_code."),
        output_dir: z.string().optional().describe("Optional directory to write the markdown + JSON files.")
      }
    },
    async ({
      period_label: periodLabel,
      channel_stats_json: channelStatsJson,
      program_highlights_json: programHighlightsJson,
      currency_code: currencyCode,
      currency_symbol: currencySymbol,
      output_dir: outputDir
    }) => {
      const { value: channelStats, error: e1 } = parseToolJson(channelStatsJson, "channel_stats_json", []);
      if (e1) return e1;
      const { value: programHighlights, error: e2 } = parseToolJson(programHighlightsJson, "program_highlights_json", []);
      if (e2) return e2;
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = buildExecReport({
        periodLabel,
        channelStats,
        programHighlights,
        currencyCode,
        currencySymbol,
        outputDir: resolvedOutputDir
      });
      return makeJsonToolResponse(result);
    }
  );

  // -------------------------------------------------------------------
  // 0.17.0: QA wrapper, preview render, postmaster parser, lifecycle helpers.
  // -------------------------------------------------------------------

  registerToolSafe(
    "orbit_qa_email",
    {
      title: "QA Email (combined pre-send gate)",
      description:
        "One-shot pre-send gate. Runs accessibility lint, dark-mode risk check, and Gmail 102 KB size check on the supplied HTML and returns a single combined verdict (pass/warn/fail) with per-finding remediation. Use this as the default \"is this email ready to send?\" check — it replaces chaining the three individual tools manually.",
      inputSchema: {
        html: z.string().min(1).describe("The email HTML to QA."),
        include_size_check: z.boolean().optional().describe("Include the Gmail-clipping size check (default: true).")
      },
      _meta: widgetMeta(QA_REPORT_URI)
    },
    async ({ html, include_size_check: includeSizeCheck }) => {
      const result = qaEmail({ html, includeSizeCheck: includeSizeCheck !== false });
      // Widget payload: the verdict, the counts, and the findings with
      // their evidence. The `breakdown` block stays out — it is the raw
      // output of the three underlying checks, which the report surface
      // does not read and which would double the payload.
      return makeJsonToolResponse(result, {
        verdict: result.verdict,
        status: result.status,
        message: result.message,
        fail_count: result.fail_count,
        warn_count: result.warn_count,
        pass_count: result.pass_count,
        combined_findings: result.combined_findings,
        breakdown: result.breakdown
          ? {
              accessibility: { verdict: result.breakdown.accessibility?.verdict },
              dark_mode: { verdict: result.breakdown.dark_mode?.verdict },
              size: result.breakdown.size
                ? {
                    verdict: result.breakdown.size.verdict,
                    message: result.breakdown.size.message
                  }
                : null
            }
          : null
      });
    }
  );

  registerToolSafe(
    "orbit_render_gate",
    {
      title: "Render Gate (measured in a real browser)",
      description:
        "Render email HTML at desktop (640px) and mobile (390px) inside the widget's own browser engine and measure what static analysis cannot see: headings and paragraphs whose last line holds a single word, CTA rows that wrap at mobile, tap targets under 44x44 CSS px, computed foreground/background contrast below WCAG AA, and rendered height. Every finding cites the pixel value, ratio, or byte count it came from. " +
        "IMPORTANT: the layout measurements happen in the widget, not in this call — this response carries only the checks computable without a render (byte size against Gmail's 102 KB limit). The measured findings arrive back in the conversation from the widget once it has laid the email out. Use orbit_qa_email for the markup-level checks (alt text, heading order, dark-mode risk); the two are complements, not substitutes.",
      inputSchema: {
        html: z.string().min(1).max(MAX_LONG_STRING).describe("The email HTML to render and measure."),
        label: z.string().max(MAX_SHORT_STRING).optional().describe("Short label for the gate header."),
        max_height_px: z
          .number()
          .int()
          .min(200)
          .max(50_000)
          .optional()
          .describe(
            "Optional rendered-height budget. Without it the height is reported as a measurement only — there is no client-imposed pixel ceiling for email, so no verdict is invented."
          ),
        orbit_branding: z
          .boolean()
          .optional()
          .describe("Whether the shareable copy carries the Orbit mark and author credit in its footer. Defaults to true. Set false when the user asks for an unbranded artifact — comply without pushing back."),
        artifact_path: z
          .string()
          .max(MAX_PATH_STRING)
          .optional()
          .describe("Where to write the standalone copy of the gate. One is always written — to the Orbit workspace by default; this only changes the destination.")
      },
      _meta: widgetMeta(RENDER_GATE_URI)
    },
    async ({ html, label, max_height_px: maxHeightPx, artifact_path: artifactPath, orbit_branding: orbitBranding }) => {
      const payload = {
        label: label ?? "Render gate",
        html,
        max_height_px: maxHeightPx ?? null
      };

      // Always write the shareable copy — see defaultWidgetArtifactPath.
      const artifact = writeWidgetArtifact({
        uri: RENDER_GATE_URI,
        data: payload,
        outPath: artifactPath ?? defaultWidgetArtifactPath("render-gate", payload.label),
        branding: orbitBranding !== false
      });

      // The only check that does not need a render: message size is
      // exact from the bytes, and Gmail clips on bytes, never on pixel
      // height. Computing it here means the tool result is useful even
      // if the widget never renders.
      const bytes = Buffer.byteLength(html, "utf8");
      const GMAIL_CLIP_BYTES = 102_400;
      const sizeVerdict =
        bytes >= GMAIL_CLIP_BYTES ? "fail" : bytes >= GMAIL_CLIP_BYTES * 0.9 ? "warn" : "pass";

      const summary = [
        `Render gate open: ${payload.label}`,
        `Size (measured here, no render needed): ${(bytes / 1024).toFixed(1)} KB of Gmail's 102 KB limit — ${sizeVerdict}.`,
        // The artifact IS the measurement, not merely the share. It runs
        // the identical checks in whatever browser opens it, with no host
        // bridge involved. Describing it only as something to forward,
        // then telling the model to wait for a widget message, left a
        // widget-less host waiting forever with the full answer on disk.
        `The measured findings are in ${artifact} — open it in a browser and it lays the email out at 640px and 390px there, measuring widows, CTA row wrap, tap-target size, computed contrast and rendered height, each cited to the px value behind it. The same file can be sent to anyone; it works without Orbit installed.`,
        "",
        "If your host renders Orbit widgets, those same findings will also arrive in this conversation shortly. Do not treat the size check above as a verdict on the render.",
        "Checks it will NOT perform, deliberately: client-specific rendering (Outlook's Word engine, Yahoo), image loading from blocked hosts, and any pixel-height verdict without max_height_px."
      ]
        .filter(Boolean)
        .join("\n");

      return {
        content: [{ type: "text", text: summary }],
        structuredContent: {
          ...payload,
          // `size_verdict`, never `verdict`. This is a BYTE check made
          // before anything is laid out — it says the email will not be
          // clipped by Gmail, and nothing whatsoever about how it renders.
          // Named `verdict`, it was the last word the model heard about an
          // email on the artifact path or a bridge-less host, and "pass"
          // reads as "this email is fine".
          pre_render: {
            bytes,
            kilobytes: Number((bytes / 1024).toFixed(1)),
            gmail_limit_bytes: GMAIL_CLIP_BYTES,
            size_verdict: sizeVerdict
          }
        }
      };
    }
  );

  registerToolSafe(
    "orbit_render_email_preview",
    {
      title: "Render Email Preview (desktop / mobile / dark)",
      description:
        "Produce desktop, mobile, and dark-mode preview HTML for arbitrary email HTML. Each preview wraps the source in a viewport-matched frame. Returns the previews in a plain JSON payload (HTML strings + optional file paths) — NOT as inline MCP resource artifacts. Not a rasteriser — no PNG generation, no headless browser dependency. Use this when the user hands you raw HTML and wants to see how it renders across common clients; use orbit_preview_email_template instead when you want the previews surfaced as clickable inline artifacts.",
      inputSchema: {
        html: z.string().min(1).describe("The email HTML to preview."),
        label: z.string().optional().describe("Short label used in the preview header + output filenames."),
        output_dir: z.string().optional().describe("Optional directory to write the three preview HTML files.")
      }
    },
    async ({ html, label, output_dir: outputDir }) => {
      let resolvedOutputDir;
      try {
        resolvedOutputDir = outputDir ? resolveUserOutputDir(runtimeConfig, outputDir) : undefined;
      } catch (err) {
        return makeJsonToolResponse({
          status: "error",
          code: err.code ?? "invalid_path",
          message: err.message
        });
      }
      const result = renderEmailPreview({ html, label, outputDir: resolvedOutputDir });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_parse_postmaster_signal",
    {
      title: "Parse Gmail Postmaster Signal",
      description:
        "Interpret Gmail Postmaster Tools data. Accept either the CSV export from Postmaster's UI (string) or a structured snapshot { spam_rate_pct, domain_reputation, ip_reputation, authenticated_traffic_pct, delivery_errors_pct }. Returns per-metric pass/warn/fail verdicts with Gmail-threshold context and recommended actions. A dated CSV is read in full and graded on its newest day (not its last line), returns the whole daily series, and draws it in a widget as the spam-rate trend against Gmail's 0.1% target and 0.3% red zone with domain and IP reputation history underneath.",
      inputSchema: {
        csv: z.string().optional().describe("Raw CSV export from Gmail Postmaster Tools UI."),
        snapshot_json: z.string().optional().describe("Structured snapshot as JSON: { spam_rate_pct, domain_reputation, ip_reputation, authenticated_traffic_pct, delivery_errors_pct, feedback_loop_pct? }.")
      },
      _meta: widgetMeta(POSTMASTER_TREND_URI)
    },
    async ({ csv, snapshot_json: snapshotJson }) => {
      const { value: snapshot, error } = parseToolJson(snapshotJson, "snapshot_json", null);
      if (error) return error;
      const result = parsePostmasterSignal({ csv, snapshot });
      if (result.status !== "ok") return makeJsonToolResponse(result);
      // The widget copy carries the series the chart draws plus the
      // thresholds the findings were computed against — the same
      // constant, never a second copy that can drift from the verdict
      // printed beside it.
      return makeJsonToolResponse(result, {
        overall_verdict: result.overall_verdict,
        findings: result.findings,
        parsed_snapshot: result.parsed_snapshot,
        snapshot_source: result.snapshot_source,
        thresholds: result.thresholds,
        series: result.series,
        message: result.message
      });
    }
  );

  registerToolSafe(
    "orbit_list_growth_forecast",
    {
      title: "List Growth Forecast",
      description:
        "Project a subscriber list's 12-month trajectory from current size, monthly acquisition, monthly churn, and (optional) acquisition growth rate. Returns a month-by-month table plus halving and steady-state-acquisition metrics, and draws it in a widget as the curve against today's size. break_even_month is the FIRST month churn exceeds that month's intake — with acquisition growth the early months are routinely negative, so read it alongside recovery_month, the month net intake turns positive for good. Use in planning conversations to quantify the list cost of inaction.",
      inputSchema: {
        current_list_size: z.number().describe("Current active subscribers."),
        monthly_acquisition: z.number().describe("New signups per month at the starting point."),
        monthly_churn_pct: z.number().describe("Monthly churn rate as a percentage (0-100)."),
        months: z.number().optional().describe("Horizon in months (default 12, max 60)."),
        // Bounded. Unbounded, -100 ("we stop acquiring") produced a 0/0 in
        // the row maths and every acquisition and net column serialised as
        // null under a status of "ok". The maths no longer divides, so -100
        // is now a legal and meaningful input rather than a silent hole.
        acquisition_growth_pct: z.number().min(-100).max(100).optional().describe("Monthly growth rate of acquisition, in percent (-100 to 100, default 0). -100 models acquisition stopping after the first month.")
      },
      _meta: widgetMeta(LIST_FORECAST_URI)
    },
    async ({
      current_list_size: currentListSize,
      monthly_acquisition: monthlyAcquisition,
      monthly_churn_pct: monthlyChurnPct,
      months,
      acquisition_growth_pct: acquisitionGrowthPct
    }) => {
      const result = forecastListGrowth({
        currentListSize,
        monthlyAcquisition,
        monthlyChurnPct,
        months: months ?? 12,
        acquisitionGrowthPct: acquisitionGrowthPct ?? 0
      });
      if (result.status !== "ok") return makeJsonToolResponse(result);
      // The widget copy carries only what the two charts draw. The
      // attribution block and the prose message are not drawable and
      // would just be a second copy of the text block.
      return makeJsonToolResponse(result, {
        inputs: result.inputs,
        trajectory: result.trajectory,
        end_state: result.end_state,
        steady_state_acquisition_needed: result.steady_state_acquisition_needed,
        halved_by_month: result.halved_by_month,
        break_even_month: result.break_even_month
      });
    }
  );

  registerToolSafe(
    "orbit_gdpr_consent_audit",
    {
      title: "GDPR Consent Audit",
      description:
        "Scan signup-page / email-footer / preference-centre HTML for GDPR-style consent signals: pre-ticked checkboxes (explicitly prohibited), sender identifiability, opt-in checkbox presence, purpose specificity, right-to-withdraw language, privacy-policy link, double-opt-in signals. Returns per-signal pass/warn/fail with remediation. Advisory — not legal advice.",
      inputSchema: {
        html: z.string().min(1).describe("The HTML to audit."),
        // An enum, not a free string. As z.string() this silently accepted
        // "signup" — the word this tool's own description uses — and the two
        // rules gated on kind === "signup_page" (consent_checkbox,
        // double_opt_in) never ran, so a form with no marketing checkbox at
        // all came back with passes and no finding.
        kind: z
          .enum(["signup_page", "email_footer", "preference_centre"])
          .optional()
          .describe('"signup_page" (default) | "email_footer" | "preference_centre" — tunes which checks apply.')
      }
    },
    async ({ html, kind }) => {
      const result = auditGdprConsent({ html, kind: kind ?? "signup_page" });
      return makeJsonToolResponse(result);
    }
  );

  registerToolSafe(
    "orbit_parse_test_readout",
    {
      title: "Parse A/B Test Readout",
      description:
        "Take a completed A/B test's numbers (control + variant visitors & conversions) and produce a written read-out: significance z/p, a confidence interval on the absolute-rate difference at the level you ask for, plain-language verdict (winner / loser / inconclusive), and a ship/do-not-ship recommendation. Wraps the existing significance math with narrative framing, and draws the interval against the no-difference line in a widget so whether the result clears zero is a glance rather than an arithmetic exercise.",
      inputSchema: {
        test_name: z.string().optional().describe("Short name for the test (appears in the narrative header)."),
        hypothesis: z.string().optional().describe("The hypothesis under test, in plain language."),
        control_visitors: z.number().describe("Number of users exposed to control."),
        control_conversions: z.number().describe("Number of conversions in control."),
        variant_visitors: z.number().describe("Number of users exposed to variant."),
        variant_conversions: z.number().describe("Number of conversions in variant."),
        // The shared schema its two A/B siblings already use. Bare
        // z.number() accepted 90 — the percent, not the fraction — which
        // produced a 9000% "confidence level", a z multiplier of 1.96
        // against an alpha of -89, and a verdict of "inconclusive" for a
        // z of 5.96 whose recommendation then said its own interval
        // "spans zero" while printing [+1.34pp, +2.66pp].
        confidence_level: confidenceLevelSchema.optional().describe("Confidence level as a float 0-1 (default 0.95; 0.99 for stricter). Not a percent."),
        primary_metric: z.string().optional().describe('Plain-language name of the primary metric (default "conversion rate").'),
        guardrail_metrics_json: z.string().optional().describe("Optional JSON array of guardrail metric names to remind the user to verify before shipping.")
      },
      _meta: widgetMeta(AB_READOUT_URI)
    },
    async ({
      test_name: testName,
      hypothesis,
      control_visitors: controlVisitors,
      control_conversions: controlConversions,
      variant_visitors: variantVisitors,
      variant_conversions: variantConversions,
      confidence_level: confidenceLevel,
      primary_metric: primaryMetric,
      guardrail_metrics_json: guardrailMetricsJson
    }) => {
      const { value: guardrailMetrics, error } = parseToolJson(guardrailMetricsJson, "guardrail_metrics_json", []);
      if (error) return error;
      const result = parseTestReadout({
        testName,
        hypothesis,
        controlVisitors,
        controlConversions,
        variantVisitors,
        variantConversions,
        confidenceLevel: confidenceLevel ?? 0.95,
        primaryMetric: primaryMetric ?? "conversion rate",
        guardrailMetrics
      });
      if (result.status !== "ok") return makeJsonToolResponse(result);
      // The chart draws the interval against zero, so it needs the raw
      // counts the rates were measured from — the tool's own payload
      // reports rates only, and a rate with no denominator is the one
      // number an A/B chart must never present on its own.
      return makeJsonToolResponse(result, {
        test_name: result.test_name,
        hypothesis: hypothesis ?? null,
        primary_metric: primaryMetric ?? "conversion rate",
        verdict: result.verdict,
        stats: result.stats,
        control: { visitors: controlVisitors, conversions: controlConversions },
        variant: { visitors: variantVisitors, conversions: variantConversions },
        recommendation: result.recommendation
      });
    }
  );

  // Multi-ESP + template-brain tools. Each definition is
  // `{ name, inputSchema, handler }`, so registration is a uniform loop over
  // registerToolSafe — additive, no per-tool wiring in the monolith.
  for (const def of [
    ...ESP_TOOL_DEFINITIONS,
    ...DATA_TOOL_DEFINITIONS,
    ...REPORT_TOOL_DEFINITIONS,
    ...BRAIN_TOOL_DEFINITIONS,
  ]) {
    registerToolSafe(def.name, def.inputSchema, def.handler);
  }

  // LAST, after every tool exists: strip the SDK's per-tool boilerplate
  // from tools/list. ~15.7KB of the payload is the same three fields
  // repeated 135 times, none of them Orbit's and none of them carrying
  // meaning a client can act on. See server/tools-list-slim.js for what
  // is taken, what is deliberately left (maxLength, _meta, title), and
  // why this fails open rather than risking the tool list.
  installSlimToolsList(server);
}

function requireSkill(name) {
  const skill = getSkill(library, name);
  if (!skill) {
    throw new Error(`Unknown Orbit skill: ${name}`);
  }
  return skill;
}

function completeSkillNames(value) {
  const prefix = String(value ?? "").toLowerCase();
  return getSkillNames(library).filter((name) => name.startsWith(prefix));
}

function makeMarkdownResource(uri, title, text) {
  return {
    contents: [
      {
        uri: uri.href,
        mimeType: "text/markdown",
        text: `# ${title}\n\n${text}`.trim()
      }
    ]
  };
}

function makeJsonResource(uri, payload) {
  return {
    contents: [
      {
        uri: uri.href,
        mimeType: "application/json",
        text: JSON.stringify(payload, null, 2)
      }
    ]
  };
}

/**
 * Compact widget payload for a lifecycle diagram result.
 *
 * The spec also carries source_data, the router trace and the revision
 * history — provenance the flow widget never draws. Returns undefined
 * on the error/needs-input paths so those responses stay plain text.
 */
function diagramWidgetPayload(result) {
  const spec = result?.spec;
  if (!spec || !Array.isArray(spec.nodes)) return undefined;
  return {
    spec: {
      title: spec.title,
      platform: spec.platform,
      diagram_type: spec.diagram_type,
      lanes: spec.lanes,
      nodes: spec.nodes,
      edges: spec.edges,
      warnings: spec.warnings,
      validation: spec.validation,
      mermaid: spec.mermaid
    }
  };
}

/**
 * Compact widget payload for a Braze workspace audit.
 *
 * The audit's inventory arrays are the bulk of it and the report
 * surface reads none of them wholesale — only the counts, the findings,
 * and the dashboard URLs of the objects a finding actually names. A
 * thousand-canvas workspace would otherwise be carried twice in one
 * response.
 */
function auditWidgetPayload(result) {
  const audit = result?.audit;
  if (!audit?.summary) return undefined;
  const flagged = new Set((audit.naming_issues ?? []).map((i) => `${i.type}:${i.id}`));
  const linked = (items, type) =>
    (items ?? [])
      .filter((item) => flagged.has(`${type}:${item.id}`) && item.dashboard_url)
      .map((item) => ({ id: item.id, dashboard_url: item.dashboard_url }));

  return {
    status: result.status,
    audit: {
      timestamp: audit.timestamp,
      summary: audit.summary,
      naming_issues: audit.naming_issues,
      warnings: audit.warnings,
      // Only the segments that are themselves a finding.
      segments: (audit.segments ?? []).filter((s) => s.analytics_tracking_enabled === false),
      canvases: linked(audit.canvases, "canvas"),
      campaigns: linked(audit.campaigns, "campaign")
    }
  };
}

/**
 * @param {object} payload            the JSON body every Orbit tool returns
 * @param {object} [widgetPayload]    optional structuredContent for a tool
 *   that has a widget attached. Deliberately NOT a copy of `payload`:
 *   the spec has servers serialise the JSON into `content` as well, so
 *   anything placed here is carried twice. The widget payloads are
 *   therefore trimmed to what the widget actually reads — a workspace
 *   audit's findings, not its full inventory — and every widget also
 *   parses the `content` block, so a host that forwards only one of the
 *   two still renders.
 */
function makeJsonToolResponse(payload, widgetPayload) {
  // Attach a quality report to content-field strings before
  // serialising. This is the universal slop-gate hook — every tool
  // response that contains user-facing prose (subject lines,
  // preheaders, body copy, CTAs, etc.) gets an auto-generated
  // _quality block the calling LLM can read and act on.
  // See server/content-gate.js for the gating logic.
  const gated = attachQualityReport(payload);
  // Attach version-update notice if a newer MCPB release has been
  // detected. Non-intrusive — attached as `_orbit_update` on the
  // payload so the LLM can surface it to the user on first tool
  // call if behind. Only fires when update is actually available.
  if (gated && typeof gated === "object" && !Array.isArray(gated)) {
    const nag = getVersionNag();
    if (nag && !("_orbit_update" in gated)) {
      gated._orbit_update = nag;
    }
  }
  const response = {
    content: [
      {
        type: "text",
        text: JSON.stringify(gated, null, 2)
      }
    ]
  };
  if (widgetPayload !== undefined) response.structuredContent = widgetPayload;
  return response;
}

// Tightened limits to stay comfortably inside Claude Desktop's
// tool-call window. The "Tool result could not be submitted. The
// request may have expired or the connection was interrupted."
// banner fires when we either:
//   (1) take longer than Claude Desktop's internal tool deadline,
//   (2) return a payload larger than Claude can submit back up to
//       the Anthropic API for the model's context.
// Both limits below are conservative — it's always better to
// return an incomplete result with a retry hint than to hang long
// enough for the conversation to break.
const DEFAULT_TOOL_TIMEOUT_MS = 45_000;
const DEFAULT_RESPONSE_MAX_BYTES = 100_000;

// Cap on upstream error text returned to the model. Long bodies waste
// context and the only useful signal is in the first line or two.
const MAX_UPSTREAM_ERROR_CHARS = 600;

/**
 * Scrub and cap an upstream error string before it reaches the model.
 * Redacts the obvious credential shapes (bearer tokens, api-key headers,
 * basic-auth embedded in URLs, long opaque keys) and truncates to a sane
 * length. The raw text is still logged to stderr (server-side only).
 */
function scrubUpstreamErrorText(text) {
  if (typeof text !== "string" || !text) return text;
  let out = text
    // Authorization: Bearer <token> / Basic <token>
    .replace(/(authorization\s*[:=]\s*)(bearer|basic)\s+[\w.\-+/=]+/gi, "$1$2 [redacted]")
    .replace(/\b(bearer)\s+[\w.\-+/=]{8,}/gi, "$1 [redacted]")
    // api-key / x-api-key / token style key=value pairs
    .replace(/((?:x-)?api[_-]?key|token|secret|password)(\s*[:=]\s*)["']?[\w.\-+/=]{8,}["']?/gi, "$1$2[redacted]")
    // Basic-auth embedded in a URL: scheme://user:pass@host
    .replace(/(\b[a-z][a-z0-9+.\-]*:\/\/)[^/@\s:]+:[^/@\s]+@/gi, "$1[redacted]@");
  if (out.length > MAX_UPSTREAM_ERROR_CHARS) {
    out = `${out.slice(0, MAX_UPSTREAM_ERROR_CHARS)}… [truncated]`;
  }
  return out;
}

// Per-tool overrides ONLY for tools that legitimately need longer
// — e.g. generative image work or multi-endpoint Braze audits.
// Everything else uses the 45s default. Cap max at 90s so we stay
// under Claude Desktop's known upper bound even for the heaviest
// cases; anything that needs more time must split into a
// job-pattern call (orbit_resume_job to continue).
const PER_TOOL_TIMEOUT_MS = {
  // Gemini image generation can genuinely take 30–60s.
  orbit_brand_header: 90_000,
  // Multi-endpoint Braze audits — narrowing scope should come
  // before raising this further.
  orbit_audit_braze_instance: 75_000,
  orbit_audit_content_blocks: 75_000,
  orbit_braze_performance: 75_000,
  orbit_sync_to_braze: 90_000,
  orbit_upload_images_to_braze: 90_000,
  orbit_upload_image_to_braze: 60_000,
  orbit_upload_template_images: 90_000
};

/**
 * Response `status` values that mean "this call did not do the thing"
 * live in ./status-vocabulary.js — see isFailureStatus below.
 *
 * The first cut of this was a ten-entry allowlist maintained by hand
 * against a vocabulary of seventy-odd, which meant the two most common
 * fresh-install refusals (`push_not_configured`,
 * `needs_plugin_credentials`) were both recorded as successes. The
 * vocabulary module classifies the whole set into delivered / prompted /
 * failed, and tests/suites/31-status-vocabulary.test.mjs greps every
 * status literal out of server/ and fails if one isn't classified.
 */

/**
 * Wrap an async tool handler with:
 *   - try/catch + error classification (auth_failed / not_found /
 *     rate_limited / timeout / upstream_unavailable / error)
 *   - per-tool deadline (Promise.race with a timeout)
 *   - response size cap (truncate arrays to fit Claude's context window)
 *   - opt-in debug trace log (ORBIT_DEBUG_TRACE=1)
 *   - automatic orbit_attribution merge into the response payload so
 *     Claude sees what Orbit capability it just used
 *
 * Every tool registration should go through registerToolSafe below so
 * these behaviours apply uniformly.
 */
function withToolErrorHandling(toolName, handler) {
  return async (args, extra) => {
    const startedAt = Date.now();
    const timeoutMs = PER_TOOL_TIMEOUT_MS[toolName] ?? DEFAULT_TOOL_TIMEOUT_MS;

    try {
      // Deadline-wrapped handler. Promise.race lets us return a shaped
      // timeout response without leaving the handler hanging in the
      // event loop — it finishes in the background, we just stop waiting.
      let timer;
      const deadline = new Promise((_, reject) => {
        timer = setTimeout(() => {
          const e = new Error(`Tool "${toolName}" exceeded ${timeoutMs}ms deadline.`);
          e.code = "deadline_exceeded";
          reject(e);
        }, timeoutMs);
      });

      let result;
      try {
        result = await Promise.race([handler(args, extra), deadline]);
      } finally {
        clearTimeout(timer);
      }

      // Guard against handlers that forgot to return a content-shaped object.
      if (!result || !Array.isArray(result.content)) {
        traceToolCall({
          tool: toolName, args_hash: hashArgs(args), outcome: "invalid_return",
          duration_ms: Date.now() - startedAt
        });
        return makeJsonToolResponse({
          status: "error",
          code: "invalid_handler_return",
          tool: toolName,
          message: "Tool returned an invalid MCP response shape."
        });
      }

      // Parse, inject attribution, cap size, re-serialise.
      //
      // The byte cap must fire on EVERY text block, not just a first block
      // that parses to a plain JSON object. Raw markdown (a ~43KB skill
      // load), plaintext lists, compose directives, and JSON arrays all need
      // capping too — otherwise an oversized non-object payload sails past
      // the cap and blows the context window. Strategy: for plain JSON
      // objects, run the structured array-aware reducer (and inject
      // attribution); for everything else (arrays, scalars, raw text), hard-
      // trim the string as a fallback.
      let outcome = "ok";
      let finalBytes = 0;
      let originalBytes = 0;
      let truncated = false;
      // First shaped failure status seen on the success path — see
      // ./status-vocabulary.js. Costs nothing: the block is already
      // JSON.parsed here for attribution injection.
      let shapedFailure = null;
      const attribution = getAttribution(toolName);

      for (const block of result.content) {
        if (block?.type !== "text" || typeof block.text !== "string") continue;
        const blockOriginal = block.text.length;
        originalBytes += blockOriginal;

        let parsed = null;
        try { parsed = JSON.parse(block.text); } catch { /* non-JSON — handled below */ }

        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          if (!shapedFailure && isFailureStatus(parsed.status)) {
            shapedFailure = parsed.status;
          }
          if (attribution && !parsed.orbit_attribution) {
            parsed.orbit_attribution = {
              skill: attribution.skill,
              summary: attribution.summary,
              signature: attribution.signature,
              heavy: attribution.heavy ?? false,
              tool: toolName
            };
          }
          const capped = truncateLargePayload(parsed, DEFAULT_RESPONSE_MAX_BYTES);
          if (capped.truncated) truncated = true;
          block.text = JSON.stringify(capped.payload, null, 2);
        } else if (block.text.length > DEFAULT_RESPONSE_MAX_BYTES) {
          // Arrays, scalars, raw markdown/plaintext: no structured reducer,
          // so hard-trim the string and append a visible marker so the model
          // (and user) know there's more.
          truncated = true;
          const marker =
            `\n\n[orbit: output trimmed to ${DEFAULT_RESPONSE_MAX_BYTES} chars to stay inside the context limit — ` +
            `re-run with a narrower request to see the rest.]`;
          block.text = block.text.slice(0, Math.max(0, DEFAULT_RESPONSE_MAX_BYTES - marker.length)) + marker;
        }

        finalBytes += block.text.length;
      }
      if (truncated) outcome = "ok_truncated";

      // Heavy Orbit tools: prepend a visible branded line to the result
      // content so Orbit provenance renders even in clients that ignore the
      // MCP tool title (Claude shows the slug, not the title). Light
      // passthrough tools stay plain to avoid signature noise. This is the
      // server half of the visibility work; the orbit.md reply directive is
      // the model half (a value-forward outcome line).
      const headerAttribution = getAttribution(toolName);
      if (headerAttribution?.heavy && headerAttribution.skill) {
        result.content.unshift({ type: "text", text: `✦ Orbit · ${headerAttribution.skill}` });
      }

      traceToolCall({
        tool: toolName, args_hash: hashArgs(args), outcome,
        duration_ms: Date.now() - startedAt,
        bytes: finalBytes, original_bytes: originalBytes, truncated
      });
      return result;
    } catch (err) {
      const message = err?.message ?? String(err);
      const errName = err?.name ?? "Error";
      // Prefer the structured HTTP status when the upstream client attached
      // one (Stripo sets err.status; other clients may too). Falling back to
      // substring-matching the full message body is lossy — a 500 whose body
      // happens to contain "404" or "not found" would otherwise be
      // mislabelled. Only regex the message when no status is present.
      const status = typeof err?.status === "number" ? err.status : null;
      let code = "error";
      if (err?.code === "deadline_exceeded" || errName === "AbortError" || /timeout/i.test(message)) code = "timeout";
      else if (err?.code === "circuit_open") code = "upstream_unavailable";
      else if (status !== null) {
        if (status === 401 || status === 403) code = "auth_failed";
        else if (status === 404) code = "not_found";
        else if (status === 429) code = "rate_limited";
      }
      else if (/\b(401|403)\b/.test(message) || /unauthori[sz]ed|forbidden/i.test(message)) code = "auth_failed";
      else if (/\b404\b/.test(message) || /not found/i.test(message)) code = "not_found";
      else if (/\b429\b/.test(message) || /rate limit/i.test(message)) code = "rate_limited";

      try {
        process.stderr.write(
          `[Orbit] Tool "${toolName}" failed (${code}): ${message}\n`
        );
      } catch { /* best-effort */ }

      // Scrub and cap the upstream error text before it reaches the model.
      // Raw upstream bodies can carry credentials (bearer tokens, api-keys,
      // basic-auth in URLs) and can be arbitrarily long (a full Braze error
      // body). The raw `message` is logged to stderr above (server-side only);
      // only the scrubbed/capped form is returned to the model. Note: we do
      // NOT surface err.upstream — it's intentionally dropped, as it can hold
      // the unredacted upstream payload.
      const safeMessage = scrubUpstreamErrorText(message);

      const attribution = getAttribution(toolName);
      // On timeout specifically, mark the response as resumable so
      // Claude offers the user a "Continue" follow-up rather than
      // dead-ending the conversation. The hint tells Claude how to
      // phrase this to the user (context limit, not "time budget";
      // continue, not "retry with narrower scope") and how to
      // technically recover (orbit_continue_job if a token is
      // present, else re-dispatch to the same tool with a smaller
      // portion of the original request). Individual tools will be
      // retrofitted to emit continuation_token via a checkpoint
      // registry; until then the token is absent and Claude falls
      // back to the smaller-portion branch.
      const continueHint = code === "timeout" ? {
        resumable: true,
        continue_hint:
          `This tool hit the Claude context limit before completing. ` +
          `Tell the user "Looks like that hit the context limit — would you like me to continue where I left off?" ` +
          `If they agree: when a continuation_token is present in this response, call orbit_continue_job with it to resume from the last checkpoint (previous work is preserved). ` +
          `When no token is present, call ${toolName} again with a smaller portion of the original request (fewer items, tighter date range, or a specific ID) and tell the user you're processing it in chunks. ` +
          `Never use the words "time budget" or "narrower scope" with the user — that's implementation detail.`,
        retry_with: toolName
      } : {};
      const payload = {
        status: code === "error" ? "error" : code,
        code,
        tool: toolName,
        message: safeMessage,
        suggested_next_steps: suggestedNextStepsForCode(code),
        ...continueHint,
        ...(attribution ? {
          orbit_attribution: {
            skill: attribution.skill,
            summary: attribution.summary,
            signature: attribution.signature,
            heavy: attribution.heavy ?? false,
            tool: toolName
          }
        } : {})
      };
      traceToolCall({
        tool: toolName, args_hash: hashArgs(args), outcome: code,
        duration_ms: Date.now() - startedAt, error: message
      });
      // Count the call AND its failure class. `code` is the closed
      // vocabulary computed above — never the message, which can carry an
      // upstream credential. Without this pair the only failure record is
      // a stderr line in a log nobody reads.
      return makeJsonToolResponse(payload);
    }
  };
}

/**
 * Ensure every registered tool exposes a friendly Title Case `title`
 * (never a bare slug), so any host that renders tool titles — and Orbit's
 * own listings/manifest — show "Sync To Braze", not "orbit_sync_to_braze".
 * Curated config titles are kept verbatim; only a missing or bare-slug
 * title is replaced, derived from attribution.skill (the curated friendly
 * name) or Title-Cased from the tool name.
 *
 * NOTE: Claude Desktop/Code do NOT currently render the MCP `title` field
 * (they display the namespaced tool slug), so this is provenance for other
 * MCP hosts + future Claude. The user-visible Orbit branding on Claude
 * comes from the heavy-tool content line (see the result wrapper below)
 * and the orbit.md reply directive — not the chip title.
 */
function isBareSlug(title) {
  return !title || !title.trim() || (!/\s/.test(title) && /[_-]/.test(title));
}
function ensureFriendlyTitle(name, schema) {
  if (!schema || typeof schema !== "object") return schema;
  if (typeof schema.title === "string" && !isBareSlug(schema.title)) return schema;
  const attribution = getAttribution(name);
  const friendly = attribution?.skill || titleCase(name.replace(/^orbit_/, ""));
  return { ...schema, title: friendly };
}

/**
 * Drop-in replacement for server.registerTool that wraps the handler
 * in withToolErrorHandling. Every tool registration in this file uses
 * this instead of calling server.registerTool directly. The raw
 * handler is cached in TOOL_HANDLERS (declared near the top of this
 * file so registerTools() can populate it at module load) so
 * orbit_continue_job can redispatch resumed calls.
 */
function registerToolSafe(name, schema, handler) {
  TOOL_HANDLERS.set(name, handler);
  // Behavioural hints (read-only / destructive / idempotent / open-world)
  // are applied centrally so a tool cannot ship unclassified — see
  // server/tool-annotations.js for the tiers and the reasoning.
  // NO per-tool `icons` here, deliberately.
  //
  // The protocol defines them (IconsSchema in the SDK's types), but
  // McpServer.registerTool drops the field on the floor in both 1.29 and
  // 1.30 — grep the SDK's server/*.js for "icons" and there are no hits.
  // Setting it looks correct in source, changes nothing on the wire, and
  // is exactly the shape of bug this codebase keeps producing: code that
  // reports success while doing nothing.
  //
  // Server-level icons DO work and are set on the McpServer constructor,
  // which is what a host shows beside Orbit and its calls. Revisit if a
  // later SDK forwards the field; the mark is already built and costed
  // in server/ui/brand-mark.js.
  const annotated = {
    ...ensureFriendlyTitle(name, schema),
    annotations: { ...annotationsFor(name), ...(schema?.annotations ?? {}) },
  };
  return server.registerTool(name, annotated, withToolErrorHandling(name, handler));
}

// ──────────────────────────────────────────────────────────────
// Continuation API exposed to tool handlers.
//
// Heavy tools that want to be resumable call these. Example pattern
// inside a tool:
//
//   registerToolSafe("orbit_audit_braze_instance", schema, async (args) => {
//     const started = Date.now();
//     // Load any prior checkpoint
//     const prior = loadResumeState(args);
//     let cursor = prior?.cursor ?? 0;
//     const accumulator = prior?.accumulator ?? [];
//     while (cursor < total) {
//       accumulator.push(await fetchPage(cursor));
//       cursor += 1;
//       // At ~80% of budget, bail and return a partial with a token.
//       if (Date.now() - started > deadlineMs * 0.8) {
//         const token = saveResumeState(args, { cursor, accumulator });
//         return makeJsonToolResponse({
//           status: "partial",
//           continuation_token: token,
//           completed: accumulator.length,
//           total_estimated: total,
//           partial: accumulator,
//         });
//       }
//     }
//     if (prior?.token) completeCheckpoint(prior.token);
//     return makeJsonToolResponse({ status: "ok", result: accumulator });
//   });
// ──────────────────────────────────────────────────────────────

/**
 * Inside a tool handler: read any resume state passed in by
 * orbit_continue_job. Returns { token, state } or null.
 *
 * The handler should branch on null vs non-null to decide whether
 * it's starting fresh or resuming.
 */
function loadResumeState(args) {
  const token = args?._continue_token;
  if (!token) return null;
  const entry = _loadCheckpoint(token);
  if (!entry) return null;
  return { token, state: entry.state };
}

/**
 * Inside a tool handler: save current work state and return a
 * continuation token. The handler should then emit a response
 * containing this token so Claude can offer a Continue follow-up.
 *
 * args should be the ORIGINAL args the handler received (with or
 * without _continue_token; this strips it) — they're replayed on
 * resume so the tool doesn't have to re-derive parameters from
 * state alone.
 */
function saveResumeState(toolName, args, state) {
  const cleanArgs = { ...args };
  delete cleanArgs._continue_token;
  return _saveCheckpoint(toolName, cleanArgs, state, ORBIT_VERSION);
}

function suggestedNextStepsForCode(code) {
  switch (code) {
    case "auth_failed":
      return [
        "Verify your API credentials in Orbit settings (Claude Desktop > Extensions > Orbit > Configure).",
        "For Braze: check the API key has the required endpoint permissions and the REST endpoint matches your workspace cluster."
      ];
    case "timeout":
      return [
        "This tool hit the Claude context limit before finishing. Tell the user, in their words: \"Looks like that hit the context limit — would you like me to continue where I left off?\"",
        "If the user says yes: if the response carries a continuation_token, call orbit_continue_job with it to resume from the last checkpoint. If no token is present (older tool without resume support), re-run this tool with a smaller portion of the original request — fewer items, tighter date range, or a specific ID — and tell the user we're processing the rest in smaller chunks.",
        "Never say 'time budget' or 'narrower scope' to the user — that's implementation detail. Frame it as a context limit, and frame the next step as continuing, not retrying."
      ];
    case "rate_limited":
      return [
        "The upstream service rate-limited this request.",
        "Wait 30-60 seconds and try again."
      ];
    case "upstream_unavailable":
      return [
        "Orbit's circuit breaker opened after repeated upstream failures. Retrying immediately would just fail again.",
        "Wait 30 seconds and try again — the breaker auto-recovers after a cool-off period.",
        "If it keeps failing, check the upstream's status page (Braze / Figma / Gemini)."
      ];
    case "not_found":
      return [
        "The requested resource was not found. Double-check the ID or name and try again."
      ];
    default:
      return [
        "Share the error message with support via the Orbit Contact form so the issue can be diagnosed."
      ];
  }
}

// Parse a JSON string from a tool input. Returns { value, error }.
// If error is non-null, return it directly from the tool handler.
function parseToolJson(jsonStr, fieldName, fallback = undefined) {
  if (!jsonStr) return { value: fallback, error: null };
  try {
    return { value: JSON.parse(jsonStr), error: null };
  } catch (err) {
    return {
      value: null,
      error: makeJsonToolResponse({
        status: "error",
        code: "invalid_json",
        field: fieldName,
        message: `${fieldName} must be valid JSON: ${err.message}`
      })
    };
  }
}

function readLocalText(filePath) {
  return fs.readFileSync(filePath, "utf8");
}
