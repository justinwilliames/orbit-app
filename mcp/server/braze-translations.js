/**
 * Translation coverage audit for Braze campaigns, Canvases, email templates
 * and Content Blocks.
 *
 * Braze multi-language messages wrap translatable copy in
 * {% translation id_N %} tags. The translation endpoints return the source
 * values for each id and one translation_map per locale. This module reads
 * both and answers three questions per object:
 *
 *  1. Which locales are present, and which expected locales are missing.
 *  2. Which translated entries are empty, or missing an id the source has.
 *  3. Which translated entries changed the Liquid structure of the source:
 *     a dropped {{ first_name }}, an extra output, or a broken {% if %} block.
 *     A translation is free to change words; it should not change logic.
 *
 * Read-only. Every call is a GET. A 401/403 becomes a "skipped" finding that
 * names the API permission the key needs, never a thrown error. Any message
 * that was not read (permission, error, time budget, unit cap) is listed in
 * not_read and makes the object and the overall result partial.
 *
 * Endpoints (confirmed against the Braze reference pages):
 *   GET /campaigns/translations(/source)        campaign_id, message_variation_id   campaigns.translations.get
 *   GET /canvas/translations(/source)           workflow_id, step_id, message_variation_id   canvas.translations.get
 *   GET /templates/email/translations           template_id   templates.translations.get
 *   GET /templates/email/translations/source    template_id   templates.email.info
 *   GET /content_blocks/translations(/source)   content_block_id   content_blocks.translations.get
 * Campaign and Canvas variation ids, when not supplied, are resolved through
 *   GET /campaigns/details (campaigns.details) and GET /canvas/details (canvas.details).
 */

import { z } from "zod";

import { brazeGet, validateBrazeSetup } from "./braze-api.js";
import { MAX_SHORT_ARRAY, MAX_SHORT_STRING } from "./input-limits.js";

/**
 * The most message units (one source + translations pair) one call will read.
 * A campaign or Canvas fans out into one unit per variation (and per step), so
 * this bounds the request count at roughly twice this number. At Braze's
 * paced GET rate, 60 units is about what fits inside the time budget; units
 * past the cap are listed in not_read rather than silently dropped.
 */
export const MAX_UNITS = 60;

// ---------------------------------------------------------------------------
// Liquid structure: pure functions, exported for tests
// ---------------------------------------------------------------------------

/** Tags that open a block, mapped to the tag that closes it. */
const BLOCK_TAGS = {
  if: "endif",
  unless: "endunless",
  case: "endcase",
  for: "endfor",
  capture: "endcapture",
  comment: "endcomment",
  raw: "endraw",
  tablerow: "endtablerow"
};
const CLOSERS = new Set(Object.values(BLOCK_TAGS));

const LIQUID_TOKEN_RE = /\{\{-?([\s\S]*?)-?\}\}|\{%-?([\s\S]*?)-?%\}/g;

/**
 * Lexer for the inside of one {{ }} or {% %}. Quoted strings are single
 * tokens, so a pipe or colon inside "a|b" is never read as syntax.
 */
const LEX_RE = /"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|(==|!=|<>|<=|>=|[|:,<>=()[\]])|([^\s"'|:,<>=()[\]]+)/g;

function lex(inner) {
  const out = [];
  const re = new RegExp(LEX_RE.source, "g");
  let m;
  while ((m = re.exec(inner)) !== null) {
    if (m[1] !== undefined) out.push({ str: true, v: m[1] });
    else if (m[2] !== undefined) out.push({ str: true, v: m[2] });
    else out.push({ str: false, v: m[3] ?? m[4] });
  }
  return out;
}

/** Placeholder for a string literal that is display text and may be translated. */
const TEXT = '"(text)"';

/** Filters whose string arguments are display text, not logic. */
const TEXT_FILTERS = new Set(["default"]);

/** Quoting style is not structure: 'gold' and "gold" render the same. */
const renderTok = (t) => (t.str ? `"${t.v}"` : t.v);
const joinToks = (toks) => toks.map(renderTok).join(" ").replace(/ ,/g, ",");

/**
 * Normalise an output to its expression plus each filter with its arguments.
 * Variable names, filter names and filter arguments are kept exactly. Only a
 * quoted string output directly ({{ "Hello" }}) or the text argument of
 * default: becomes a placeholder, because translating those is the job.
 */
