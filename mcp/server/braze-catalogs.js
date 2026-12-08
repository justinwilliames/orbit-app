/**
 * Catalog-aware Liquid validation for Braze.
 *
 * A Braze message that reads a catalog does it in two steps:
 *
 *   {% catalog_items games 1234 %}            -> assigns `items`
 *   {% catalog_selection_items games top %}   -> assigns `items`
 *   {{ items[0].title }}                      -> reads a field
 *
 * Neither step fails loudly in Braze. A misspelt catalog or field renders as
 * an empty string, so the first sign of the bug is a customer reading "Your
 * pick: ." This module reads the Liquid the way Braze renders it, then checks
 * every catalog name, selection and field it can resolve statically against
 * GET /catalogs.
 *
 * Rules that shape the output:
 *
 *  1. RAW AND COMMENTS ARE NOT CODE. {% raw %} and {% comment %} bodies (and
 *     inline {% # %} comments) are skipped, so an example tag inside them is
 *     never reported.
 *  2. A VARIABLE IS NOT AN ERROR. An id, catalog name or field key given as a
 *     Liquid variable cannot be checked without a user profile. It is listed
 *     as dynamic, never as unknown.
 *  3. ITEMS REBINDS, PER PATH. Each catalog tag reassigns `items`; `:save
 *     items` and a plain assign unbind it. A read can be bound to a SET of
 *     catalog tags: after an if / case / for closes, the set is the union of
 *     what every path left, including skipping the branch or running the loop
 *     zero times. Loop variables (`for x in items`) and assigned aliases
 *     (`assign x = items[0]`) carry the set. A field must exist in every
 *     catalog in it. {% liquid %} is expanded one statement per line.
 *  4. A REFUSED KEY IS A SKIPPED CHECK. A 401 or 403 from Braze becomes a
 *     skipped finding naming the API permission; the parse still runs.
 *  5. SELECTIONS ARE NOT LISTABLE. The Braze REST API has create and delete
 *     endpoints for selections and no list endpoint, so a selection name is
 *     reported as unverifiable unless the catalog listing happens to carry it.
 */

import { z } from "zod";

import { brazeGet, brazePaginateList, validateBrazeSetup } from "./braze-api.js";
import {
  MAX_LONG_STRING,
  MAX_SHORT_ARRAY,
  MAX_SHORT_STRING
} from "./input-limits.js";

/** Output bound per finding list, so a pathological template cannot balloon the response. */
export const MAX_FINDINGS_PER_LIST = 200;

const CATALOG_TAGS = new Set(["catalog_items", "catalog_selection_items"]);

/** Liquid's own properties on an array or hash; never treated as field names. */
const ARRAY_BUILTINS = new Set(["size", "first", "last"]);

const PERMISSIONS = {
  catalogs: "catalogs.get",
  template: "templates.email.info",
  contentBlock: "content_blocks.info"
};

/** The template fields Braze renders Liquid in. */
const TEMPLATE_FIELDS = ["subject", "preheader", "body", "plaintext_body"];

// ---------------------------------------------------------------------------
// Scanner: Liquid source -> tokens with offsets
// ---------------------------------------------------------------------------

/** Strip whitespace-control dashes and surrounding space from tag/output markup. */
function stripControl(inner) {
  let s = inner;
  if (s.startsWith("-")) s = s.slice(1);
  if (s.endsWith("-")) s = s.slice(0, -1);
  return s.trim();
}