function normaliseOutput(inner) {
  const parts = [[]];
  for (const t of lex(inner)) {
    if (!t.str && t.v === "|") parts.push([]);
    else parts[parts.length - 1].push(t);
  }
  const [expr, ...filters] = parts;
  const exprText = expr.length === 1 && expr[0].str ? TEXT : joinToks(expr);
  const filterText = filters
    .map(([nameTok, ...rest]) => {
      if (!nameTok) return "";
      const args = rest[0] && !rest[0].str && rest[0].v === ":" ? rest.slice(1) : rest;
      const textArgs = TEXT_FILTERS.has(nameTok.v);
      const a = joinToks(args.map((t) => (t.str && textArgs ? { str: false, v: TEXT } : t)));
      return a ? `${nameTok.v}: ${a}` : nameTok.v;
    })
    .filter(Boolean);
  return `{{ ${[exprText, ...filterText].join(" | ")} }}`;
}

function tagName(inner) {
  return (inner.trim().match(/^([A-Za-z_]+)/) || [null, ""])[1];
}

/** Normalise a tag to its name and every operand, quoted strings kept exactly. */
function normaliseTag(inner) {
  const toks = lex(inner);
  return `{% ${joinToks(toks)} %}`;
}

/**
 * Extract the Liquid structure of a string.
 *  - tokens: every normalised tag and output, in order.
 *  - tags: the {% %} tags only, in order (the control-flow skeleton).
 *  - segments: the outputs between consecutive tags; segments[i] sits after
 *    tags[i - 1] and before tags[i]. An output moved across an {% if %}
 *    boundary lands in a different segment.
 *  - problems: block-balance problems.
 * Anything inside {% raw %} or {% comment %} is not parsed as Liquid,
 * matching how Liquid itself treats it.
 */