function firstWord(markup) {
  const m = markup.match(/^([#A-Za-z_][\w]*)/);
  if (markup.startsWith("#")) return "#";
  return m ? m[1] : "";
}

/**
 * Find the close of a block tag (endraw / endcomment) from `from`, honouring
 * nesting for comment. Returns the index just past the closing tag, or -1.
 */
function findBlockEnd(src, from, openName, closeName, nests) {
  const re = new RegExp(`\\{%-?\\s*(${openName}|${closeName})\\s*-?%\\}`, "g");
  re.lastIndex = from;
  let depth = 1;
  let m;
  while ((m = re.exec(src))) {
    if (m[1] === closeName) depth -= 1;
    else if (nests) depth += 1;
    if (depth === 0) return m.index + m[0].length;
  }
  return -1;
}

/**
 * Tokenise Liquid into tags ({% %}) and outputs ({{ }}) in document order.
 *
 * A {{ }} inside a tag is part of the tag: Braze lets catalog tags take
 * `{{custom_attribute.${x}}}` as an argument, and splitting there would lose
 * the tag. Raw and comment bodies are skipped whole.
 */
export function scanLiquid(src) {
  const text = typeof src === "string" ? src : "";
  const tokens = [];
  const problems = [];
  let pos = 0;

  while (pos < text.length) {
    const tagAt = text.indexOf("{%", pos);
    const outAt = text.indexOf("{{", pos);
    if (tagAt === -1 && outAt === -1) break;

    const isTag = tagAt !== -1 && (outAt === -1 || tagAt < outAt);
    const start = isTag ? tagAt : outAt;
    const closer = isTag ? "%}" : "}}";
    const end = text.indexOf(closer, start + 2);
    if (end === -1) {
      problems.push({ type: "unclosed_tag", offset: start, message: `A ${isTag ? "{%" : "{{"} opened here is never closed.` });
      break;
    }
    const inner = text.slice(start + 2, end);
    const markupFull = stripControl(inner);
    const after = end + 2;

    if (!isTag) {
      tokens.push({ kind: "output", offset: start, end: after, markup: markupFull });
      pos = after;
      continue;
    }

    const name = firstWord(markupFull);
    if (name === "#") {
      pos = after;
      continue;
    }
    if (name === "raw" || name === "comment") {
      const close = findBlockEnd(text, after, name, `end${name}`, name === "comment");
      if (close === -1) {
        problems.push({ type: "unclosed_block", offset: start, message: `A {% ${name} %} opened here has no {% end${name} %}.` });
        break;
      }
      pos = close;
      continue;
    }

    tokens.push({
      kind: "tag",
      offset: start,
      end: after,
      name,
      markup: markupFull.slice(name.length).trim()
    });
    pos = after;
  }

  return { tokens, problems };
}

// ---------------------------------------------------------------------------
// Locations
// ---------------------------------------------------------------------------

function lineIndex(text) {
  const starts = [0];
  for (let i = 0; i < text.length; i += 1) if (text[i] === "\n") starts.push(i + 1);
  return starts;
}

function locate(starts, offset) {
  let lo = 0;
  let hi = starts.length - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (starts[mid] <= offset) lo = mid;
    else hi = mid - 1;
  }
  return { offset, line: lo + 1, column: offset - starts[lo] + 1 };
}

function snippetOf(text, token) {
  const s = text.slice(token.offset, token.end);
  return s.length > 160 ? `${s.slice(0, 157)}...` : s;
}

// ---------------------------------------------------------------------------
// Expression references
// ---------------------------------------------------------------------------

/**
 * Blank string literals so `"items.title"` is not read as a reference, while
 * keeping bracket keys (`items[0]["title"]`) intact. Offsets are preserved.
 */
function blankStrings(expr) {
  return expr.replace(/(\[\s*)?("[^"]*"|'[^']*')/g, (whole, bracket, str) =>
    bracket ? whole : " ".repeat(str.length)
  );
}

const SEGMENT_RE = /\s*\[\s*(?:"([^"]*)"|'([^']*)'|([^\]]*?))\s*\]|\.([A-Za-z_][\w-]*\??)/y;

/** Parse the accessor chain after a root identifier. */
function parseChain(expr, from) {
  const segs = [];
  let pos = from;
  for (;;) {
    SEGMENT_RE.lastIndex = pos;
    const m = SEGMENT_RE.exec(expr);
    if (!m) break;
    pos = SEGMENT_RE.lastIndex;
    if (m[4] !== undefined) segs.push({ kind: "key", name: m[4] });
    else if (m[1] !== undefined || m[2] !== undefined) segs.push({ kind: "key", name: m[1] ?? m[2], bracket: true });
    else {
      const raw = m[3].trim();
      if (/^-?\d+$/.test(raw)) segs.push({ kind: "index", value: raw });
      else segs.push({ kind: "dyn", expr: raw });
    }
  }
  return segs;
}

const ROOT_RE = /(?<![\w.$\]-])([A-Za-z_][\w-]*)/g;

/** Every reference to a tracked root within an expression. */
function findReferences(expr, roots) {
  const clean = blankStrings(expr);
  const refs = [];
  ROOT_RE.lastIndex = 0;
  let m;
  while ((m = ROOT_RE.exec(clean))) {
    const name = m[1];
    if (!roots.has(name)) continue;
    const segs = parseChain(clean, m.index + name.length);
    refs.push({ root: name, segs, at: m.index });
  }
  return refs;
}

// ---------------------------------------------------------------------------
// Usage extraction
// ---------------------------------------------------------------------------

/** Split catalog tag arguments, keeping `{{ ... }}` groups whole. */
function splitArgs(markup) {
  return (markup.match(/\{\{[\s\S]*?\}\}\}?|[^\s,]+/g) ?? []).map((a) => a.trim()).filter(Boolean);
}

const isDynamic = (arg) => /\{\{|\{%|\$\{/.test(arg);

// Binding sentinels. A name's binding is a SET of possibilities, because a
// catalog tag inside a branch or loop may or may not have run by the time a
// later line renders. A catalog binding is { catalog, tag_index }; these two
// stand for "not a catalog list here".
const UNSET = Object.freeze({ sentinel: "unset" }); // `items` before any tag in this source
const OTHER = Object.freeze({ sentinel: "other" }); // reassigned to something that is not a catalog read
const isCatalogBinding = (b) => !b.sentinel;

function cloneEnv(env) {
  const out = new Map();
  for (const [name, v] of env) out.set(name, { kind: v.kind, set: new Set(v.set) });
  return out;
}

/** Union of the environments every path could arrive with. */
function mergeEnvs(envs) {
  const out = new Map();
  const names = new Set(envs.flatMap((e) => [...e.keys()]));
  for (const name of names) {
    const set = new Set();
    let kind = null;
    for (const e of envs) {
      const v = e.get(name);
      if (!v) set.add(OTHER);
      else {
        kind ??= v.kind;
        for (const b of v.set) set.add(b);
      }
    }
    if (name !== "items" && ![...set].some(isCatalogBinding)) continue;
    out.set(name, { kind, set });
  }
  return out;
}

const SAVE_RE = /:save\s+([A-Za-z_][\w-]*)/g;
const BLOCK_OPENERS = { if: "endif", unless: "endunless", case: "endcase", for: "endfor", tablerow: "endtablerow" };
const BLOCK_CLOSERS = new Set(Object.values(BLOCK_OPENERS));

/** Warning types that mean the binding analysis could not be completed, so the verdict cannot be pass. */
export const BLOCKING_WARNING_TYPES = new Set(["possibly_unbound", "liquid_tag_unparsed", "unbalanced_block"]);

/**
 * Read a Liquid source and return the catalog tags, the field reads bound to
 * them, and every reference that cannot be checked statically.
 *
 * Bindings are tracked through if / elsif / else / unless / case / when and
 * for / tablerow: after a block closes, a name holds the union of what every
 * path could have left in it, including the path that skips a branch or runs
 * a loop zero times.
 *
 * Pure: no Braze call. `source` labels every finding.
 */
export function extractCatalogUsage(content, { source = "content" } = {}) {
  const text = typeof content === "string" ? content : "";
  const starts = lineIndex(text);
  const { tokens, problems } = scanLiquid(text);

  const tags = [];
  const fields = [];
  const dynamic = [];
  const invalid = [];
  const warnings = problems.map((p) => ({ source, ...p, ...locate(starts, p.offset) }));

  // name -> { kind: "array" | "item", set: Set<binding> }. `items` is always
  // present; other names are present only while they may hold a catalog read.
  let env = new Map([["items", { kind: "array", set: new Set([UNSET]) }]]);
  const stack = []; // open blocks, see the open/close handlers below

  const where = (token) => ({ source, ...locate(starts, token.offset), snippet: snippetOf(text, token) });

  const catalogsOf = (set) => [...set].filter(isCatalogBinding);
  const labelOf = (bindings) => {
    const names = [...new Set(bindings.map((b) => b.catalog))];
    return names.length === 1 ? names[0] : null;
  };

  function recordField(set, field, token, bracket) {
    const bindings = catalogsOf(set);
    const mayBeUnbound = [...set].some((b) => b.sentinel);
    fields.push({
      ...where(token),
      catalog: labelOf(bindings),
      binding_tag: bindings.length === 1 ? bindings[0].tag_index : null,
      bindings: bindings.map((b) => ({ catalog: b.catalog, tag_index: b.tag_index })),
      may_be_unbound: mayBeUnbound,
      field,
      bracket: Boolean(bracket)
    });
    if (mayBeUnbound) {
      warnings.push({
        ...where(token),
        type: "possibly_unbound",
        field,
        message: "This read is not bound to a catalog tag on every path to it (a catalog tag above it sits in a branch or loop that may not run, or the name was reassigned on another path), so it can render empty."
      });
    }
  }

  function dynamicField(set, expr, token) {
    dynamic.push({ ...where(token), type: "dynamic_field", catalog: labelOf(catalogsOf(set)), expression: expr, message: "The field name is a Liquid variable, so it cannot be checked statically." });
  }

  function handleRef(ref, token) {
    const { root, segs } = ref;
    const entry = env.get(root);
    if (!entry || segs.length === 0) return;
    const bindings = catalogsOf(entry.set);

    if (entry.kind === "array") {
      const first = segs[0];
      if (first.kind === "key" && first.name === "size") return;
      if (bindings.length === 0) {
        if (root === "items" && entry.set.has(UNSET)) {
          warnings.push({
            ...where(token),
            type: "items_without_catalog_tag",
            message: "`items` is read here with no catalog tag before it in this source. It may be set elsewhere (a content block or a parent template), so it is not checked."
          });
        }
        return;
      }
      const toItem = first.kind === "index" || first.kind === "dyn" || (first.kind === "key" && (first.name === "first" || first.name === "last"));
      if (!toItem) {
        invalid.push({
          ...where(token),
          type: "field_on_items_without_index",
          catalog: labelOf(bindings),
          field: first.name,
          message: `\`${root}.${first.name}\` reads a field off the list of items, which renders empty. Use \`${root}[0].${first.name}\` or loop over \`${root}\`.`
        });
        return;
      }
      const second = segs[1];
      if (!second) return;
      if (second.kind === "key") recordField(entry.set, second.name, token, second.bracket);
      else if (second.kind === "dyn") dynamicField(entry.set, second.expr, token);
      return;
    }

    if (bindings.length === 0) return;
    const first = segs[0];
    if (first.kind === "key") recordField(entry.set, first.name, token, first.bracket);
    else if (first.kind === "dyn") dynamicField(entry.set, first.expr, token);
  }

  function scanExpression(expr, token) {
    for (const ref of findReferences(expr, new Set(env.keys()))) handleRef(ref, token);
  }

  /** What an assigned/looped expression binds to, if it is a bare catalog read. */
  function bindingOfExpression(expr) {
    const m = blankStrings(expr).trim().match(/^([A-Za-z_][\w-]*)(.*)$/s);
    if (!m) return null;
    const root = m[1];
    const rest = m[2].trim();
    if (rest.includes("|")) return null; // filters change the value; stop tracking
    const entry = env.get(root);
    if (!entry || catalogsOf(entry.set).length === 0) return null;
    const segs = parseChain(m[2], 0);
    if (entry.kind === "array") {
      if (segs.length === 0) return { kind: "array", set: new Set(entry.set) };
      if (segs.length === 1) {
        const s = segs[0];
        if (s.kind === "index" || s.kind === "dyn" || (s.kind === "key" && (s.name === "first" || s.name === "last"))) {
          return { kind: "item", set: new Set(entry.set) };
        }
      }
      return null;
    }
    if (segs.length === 0) return { kind: "item", set: new Set(entry.set) };
    return null;
  }

  function unbind(name) {
    if (name === "items") env.set("items", { kind: "array", set: new Set([OTHER]) });
    else env.delete(name);
  }

  function unbalanced(token, message) {
    warnings.push({ ...where(token), type: "unbalanced_block", message });
  }

  function openBlock(name, markup, token) {
    if (name === "for" || name === "tablerow") {
      const m = markup.match(/^([A-Za-z_][\w-]*)\s+in\s+(.+)$/s);
      const entryEnv = cloneEnv(env);
      let loopVar = null;
      if (m) {
        const [, v, rawExpr] = m;
        loopVar = v;
        const iter = rawExpr.replace(/\s+(limit|offset|cols)\s*:.*$|\s+reversed\b.*$/s, "");
        scanExpression(iter, token);
        const target = bindingOfExpression(iter);
        if (target?.kind === "array") env.set(loopVar, { kind: "item", set: target.set });
        else env.delete(loopVar);
      } else scanExpression(markup, token);
      stack.push({ name, entry: entryEnv, loopVar, branches: [], hasElse: false, started: true });
      return;
    }
    // if / unless / case: the condition is read in the entry environment.
    scanExpression(markup, token);
    stack.push({ name, entry: cloneEnv(env), loopVar: null, branches: [], hasElse: false, started: name !== "case" });
  }

  /** elsif / else / when: close the branch that was running and start a fresh one from the block's entry. */
  function nextBranch(name, markup, token) {
    const frame = stack[stack.length - 1];
    const ok = frame && (
      (name === "elsif" && frame.name === "if") ||
      (name === "when" && frame.name === "case") ||
      (name === "else" && ["if", "unless", "case", "for", "tablerow"].includes(frame.name))
    );
    if (!ok) {
      unbalanced(token, `{% ${name} %} appears outside a block it can belong to, so bindings after it may be misread.`);
      scanExpression(markup, token);
      return;
    }
    if (frame.started) frame.branches.push(env);
    frame.started = true;
    env = cloneEnv(frame.entry);
    if (name === "else") {
      frame.hasElse = true;
      if (frame.loopVar) env.delete(frame.loopVar);
    }
    scanExpression(markup, token);
  }

  function closeBlock(name, token) {
    const frame = stack[stack.length - 1];
    if (!frame || BLOCK_OPENERS[frame.name] !== name) {
      unbalanced(token, `{% ${name} %} does not close the block that is open here, so bindings after it may be misread.`);
      return;
    }
    stack.pop();
    if (frame.started) frame.branches.push(env);
    // Without an else, the path that takes no branch (or runs the loop zero
    // times) arrives with the entry environment unchanged.
    if (!frame.hasElse) frame.branches.push(frame.entry);
    env = mergeEnvs(frame.branches);
    if (frame.loopVar) {
      const before = frame.entry.get(frame.loopVar);
      if (before) env.set(frame.loopVar, { kind: before.kind, set: new Set(before.set) });
      else env.delete(frame.loopVar);
    }
  }

  function catalogTag(name, markup, token) {
    const args = splitArgs(markup);
    const catalogArg = args[0] ?? null;
    const entry = {
      ...where(token),
      tag: name,
      tag_index: tags.length,
      catalog: null,
      catalog_expression: null,
      item_ids: [],
      selection: null
    };
    if (!catalogArg) {
      invalid.push({ ...where(token), type: "missing_catalog_name", message: `{% ${name} %} names no catalog.` });
    } else if (isDynamic(catalogArg)) {
      entry.catalog_expression = catalogArg;
      dynamic.push({ ...where(token), type: "dynamic_catalog_name", expression: catalogArg, message: "The catalog name is a Liquid variable, so neither it nor the fields read from it can be checked statically." });
    } else {
      entry.catalog = catalogArg;
    }

    const rest = args.slice(1);
    if (name === "catalog_items") {
      if (rest.length === 0) {
        invalid.push({ ...where(token), type: "missing_item_ids", catalog: entry.catalog, message: "{% catalog_items %} names no item ids, so `items` will be empty." });
      }
      for (const id of rest) {
        if (isDynamic(id)) {
          dynamic.push({ ...where(token), type: "dynamic_item_id", catalog: entry.catalog, expression: id, message: "The item id is a Liquid variable. The catalog and fields are still checked; the id itself depends on the user." });
        } else entry.item_ids.push(id);
      }
    } else {
      const sel = rest[0] ?? null;
      if (!sel) {
        invalid.push({ ...where(token), type: "missing_selection_name", catalog: entry.catalog, message: "{% catalog_selection_items %} names no selection." });
      } else if (isDynamic(sel)) {
        dynamic.push({ ...where(token), type: "dynamic_selection", catalog: entry.catalog, expression: sel, message: "The selection name is a Liquid variable, so it cannot be checked statically." });
      } else entry.selection = sel;
    }

    tags.push(entry);
    env.set("items", { kind: "array", set: new Set([{ catalog: entry.catalog, tag_index: entry.tag_index }]) });
  }

  /**
   * Expand {% liquid %} into one statement per line, each located at its own
   * line. A line that is not `tag markup` (or `echo expr`) is reported and
   * the verdict cannot be pass.
   */
  function liquidTag(token) {
    const raw = text.slice(token.offset, token.end);
    const bodyAt = raw.indexOf("liquid") + "liquid".length;
    let cursor = bodyAt;
    let inComment = 0;
    for (const line of raw.slice(bodyAt).split("\n")) {
      const lineAt = raw.indexOf(line, cursor);
      cursor = lineAt + line.length;
      let stmt = line.trim();
      if (stmt.endsWith("%}")) stmt = stripControl(stmt.slice(0, -2)).trim();
      if (!stmt) continue;
      const lead = lineAt + line.indexOf(stmt);
      const sub = { kind: "tag", offset: token.offset + lead, end: token.offset + lead + stmt.length };
      if (stmt.startsWith("#")) continue;
      const m = stmt.match(/^([A-Za-z_]\w*)(?:\s+([\s\S]*))?$/);
      const name = m?.[1];
      if (name === "comment") { inComment += 1; continue; }
      if (inComment) { if (name === "endcomment") inComment -= 1; continue; }
      const markup = (m?.[2] ?? "").trim();
      const nested = /\{%|%\}/.test(stmt) || (/\{\{/.test(stmt) && !CATALOG_TAGS.has(name));
      if (!m || nested) {
        warnings.push({
          ...where(sub),
          type: "liquid_tag_unparsed",
          message: "This line inside {% liquid %} is not a single `tag arguments` statement, so its catalog bindings could not be followed. Braze may reject it or render it differently."
        });
        continue;
      }
      if (name === "echo") processToken({ ...sub, kind: "output", markup });
      else processToken({ ...sub, name, markup });
    }
  }

  function processToken(token) {
    if (token.kind === "output") {
      scanExpression(token.markup, token);
      return;
    }
    const { name, markup } = token;

    if (name === "liquid") return liquidTag(token);
    if (CATALOG_TAGS.has(name)) return catalogTag(name, markup, token);
    if (BLOCK_OPENERS[name]) return openBlock(name, markup, token);
    if (name === "elsif" || name === "else" || name === "when") return nextBranch(name, markup, token);
    if (BLOCK_CLOSERS.has(name)) return closeBlock(name, token);

    if (name === "assign") {
      const m = markup.match(/^([A-Za-z_][\w-]*)\s*=\s*(.+)$/s);
      if (m) {
        const [, target, expr] = m;
        scanExpression(expr, token);
        const bound = bindingOfExpression(expr);
        unbind(target);
        if (bound) env.set(target, bound);
        return;
      }
    }

    if (name === "capture") {
      const target = markup.trim().split(/\s+/)[0];
      if (target) unbind(target);
      return;
    }

    scanExpression(markup, token);
    // `{% connected_content url :save name %}` (and any tag taking :save)
    // replaces `name` with something that is not a catalog read.
    SAVE_RE.lastIndex = 0;
    let s;
    while ((s = SAVE_RE.exec(markup))) unbind(s[1]);
  }

  for (const token of tokens) processToken(token);

  for (const frame of stack) {
    warnings.push({ source, ...locate(starts, text.length), type: "unbalanced_block", message: `A {% ${frame.name} %} is never closed with {% ${BLOCK_OPENERS[frame.name]} %}, so bindings after it may be misread.` });
  }

  return { source, tags, fields, dynamic, invalid, warnings };
}

// ---------------------------------------------------------------------------
// Checking against the workspace
// ---------------------------------------------------------------------------

function levenshtein(a, b) {
  const m = a.length;
  const n = b.length;
  const prev = Array.from({ length: n + 1 }, (_, j) => j);
  for (let i = 1; i <= m; i += 1) {
    let diag = prev[0];
    prev[0] = i;
    for (let j = 1; j <= n; j += 1) {
      const tmp = prev[j];
      prev[j] = Math.min(prev[j] + 1, prev[j - 1] + 1, diag + (a[i - 1] === b[j - 1] ? 0 : 1));
      diag = tmp;
    }
  }
  return prev[n];
}

/** The closest known name: a case-only difference first, then edit distance 2 or less. */
export function suggest(name, known) {
  if (!name || !known?.length) return null;
  const lower = name.toLowerCase();
  const ci = known.find((k) => k.toLowerCase() === lower);
  if (ci) return ci;
  let best = null;
  let bestD = 3;
  for (const k of known) {
    const d = levenshtein(lower, k.toLowerCase());
    if (d < bestD) {
      bestD = d;
      best = k;
    }
  }
  return best;
}

function selectionNames(catalog) {
  const raw = catalog?.selections;
  if (!Array.isArray(raw)) return null;
  return raw.map((s) => (typeof s === "string" ? s : s?.name)).filter((s) => typeof s === "string");
}

/** Index the /catalogs response by name. */
export function indexCatalogs(catalogs) {
  const index = new Map();
  for (const c of Array.isArray(catalogs) ? catalogs : []) {
    if (!c || typeof c.name !== "string") continue;
    const fieldNames = Array.isArray(c.fields)
      ? c.fields.map((f) => (typeof f === "string" ? f : f?.name)).filter((f) => typeof f === "string")
      : null;
    index.set(c.name, { name: c.name, fields: fieldNames, selections: selectionNames(c) });
  }
  return index;
}

function authStatusOf(message) {
  const m = String(message ?? "").match(/Braze API (\d{3})/);
  const status = m ? Number(m[1]) : null;
  return status === 401 || status === 403 ? status : null;
}

function skippedFor(type, permission, target, message) {
  return {
    type,
    permission,
    ...(target ? { target } : {}),
    reason: `skipped: needs API permission ${permission}`,
    detail: message
  };
}

function capList(list) {
  return list.length > MAX_FINDINGS_PER_LIST ? list.slice(0, MAX_FINDINGS_PER_LIST) : list;
}

async function fetchCatalogs(config) {
  try {
    const { items, truncated } = await brazePaginateList({ config, endpoint: "/catalogs", itemsKey: "catalogs", maxPages: 10 });
    return { catalogs: items, truncated, skipped: null, error: null };
  } catch (err) {
    const message = err?.message ?? String(err);
    if (authStatusOf(message)) {
      return { catalogs: null, truncated: false, skipped: skippedFor("catalogs_not_readable", PERMISSIONS.catalogs, null, "Braze refused GET /catalogs for this API key. References were parsed but not checked."), error: null };
    }
    return { catalogs: null, truncated: false, skipped: null, error: `Could not read the catalog list: ${message}` };
  }
}

async function fetchSources(config, emailTemplateIds, contentBlockIds) {
  const sources = [];
  const skipped = [];
  const errors = [];

  for (const id of emailTemplateIds) {
    try {
      const info = await brazeGet({ config, endpoint: "/templates/email/info", params: { email_template_id: id } });
      for (const field of TEMPLATE_FIELDS) {
        if (typeof info?.[field] === "string" && info[field].length > 0) {
          sources.push({ source: `email_template:${id}.${field}`, content: info[field] });
        }
      }
    } catch (err) {
      const message = err?.message ?? String(err);
      if (authStatusOf(message)) skipped.push(skippedFor("template_not_readable", PERMISSIONS.template, `email_template:${id}`, "Braze refused GET /templates/email/info for this API key."));
      else errors.push({ target: `email_template:${id}`, message: `Could not read email template ${id}: ${message}` });
    }
  }

  for (const id of contentBlockIds) {
    try {
      const info = await brazeGet({ config, endpoint: "/content_blocks/info", params: { content_block_id: id } });
      if (typeof info?.content === "string") sources.push({ source: `content_block:${id}`, content: info.content });
    } catch (err) {
      const message = err?.message ?? String(err);
      if (authStatusOf(message)) skipped.push(skippedFor("content_block_not_readable", PERMISSIONS.contentBlock, `content_block:${id}`, "Braze refused GET /content_blocks/info for this API key."));
      else errors.push({ target: `content_block:${id}`, message: `Could not read content block ${id}: ${message}` });
    }
  }

  return { sources, skipped, errors };
}

/**
 * Parse every source, check what can be checked against the workspace's
 * catalogs, and return findings plus a verdict.
 *
 * verdict:
 *   fail                   an unknown catalog, field or selection, or an invalid read
 *   unverified             nothing failed, but a check or a source was skipped or errored
 *   pass                   every static reference resolved (dynamic ones are listed)
 *   no_catalog_references  nothing in the content touches a catalog
 */
export async function validateBrazeCatalogRefs({ config = {}, content = null, emailTemplateIds = [], contentBlockIds = [] } = {}) {
  const skipped = [];
  const errors = [];
  const sources = [];

  if (typeof content === "string" && content.length > 0) sources.push({ source: "content", content });

  const setupError = validateBrazeSetup(config ?? {});
  const wantsFetch = emailTemplateIds.length > 0 || contentBlockIds.length > 0;

  if (setupError) {
    skipped.push({
      type: "braze_not_configured",
      reason: "skipped: Braze is not configured, so catalogs were not read",
      detail: setupError.message,
      ...(wantsFetch ? { targets_not_read: [...emailTemplateIds.map((id) => `email_template:${id}`), ...contentBlockIds.map((id) => `content_block:${id}`)] } : {})
    });
  } else if (wantsFetch) {
    const fetched = await fetchSources(config, emailTemplateIds, contentBlockIds);
    sources.push(...fetched.sources);
    skipped.push(...fetched.skipped);
    errors.push(...fetched.errors);
  }

  const usages = sources.map((s) => extractCatalogUsage(s.content, { source: s.source }));
  const allTags = usages.flatMap((u) => u.tags);
  const allFields = usages.flatMap((u) => u.fields);
  const anyUsage = allTags.length > 0 || allFields.length > 0 || usages.some((u) => u.warnings.some((w) => w.type === "items_without_catalog_tag"));

  let index = null;
  let catalogsTruncated = false;
  if (!setupError && anyUsage) {
    const res = await fetchCatalogs(config);
    if (res.skipped) skipped.push(res.skipped);
    if (res.error) errors.push({ target: "catalogs", message: res.error });
    if (res.catalogs) index = indexCatalogs(res.catalogs);
    catalogsTruncated = res.truncated;
  }
  const knownCatalogs = index ? [...index.keys()] : [];

  const references = [];
  const unknownCatalogs = [];
  const unknownSelections = [];
  const unverifiableSelections = [];
  for (const usage of usages) {
    for (const tag of usage.tags) {
      let status;
      if (tag.catalog === null) status = "dynamic";
      else if (!index) status = "unchecked";
      else if (!index.has(tag.catalog)) {
        status = "unknown_catalog";
        unknownCatalogs.push({ source: tag.source, line: tag.line, column: tag.column, offset: tag.offset, snippet: tag.snippet, catalog: tag.catalog, did_you_mean: suggest(tag.catalog, knownCatalogs) });
      } else status = "ok";

      if (tag.selection && status === "ok") {
        const sels = index.get(tag.catalog).selections;
        const loc = { source: tag.source, line: tag.line, column: tag.column, offset: tag.offset, snippet: tag.snippet, catalog: tag.catalog, selection: tag.selection };
        if (sels === null) {
          unverifiableSelections.push({ ...loc, message: "The Braze REST API has no endpoint that lists a catalog's selections, so this name could not be checked. Confirm it in the dashboard under the catalog's Selections tab." });
        } else if (!sels.includes(tag.selection)) {
          status = "unknown_selection";
          unknownSelections.push({ ...loc, did_you_mean: suggest(tag.selection, sels) });
        }
      }
      references.push({ ...tag, status });
    }
  }

  const statusByTag = new Map();
  for (const ref of references) statusByTag.set(`${ref.source}#${ref.tag_index}`, ref.status);

  const fieldReferences = [];
  const unknownFields = [];
  const missingInSomeBranches = [];
  for (const f of allFields) {
    const loc = { source: f.source, line: f.line, column: f.column, offset: f.offset, snippet: f.snippet };
    // One verdict per distinct catalog the read could be bound to.
    const perCatalog = new Map();
    for (const b of f.bindings) {
      if (perCatalog.has(b.catalog)) continue;
      let st;
      if (b.catalog === null) st = "dynamic";
      else if (!index) st = "unchecked";
      else if (statusByTag.get(`${f.source}#${b.tag_index}`) === "unknown_catalog") st = "catalog_unknown";
      else {
        const known = index.get(b.catalog)?.fields;
        if (!known) st = "unchecked";
        else st = known.includes(f.field) ? "ok" : "missing";
      }
      perCatalog.set(b.catalog, st);
    }
    const possible = [...perCatalog.keys()].filter((c) => c !== null);
    const lacking = possible.filter((c) => perCatalog.get(c) === "missing");
    const states = new Set(perCatalog.values());

    let status;
    if (lacking.length > 0 && lacking.length === perCatalog.size) {
      status = "unknown_field";
      const known = index.get(lacking[0]).fields;
      unknownFields.push({ ...loc, catalog: lacking[0], ...(lacking.length > 1 ? { catalogs: lacking } : {}), field: f.field, did_you_mean: suggest(f.field, known) });
    } else if (lacking.length > 0) {
      status = "missing_in_some_branches";
      missingInSomeBranches.push({
        ...loc,
        field: f.field,
        possible_catalogs: possible,
        missing_from: lacking,
        did_you_mean: suggest(f.field, index.get(lacking[0]).fields),
        message: `This read can be bound to more than one catalog tag depending on which branch or loop ran. \`${f.field}\` is not a field of ${lacking.join(", ")}, so on that path it renders empty.`
      });
    } else if (states.has("catalog_unknown")) status = "catalog_unknown";
    else if (states.has("unchecked")) status = "unchecked";
    else if (states.has("dynamic")) status = "dynamic";
    else status = "ok";

    fieldReferences.push({
      ...loc,
      catalog: f.catalog,
      ...(possible.length > 1 ? { possible_catalogs: possible } : {}),
      ...(f.may_be_unbound ? { may_be_unbound: true } : {}),
      field: f.field,
      status
    });
  }

  const dynamicRefs = usages.flatMap((u) => u.dynamic);
  const invalid = usages.flatMap((u) => u.invalid);
  const warnings = usages.flatMap((u) => u.warnings);
  const blockingWarnings = warnings.filter((w) => BLOCKING_WARNING_TYPES.has(w.type));

  const failed = unknownCatalogs.length + unknownFields.length + missingInSomeBranches.length + unknownSelections.length + invalid.length > 0;
  let verdict;
  if (failed) verdict = "fail";
  else if (skipped.length > 0 || errors.length > 0 || catalogsTruncated) verdict = anyUsage || wantsFetch ? "unverified" : "no_catalog_references";
  else if (!anyUsage) verdict = blockingWarnings.length > 0 ? "unverified" : "no_catalog_references";
  else if (blockingWarnings.length > 0) verdict = "unverified";
  else verdict = "pass";

  const verdictLine = {
    fail: "Some catalog references will not resolve in Braze. See unknown_catalogs, unknown_fields, fields_missing_in_some_branches, unknown_selections and invalid_reads.",
    unverified: "Nothing failed, but a check was skipped, a source could not be read, or part of the Liquid could not be followed (see warnings), so this is not a pass.",
    pass: "Every catalog, selection and field that can be checked statically exists in this workspace.",
    no_catalog_references: "No catalog tags or catalog field reads were found."
  }[verdict];

  return {
    tool: "orbit_validate_braze_catalog_refs",
    verdict,
    verdict_reason: verdictLine,
    summary: {
      sources_scanned: sources.length,
      catalog_tags: references.length,
      field_reads: fieldReferences.length,
      unknown_catalogs: unknownCatalogs.length,
      unknown_fields: unknownFields.length,
      fields_missing_in_some_branches: missingInSomeBranches.length,
      unknown_selections: unknownSelections.length,
      invalid_reads: invalid.length,
      dynamic_references: dynamicRefs.length,
      unverifiable_selections: unverifiableSelections.length,
      catalogs_in_workspace: index ? index.size : null,
      ...(catalogsTruncated ? { catalog_list_truncated: true } : {})
    },
    sources: sources.map((s) => ({ source: s.source, length: s.content.length })),
    unknown_catalogs: capList(unknownCatalogs),
    unknown_fields: capList(unknownFields),
    fields_missing_in_some_branches: capList(missingInSomeBranches),
    unknown_selections: capList(unknownSelections),
    invalid_reads: capList(invalid),
    dynamic_references: capList(dynamicRefs),
    unverifiable_selections: capList(unverifiableSelections),
    warnings: capList(warnings),
    references: capList(references),
    field_references: capList(fieldReferences),
    skipped,
    errors,
    basis: {
      catalog_source: index ? "GET /catalogs" : null,
      binding_rule: "Each catalog tag reassigns `items`, and `:save` or assign to the same name unbinds it. Bindings follow if, unless, case and for blocks: after a block closes, a read can be bound to any catalog tag a path through it leaves in place, including the path that skips a branch or runs a loop zero times. A field must exist in every catalog it can be bound to. {% liquid %} tags are read one statement per line. Loop bodies are read once, so a catalog tag late in a loop body is not carried back to reads earlier in the same body.",
      ignored: "Liquid inside {% raw %} and {% comment %} blocks, and inline {% # %} comments, is not read.",
      not_checked: "Item ids are not looked up, and content blocks included by a template are not followed. Pass their ids to scan them.",
      locations: "line and column are 1-based within each source; offset is the 0-based character index.",
      list_cap: MAX_FINDINGS_PER_LIST
    }
  };
}

// ---------------------------------------------------------------------------
// Tool descriptor
// ---------------------------------------------------------------------------

export const TOOL = {
  name: "orbit_validate_braze_catalog_refs",
  description:
    "Check the Braze catalog references in Liquid before it sends. " +
    "Reads {% catalog_items %} and {% catalog_selection_items %} tags and the fields read from `items` " +
    "(items[0].field, items.first.field, loop variables and assigned aliases), then checks every catalog, selection and field " +
    "it can resolve against the workspace's catalogs. Pass Liquid or HTML directly, or Braze email template and content block ids to fetch. " +
    "Returns unknown catalogs, unknown fields and selections with near-miss suggestions, references given as Liquid variables that cannot be checked statically, " +
    "a line and column for each finding, and a verdict: pass, fail, unverified or no_catalog_references. " +
    "Read-only. A key without catalog or template read permission gets a skipped check naming the permission, not an error.",
  inputSchema: {
    content: z.string().max(MAX_LONG_STRING).optional().describe("Liquid, HTML or plain text to check."),
    email_template_ids: z
      .array(z.string().max(MAX_SHORT_STRING))
      .max(MAX_SHORT_ARRAY)
      .optional()
      .describe(`Braze email template ids to fetch and check (max ${MAX_SHORT_ARRAY}). Subject, preheader, body and plaintext body are each scanned.`),
    content_block_ids: z
      .array(z.string().max(MAX_SHORT_STRING))
      .max(MAX_SHORT_ARRAY)
      .optional()
      .describe(`Braze content block ids to fetch and check (max ${MAX_SHORT_ARRAY}).`)
  }
};

export async function handle(args = {}, ctx = {}) {
  const content = typeof args.content === "string" ? args.content : null;
  const emailTemplateIds = Array.isArray(args.email_template_ids) ? args.email_template_ids.filter((s) => typeof s === "string" && s.trim()) : [];
  const contentBlockIds = Array.isArray(args.content_block_ids) ? args.content_block_ids.filter((s) => typeof s === "string" && s.trim()) : [];

  if (!content && emailTemplateIds.length === 0 && contentBlockIds.length === 0) {
    return {
      status: "needs_inputs",
      message: "Pass `content` (Liquid or HTML), or `email_template_ids` / `content_block_ids` to fetch from Braze."
    };
  }

  return validateBrazeCatalogRefs({ config: ctx.config ?? {}, content, emailTemplateIds, contentBlockIds });
}

/**
 * Registration lives here, not in server/index.js, following
 * the other domain modules.
 */
export function registerBrazeCatalogTools({ registerToolSafe, makeResponse, config }) {
  registerToolSafe(
    TOOL.name,
    { title: "Validate Braze Catalog References", description: TOOL.description, inputSchema: TOOL.inputSchema },
    async (args) => makeResponse(await handle(args, { config }))
  );
}