export function liquidStructure(text) {
  const tokens = [];
  const tags = [];
  const segments = [[]];
  const problems = [];
  const stack = [];
  const src = typeof text === "string" ? text : "";
  const re = new RegExp(LIQUID_TOKEN_RE.source, "g");
  const pushTag = (tag) => {
    tokens.push(tag);
    tags.push(tag);
    segments.push([]);
  };
  let m;
  while ((m = re.exec(src)) !== null) {
    const inOpaque = stack.length && (stack[stack.length - 1] === "raw" || stack[stack.length - 1] === "comment");
    if (m[1] !== undefined) {
      if (!inOpaque) {
        const out = normaliseOutput(m[1]);
        tokens.push(out);
        segments[segments.length - 1].push(out);
      }
      continue;
    }
    const name = tagName(m[2]);
    if (inOpaque) {
      if (name === `end${stack[stack.length - 1]}`) {
        stack.pop();
        pushTag(normaliseTag(m[2]));
      }
      continue;
    }
    pushTag(normaliseTag(m[2]));
    if (Object.prototype.hasOwnProperty.call(BLOCK_TAGS, name)) {
      stack.push(name);
    } else if (CLOSERS.has(name)) {
      const expectedOpen = name.slice(3);
      if (stack.length && stack[stack.length - 1] === expectedOpen) {
        stack.pop();
      } else {
        problems.push(`{% ${name} %} has no matching {% ${expectedOpen} %}`);
      }
    }
  }
  for (const open of stack.reverse()) problems.push(`{% ${open} %} is never closed with {% end${open} %}`);
  // A stray {{ or {% with no closer is broken Liquid too.
  const unclosedOut = (src.replace(new RegExp(LIQUID_TOKEN_RE.source, "g"), "").match(/\{\{|\{%/g) || []).length;
  if (unclosedOut) problems.push(`${unclosedOut} Liquid delimiter${unclosedOut === 1 ? "" : "s"} opened but never closed`);
  return { tokens, tags, segments, problems };
}

/** Ordered diff (longest common subsequence): what a dropped, what b added. */
function sequenceDiff(a, b) {
  const n = a.length;
  const m = b.length;
  const dp = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
  for (let i = n - 1; i >= 0; i -= 1) {
    for (let j = m - 1; j >= 0; j -= 1) {
      dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
    }
  }
  const missing = [];
  const added = [];
  let i = 0;
  let j = 0;
  while (i < n && j < m) {
    if (a[i] === b[j]) { i += 1; j += 1; }
    else if (dp[i + 1][j] >= dp[i][j + 1]) missing.push(a[i++]);
    else added.push(b[j++]);
  }
  while (i < n) missing.push(a[i++]);
  while (j < m) added.push(b[j++]);
  return { missing, added };
}

/** Multiset difference: items of a not matched in b, and the reverse. */
function multisetDiff(a, b) {
  const left = [...b];
  const missing = [];
  for (const t of a) {
    const k = left.indexOf(t);
    if (k === -1) missing.push(t);
    else left.splice(k, 1);
  }
  return { missing, added: left };
}

function segmentContext(tags, i) {
  return i === 0 ? "before the first tag" : `after ${tags[i - 1]}`;
}

/**
 * Compare a translation's Liquid structure with the source's.
 *
 * Tags are compared as an ORDERED sequence, so control flow and nesting must
 * match exactly, operands and quoted condition values included. Outputs are
 * compared per segment between tags: a translation may reorder outputs
 * within a segment (word order differs by language) but may not drop, add,
 * or move one across a tag boundary such as into or out of an {% if %}.
 *
 * Returns null when they match, or the tokens it dropped, added and moved,
 * and any block-balance problems the translation introduced.
 */
export function compareLiquid(sourceText, translatedText) {
  const a = liquidStructure(sourceText);
  const b = liquidStructure(translatedText);
  const tagDiff = sequenceDiff(a.tags, b.tags);
  const missing = [...tagDiff.missing];
  const added = [...tagDiff.added];
  const moved = [];
  const outDiff = multisetDiff(a.segments.flat(), b.segments.flat());
  missing.push(...outDiff.missing);
  added.push(...outDiff.added);
  if (!tagDiff.missing.length && !tagDiff.added.length) {
    // Same skeleton: an output present overall but in a different segment moved.
    const out = [];
    const into = [];
    a.segments.forEach((seg, i) => {
      const d = multisetDiff(seg, b.segments[i]);
      for (const t of d.missing) out.push({ t, i });
      for (const t of d.added) into.push({ t, i });
    });
    const unmatchedMissing = [...outDiff.missing];
    for (const o of out) {
      const k = unmatchedMissing.indexOf(o.t);
      if (k !== -1) { unmatchedMissing.splice(k, 1); continue; }
      const dest = into.findIndex((x) => x.t === o.t && x.i !== o.i);
      if (dest === -1) continue;
      const [d] = into.splice(dest, 1);
      moved.push(`${o.t} moved from ${segmentContext(a.tags, o.i)} to ${segmentContext(b.tags, d.i)}`);
    }
  }
  const sourceProblems = new Set(a.problems);
  const introduced = b.problems.filter((p) => !sourceProblems.has(p));
  if (!missing.length && !added.length && !moved.length && !introduced.length) return null;
  return { missing_liquid: missing, added_liquid: added, moved_liquid: moved, broken_blocks: introduced };
}

/** Lower-case, underscores to hyphens: "en_GB", "en-gb" and "EN-GB" are one locale. */
export function normaliseLocale(s) {
  return String(s ?? "").trim().toLowerCase().replace(/_/g, "-");
}

function localeLabel(locale) {
  return locale?.name ?? locale?.locale_key ?? locale?.uuid ?? "unknown";
}

function localeKeys(locale) {
  return [locale?.name, locale?.locale_key, locale?.uuid].filter(Boolean).map(normaliseLocale);
}

/**
 * Audit one source map against its translations. Pure: the network layer
 * hands it the two response bodies.
 */
export function auditTranslationUnit({ sourceMap, translations, expectedLocales }) {
  const source = sourceMap && typeof sourceMap === "object" ? sourceMap : {};
  const sourceIds = Object.keys(source);
  const list = Array.isArray(translations) ? translations : [];
  const present = [];
  const presentKeys = new Set();
  const entries = [];

  for (const t of list) {
    const label = localeLabel(t?.locale);
    present.push(label);
    for (const k of localeKeys(t?.locale)) presentKeys.add(k);
    const map = t?.translation_map && typeof t.translation_map === "object" ? t.translation_map : {};
    const empty = [];
    const untranslated = [];
    const structural = [];
    for (const id of sourceIds) {
      if (!Object.prototype.hasOwnProperty.call(map, id)) {
        untranslated.push(id);
        continue;
      }
      const value = map[id];
      if (value == null || String(value).trim() === "") {
        if (String(source[id] ?? "").trim() !== "") empty.push(id);
        continue;
      }
      const diff = compareLiquid(source[id], String(value));
      if (diff) structural.push({ id, ...diff });
    }
    const unknownIds = Object.keys(map).filter((id) => !Object.prototype.hasOwnProperty.call(source, id));
    entries.push({
      locale: label,
      empty_ids: empty,
      untranslated_ids: untranslated,
      ...(unknownIds.length ? { ids_not_in_source: unknownIds } : {}),
      liquid_mismatches: structural
    });
  }

  const missing = (expectedLocales || []).filter((e) => !presentKeys.has(normaliseLocale(e)));
  return { source_ids: sourceIds.length, locales_present: present, locales_missing: missing, entries };
}

/** One verdict word plus a short sentence, from the unit audits of one object. */
export function verdictForObject({ units, skipped, notMultiLanguage }) {
  if (!units.length) {
    if (skipped) return { verdict: "skipped", summary: skipped };
    if (notMultiLanguage) return { verdict: "not_multi_language", summary: "Braze reports this message does not use multi-language translations." };
    return { verdict: "no_data", summary: "Braze returned no translatable messages for this object." };
  }
  // Checked first: with no source ids there is nothing to translate, so
  // "missing locale" or "not translated yet" would both be false.
  if (units.every((u) => !u.source_ids)) {
    return {
      verdict: "no_data",
      summary: "The translation source has no translation tags, so there is nothing to compare. Add {% translation %} tags in Braze first."
    };
  }
  const issues = { missing_locales: 0, empty: 0, untranslated: 0, liquid: 0 };
  for (const u of units) {
    if (u.locales_missing.length) issues.missing_locales += u.locales_missing.length;
    for (const e of u.entries) {
      issues.empty += e.empty_ids.length;
      issues.untranslated += e.untranslated_ids.length;
      issues.liquid += e.liquid_mismatches.length;
    }
  }
  const parts = [];
  if (issues.liquid) parts.push(`${issues.liquid} translated entr${issues.liquid === 1 ? "y changes" : "ies change"} the source Liquid`);
  if (issues.missing_locales) parts.push(`${issues.missing_locales} expected locale${issues.missing_locales === 1 ? " is" : "s are"} missing`);
  if (issues.empty) parts.push(`${issues.empty} translated entr${issues.empty === 1 ? "y is" : "ies are"} empty`);
  if (issues.untranslated) parts.push(`${issues.untranslated} source entr${issues.untranslated === 1 ? "y has" : "ies have"} no translation in some locale`);
  const anyPresent = units.some((u) => u.locales_present.length);
  if (!parts.length && !anyPresent) {
    return { verdict: "no_translations", summary: "The source has translation tags but no locale has been translated yet." };
  }
  if (!parts.length) return { verdict: "ok", summary: "Every present locale is complete and keeps the source Liquid intact." };
  const verdict = issues.liquid ? "fix_liquid" : issues.missing_locales || issues.empty ? "incomplete" : "partial";
  return { verdict, summary: parts.join("; ") + "." };
}

// ---------------------------------------------------------------------------
// Braze reads
// ---------------------------------------------------------------------------

/**
 * Time the audit may spend reading before it stops and returns what it has.
 * The tool wrapper abandons a handler at 45 s and returns nothing, so this
 * leaves headroom for one slow read plus building the report.
 */
export const DEFAULT_TIME_BUDGET_MS = 35_000;

async function safeGet(io, endpoint, params) {
  try {
    return { value: await io.get({ config: io.config, endpoint, params }), error: null, status: null };
  } catch (err) {
    const message = err?.message ?? String(err);
    const m = String(message).match(/Braze API (\d{3})/);
    return { value: null, error: message, status: m ? Number(m[1]) : null };
  }
}

const isAuth = (s) => s === 401 || s === 403;
const isNotMultiLanguage = (res) => res.status === 400 && /multi-language/i.test(res.error ?? "");

function skippedFor(permission) {
  return `skipped: needs API permission ${permission}`;
}

/** Read one source + translations pair and audit it. */
async function readUnit(io, { endpoint, params, sourceEndpoint, permission, sourcePermission }, expectedLocales) {
  const src = await safeGet(io, sourceEndpoint, params);
  if (isAuth(src.status)) return { skipped: skippedFor(sourcePermission ?? permission) };
  if (isNotMultiLanguage(src)) return { notMultiLanguage: true };
  if (src.error) return { error: src.error, status: src.status };
  const tr = await safeGet(io, endpoint, params);
  if (isAuth(tr.status)) return { skipped: skippedFor(permission) };
  if (isNotMultiLanguage(tr)) return { notMultiLanguage: true };
  if (tr.error) return { error: tr.error, status: tr.status };
  const sourceMap = src.value?.translations?.translation_map ?? {};
  const translations = Array.isArray(tr.value?.translations) ? tr.value.translations : [];
  return { audit: auditTranslationUnit({ sourceMap, translations, expectedLocales }), translations };
}

function variationIdsFromMessages(messages) {
  return messages && typeof messages === "object" && !Array.isArray(messages) ? Object.keys(messages) : [];
}

/**
 * Build the list of units for every requested object, resolving variation ids
 * where needed. An object whose details read would start after the time
 * budget is spent is marked notPlanned and read no further.
 */
async function planUnits(io, { campaigns, canvases, emailTemplateIds, contentBlockIds, draft }) {
  const objects = [];
  const draftParam = draft ? { post_launch_draft_version: true } : {};

  for (const c of campaigns) {
    const obj = { type: "campaign", id: c.campaign_id, units: [], skipped: null, error: null, notPlanned: false };
    let variations = c.message_variation_id ? [c.message_variation_id] : [];
    if (!variations.length) {
      if (!io.hasTime()) {
        obj.notPlanned = true;
      } else {
        const d = await io.timed(() => safeGet(io, "/campaigns/details", { campaign_id: c.campaign_id }));
        if (isAuth(d.status)) obj.skipped = `${skippedFor("campaigns.details")} (or pass message_variation_id)`;
        else if (d.error) obj.error = d.error;
        else {
          obj.name = d.value?.name ?? null;
          variations = variationIdsFromMessages(d.value?.messages);
        }
      }
    }
    for (const v of variations) {
      obj.units.push({
        label: { message_variation_id: v },
        endpoint: "/campaigns/translations",
        sourceEndpoint: "/campaigns/translations/source",
        params: { campaign_id: c.campaign_id, message_variation_id: v, ...draftParam },
        permission: "campaigns.translations.get"
      });
    }
    objects.push(obj);
  }

  for (const c of canvases) {
    const obj = { type: "canvas", id: c.canvas_id, units: [], skipped: null, error: null, notPlanned: false };
    let pairs = c.step_id && c.message_variation_id ? [{ step_id: c.step_id, message_variation_id: c.message_variation_id }] : [];
    if (!pairs.length) {
      if (!io.hasTime()) {
        obj.notPlanned = true;
      } else {
        const d = await io.timed(() => safeGet(io, "/canvas/details", { canvas_id: c.canvas_id }));
        if (isAuth(d.status)) obj.skipped = `${skippedFor("canvas.details")} (or pass step_id and message_variation_id)`;
        else if (d.error) obj.error = d.error;
        else {
          obj.name = d.value?.name ?? null;
          for (const step of Array.isArray(d.value?.steps) ? d.value.steps : []) {
            if (!step?.id || (c.step_id && step.id !== c.step_id)) continue;
            for (const v of variationIdsFromMessages(step.messages)) {
              if (c.message_variation_id && v !== c.message_variation_id) continue;
              pairs.push({ step_id: step.id, step_name: step.name ?? null, message_variation_id: v });
            }
          }
        }
      }
    }
    for (const p of pairs) {
      obj.units.push({
        label: p,
        endpoint: "/canvas/translations",
        sourceEndpoint: "/canvas/translations/source",
        params: { workflow_id: c.canvas_id, step_id: p.step_id, message_variation_id: p.message_variation_id, ...draftParam },
        permission: "canvas.translations.get"
      });
    }
    objects.push(obj);
  }

  for (const id of emailTemplateIds) {
    objects.push({
      type: "email_template", id, skipped: null, error: null, notPlanned: false,
      units: [{
        label: {},
        endpoint: "/templates/email/translations",
        sourceEndpoint: "/templates/email/translations/source",
        params: { template_id: id },
        permission: "templates.translations.get",
        sourcePermission: "templates.email.info"
      }]
    });
  }

  for (const id of contentBlockIds) {
    objects.push({
      type: "content_block", id, skipped: null, error: null, notPlanned: false,
      units: [{
        label: {},
        endpoint: "/content_blocks/translations",
        sourceEndpoint: "/content_blocks/translations/source",
        params: { content_block_id: id },
        permission: "content_blocks.translations.get"
      }]
    });
  }

  return objects;
}

// ---------------------------------------------------------------------------
// The tool
// ---------------------------------------------------------------------------

const NEEDS_INPUT_MESSAGE =
  "Name at least one object to audit: campaigns, canvases, email_template_ids or content_block_ids.";

const REASON_TEXT = {
  time_budget: "the time budget ran out",
  unit_cap: `the ${MAX_UNITS}-message cap was reached`,
  permission: "a permission is missing",
  error: "Braze returned an error"
};

function describeReasons(notRead) {
  const reasons = [...new Set(notRead.map((n) => n.reason))];
  return reasons.map((r) => REASON_TEXT[r] ?? r).join(", ");
}

/**
 * Audit translations on the named objects.
 *
 * timeBudgetMs, now and get are injectable for tests; callers leave them unset.
 */
export async function auditBrazeTranslations({
  config,
  campaigns = [],
  canvases = [],
  emailTemplateIds = [],
  contentBlockIds = [],
  expectedLocales = null,
  draft = false,
  timeBudgetMs = DEFAULT_TIME_BUDGET_MS,
  now = Date.now,
  get = brazeGet
}) {
  const total = campaigns.length + canvases.length + emailTemplateIds.length + contentBlockIds.length;
  if (!total) {
    return { status: "needs_inputs", message: NEEDS_INPUT_MESSAGE };
  }

  const setupError = validateBrazeSetup(config);
  if (setupError) return setupError;

  // Time budget. A read starts only if the slowest read so far would still
  // finish inside the budget, so the last one does not overrun it.
  const started = now();
  let slowest = 0;
  let stoppedForTime = false;
  const io = {
    config,
    get,
    hasTime() {
      const ok = now() - started + slowest < timeBudgetMs;
      if (!ok) stoppedForTime = true;
      return ok;
    },
    async timed(fn) {
      const t0 = now();
      try {
        return await fn();
      } finally {
        slowest = Math.max(slowest, now() - t0);
      }
    }
  };

  const objects = await planUnits(io, { campaigns, canvases, emailTemplateIds, contentBlockIds, draft });

  // First pass reads every unit; expected locales are applied afterwards so an
  // inferred set (the union of locales seen) can be used when none was given.
  let unitsRead = 0;
  let unitsCapped = 0;
  let unitsOutOfTime = 0;
  const raw = [];
  for (const obj of objects) {
    const results = [];
    const notRead = [];
    for (const unit of obj.units) {
      if (unitsRead >= MAX_UNITS) {
        unitsCapped += 1;
        notRead.push({ ...unit.label, reason: "unit_cap" });
        continue;
      }
      if (!io.hasTime()) {
        unitsOutOfTime += 1;
        notRead.push({ ...unit.label, reason: "time_budget" });
        continue;
      }
      unitsRead += 1;
      results.push({ unit, result: await io.timed(() => readUnit(io, unit, [])) });
    }
    raw.push({ obj, results, notRead });
  }

  const explicit = Array.isArray(expectedLocales) && expectedLocales.length > 0;
  const seen = new Map();
  for (const { results } of raw) {
    for (const { result } of results) {
      for (const t of result.translations ?? []) {
        const label = localeLabel(t?.locale);
        if (!seen.has(normaliseLocale(label))) seen.set(normaliseLocale(label), label);
      }
    }
  }
  const expected = explicit ? expectedLocales : [...seen.values()];

  const report = [];
  const allNotRead = [];
  const permissionsSkipped = new Set();
  const counts = { ok: 0, with_issues: 0, unverified: 0, skipped: 0, not_multi_language: 0, errored: 0 };

  for (const { obj, results, notRead } of raw) {
    const units = [];
    const unitErrors = [];
    const objNotRead = [];
    let skipped = obj.skipped;
    let notMultiLanguage = false;

    // Object-level reads that never produced a unit list.
    if (obj.notPlanned) objNotRead.push({ reason: "time_budget" });
    if (obj.skipped) objNotRead.push({ reason: "permission", detail: obj.skipped });
    if (obj.error) objNotRead.push({ reason: "error", error: obj.error });

    for (const { unit, result } of results) {
      if (result.skipped) {
        skipped = skipped ?? result.skipped;
        objNotRead.push({ ...unit.label, reason: "permission", detail: result.skipped });
        continue;
      }
      if (result.notMultiLanguage) {
        notMultiLanguage = true;
        continue;
      }
      if (result.error) {
        unitErrors.push({ ...unit.label, error: result.error, status: result.status });
        objNotRead.push({ ...unit.label, reason: "error", error: result.error, ...(result.status ? { status: result.status } : {}) });
        continue;
      }
      units.push({
        ...unit.label,
        ...result.audit,
        locales_missing: expected.filter((e) => !(result.translations ?? []).some((t) => localeKeys(t?.locale).includes(normaliseLocale(e))))
      });
    }
    objNotRead.push(...notRead);
    if (skipped) {
      const p = skipped.match(/permission (\S+)/);
      if (p) permissionsSkipped.add(p[1]);
    }

    let v;
    const outOfReach = objNotRead.filter((n) => n.reason === "time_budget" || n.reason === "unit_cap");
    if (!units.length && outOfReach.length && !skipped && !unitErrors.length && !obj.error) {
      v = { verdict: "unverified", summary: `Not read: ${describeReasons(outOfReach)} before this object was reached.` };
    } else if ((obj.error || unitErrors.length) && !units.length && !skipped && !notMultiLanguage) {
      v = {
        verdict: "error",
        summary: unitErrors.some((e) => e.status === 400)
          ? "Braze returned 400. This usually means the message does not use multi-language, or an ID is wrong."
          : "Braze could not return this object; see the error."
      };
    } else {
      v = verdictForObject({ units, skipped: units.length ? null : skipped, notMultiLanguage });
      if (units.length && objNotRead.length) {
        const n = objNotRead.length;
        const note = `${n} message${n === 1 ? " was" : "s were"} not read (${describeReasons(objNotRead)}), so this result is not complete.`;
        v = v.verdict === "ok"
          ? { verdict: "unverified", summary: `The ${units.length} message${units.length === 1 ? "" : "s"} read are clean, but ${note}` }
          : { verdict: v.verdict, summary: `${v.summary} ${note}` };
      }
    }
    if (v.verdict === "ok") counts.ok += 1;
    else if (v.verdict === "unverified") counts.unverified += 1;
    else if (v.verdict === "skipped") counts.skipped += 1;
    else if (v.verdict === "not_multi_language") counts.not_multi_language += 1;
    else if (v.verdict === "error") counts.errored += 1;
    else counts.with_issues += 1;

    for (const n of objNotRead) allNotRead.push({ type: obj.type, id: obj.id, ...n });

    report.push({
      type: obj.type,
      id: obj.id,
      ...(obj.name ? { name: obj.name } : {}),
      verdict: v.verdict,
      summary: v.summary,
      read_complete: objNotRead.length === 0,
      locales_present: [...new Set(units.flatMap((u) => u.locales_present))],
      locales_missing: [...new Set(units.flatMap((u) => u.locales_missing))],
      messages: units,
      ...(objNotRead.length ? { not_read: objNotRead } : {}),
      ...(skipped ? { skipped } : {}),
      ...(obj.error ? { error: obj.error } : {}),
      ...(unitErrors.length ? { message_errors: unitErrors } : {})
    });
  }

  const complete = allNotRead.length === 0;
  const status = !complete || counts.skipped || counts.errored ? "partial" : "ok";
  const objectsIncomplete = report.filter((o) => !o.read_complete).length;
  return {
    status,
    complete,
    ...(complete
      ? {}
      : {
        message:
          `Audit incomplete: ${allNotRead.length} item${allNotRead.length === 1 ? "" : "s"} across ${objectsIncomplete} ` +
          `object${objectsIncomplete === 1 ? "" : "s"} were not read (${describeReasons(allNotRead)}). ` +
          "See not_read. Re-run with only those objects to finish the audit."
      }),
    objects: report,
    ...(complete ? {} : { not_read: allNotRead }),
    totals: { objects: report.length, ...counts, not_read: allNotRead.length },
    basis: {
      expected_locales: expected,
      expected_locales_source: explicit ? "caller" : "inferred from the union of locales present across the audited objects",
      messages_read: unitsRead,
      message_cap: MAX_UNITS,
      ...(unitsCapped ? { messages_dropped_by_cap: unitsCapped } : {}),
      time_budget_ms: timeBudgetMs,
      ...(stoppedForTime ? { stopped_for_time: true, messages_not_read_for_time: unitsOutOfTime } : {}),
      version: draft ? "latest draft" : "latest live",
      ...(permissionsSkipped.size ? { permissions_needed: [...permissionsSkipped] } : {}),
      liquid_rule:
        "A translated entry is flagged when its Liquid tags differ from the source in order, name or operands (quoted condition values included), " +
        "when an output is dropped, added, changed or moved across a tag boundary, or when it opens a block it never closes. " +
        "Outputs may be reordered between the same two tags. Only display text may change: a quoted string output directly, or the text given to default:.",
      read_only: true
    }
  };
}

// ---------------------------------------------------------------------------
// Tool descriptor and registration
// ---------------------------------------------------------------------------

const idString = z.string().min(1).max(MAX_SHORT_STRING);

export const TOOL = {
  name: "orbit_audit_braze_translations",
  description:
    "Audit translation coverage on Braze campaigns, Canvases, email templates and Content Blocks. " +
    "For each object, reads the translation source and every locale's translations and reports the locales present, " +
    "expected locales that are missing, empty or untranslated entries, and translated entries whose Liquid differs from the source " +
    "(a dropped {{ first_name }}, an extra output, or a broken {% if %} block). Returns a verdict per object. " +
    "Read-only. Campaign and Canvas message variations are resolved from their details when not supplied.",
  inputSchema: {
    campaigns: z.array(z.object({
      campaign_id: idString,
      message_variation_id: idString.optional()
    })).max(MAX_SHORT_ARRAY).optional()
      .describe("Campaigns to audit. Omit message_variation_id to audit every variation."),
    canvases: z.array(z.object({
      canvas_id: idString,
      step_id: idString.optional(),
      message_variation_id: idString.optional()
    })).max(MAX_SHORT_ARRAY).optional()
      .describe("Canvases to audit. Omit step_id and message_variation_id to audit every message step."),
    email_template_ids: z.array(idString).max(MAX_SHORT_ARRAY).optional().describe("Email template IDs to audit."),
    content_block_ids: z.array(idString).max(MAX_SHORT_ARRAY).optional().describe("Content Block IDs to audit."),
    expected_locales: z.array(idString).max(MAX_SHORT_ARRAY).optional()
      .describe("Locales every object should have, such as es-MX or fr-fr. Omit to compare against the union of locales found."),
    use_draft_version: z.boolean().optional()
      .describe("Read the latest draft of campaigns and Canvases instead of the live version (default: false).")
  }
};

export async function handle(args = {}, ctx = {}) {
  return auditBrazeTranslations({
    config: ctx.config,
    campaigns: args.campaigns ?? [],
    canvases: args.canvases ?? [],
    emailTemplateIds: args.email_template_ids ?? [],
    contentBlockIds: args.content_block_ids ?? [],
    expectedLocales: args.expected_locales ?? null,
    draft: args.use_draft_version === true
  });
}

export function registerBrazeTranslationsTools({ registerToolSafe, makeResponse, config }) {
  registerToolSafe(
    TOOL.name,
    { title: "Braze Translation Audit", description: TOOL.description, inputSchema: TOOL.inputSchema },
    async (args) => makeResponse(await handle(args, { config }))
  );
}
