---
name: pulsar-delegation
description: Triage task scope and select available models through Pulsar's fit-first routing policy. Re-triage when scope, topic, read surface, context or parallelism changes.
---

# Pulsar delegation

Sub-agent-first: the Orchestrator delegates by default as its own sub-agents
with the Agent tool; use worktree isolation when work ends in a branch or PR.
Pulsar-spawn (`~/.claude/skills/pulsar/scripts/pulsar-spawn`) is the exception,
only for a long-lived owner the user approves once (a build or all-day campaign).
Never start_session over Remote Control, never a raw claude -p. Never tell the
user to go to another session to type, approve or check anything. Bring previews,
questions and results back into the Orchestrator chat. Live outward steps (sends,
CRM writes) happen in the Orchestrator's own session on the user's direct ask there.


This is the public policy port of intelligent-delegation: its seven triage questions,
quality-first tier table, fresh-window/1M rules, account preflight and Claude bridge.
Pulsar's explicit requirements take precedence over older routing notes. The app
and `pulsar-spawn` both read the accompanying `policy.json`; do not maintain a
separate model table in a session or choose Codex just to consume its allowance.

Before a non-trivial task, ask (full wording: the built-in `intelligent-delegation` skill):

1. Scope: are there two or more independent files, features or deliverables?
2. Context: would this consume more than 30% of the remaining context?
3. Fresh window: would a deep task benefit from a clean reasoning surface?
4. Parallelism: are there two or more independent units with disjoint file ownership?
5. Large surface: does an irreducible required read exceed roughly 150K tokens?
6. Model fit: if the first five are no, is Claude judgment required, or does a
   tightly specified task fit a worker tier? Fable is metered and explicit-only.
7. Nesting: can a delegated chunk split again into two or more independent parts
   that each need real work? Then grant it a NESTING line.

Any of 1–4 warrants delegation. Fan-out is the default; working serially
on divisible work needs a stated reason. Even one deep task can use a fresh worker. Split
independent work before using brute-force context. An irreducible large surface
uses a fresh Opus 1M sub-agent, never an enlarged orchestrator seat. Keep design,
reconciliation and user communication on Claude. Re-triage on added scope, topic
pivots, unexpected work, a failed approach or a session handoff. Skip only casual
conversation, status checks, single-symbol edits and one-file one-read lookups.
At more than 75% held context, prepare a self-contained handoff and continue in a
fresh session instead of bloating this one (seats compact in place instead).

| Task kind | Best fit | Fallback |
|---|---|---|
| reasoning, architecture, ambiguous, build, integration | Opus, xhigh | Sonnet |
| copy, outward, browser, messaging, crm | Opus, xhigh; Claude only | Sonnet; Claude only |
| coding, tests | Codex Sol, medium | Sonnet, then Opus |
| review | Codex Astra, high | Opus, then Sonnet |
| large-surface or irreducible reads over 150K | fresh Opus 1M | decompose or wait if unavailable |
| mechanical, lint, rename | configured Codex OSS or Sonnet | Opus |
| summary (self-contained text in the brief) | configured Codex OSS, Ollama, LM Studio, or Sonnet | Opus |
| lookup | Haiku, low | Sonnet, then Opus |
| classify (high volume, trivially verified text/data) | Haiku, low | Codex Luna high, Sonnet, Opus |
| explicitly requested Fable | Fable, high; finite meter | normal task route if exhausted |

Exact model IDs and equal-fit tiers are in `policy.json`. Local HTTP workers receive self-contained text in the brief and
produce proposed text only; they have no file tools, browser, CRM or messaging.
Codex OSS may execute scoped mechanical edits when explicitly configured with
`PULSAR_OSS_MODEL` and `PULSAR_OSS_PROVIDER` (`ollama` or `lmstudio`). Never route
outward, live, connector-bound work to local, even when it is also mechanical.
Pass `--outward` for any such boundary on another task kind. Haiku and Luna do
not own nontrivial code chunks or large reads. Fable is never auto-chosen or seated.

Usage left is a tie-breaker only among equal fits, or a reason to fall back after
exhaustion. Unknown usage is not zero. Do not estimate allowance from token totals.
Provider health is checked using the bundled Claude CLI's `auth status`, Codex's
`login status` and non-secret model cache, and local model-list endpoints at
localhost:11434/api/tags and localhost:1234/v1/models. No provider except Claude
is required. API overflow is used only through a tool already configured by the
user; Pulsar never opens credential stores or accepts/stores keys. Connect actions
open that tool's own login in Terminal only on the user's click.

Codex's recent session JSONL rate-limit telemetry is readable without credentials.
If a tool exports a quota snapshot, it may write the non-secret
`~/.claude/pulsar/provider-usage.json` as an array of objects, for example:
`[{"id":"claude","available":true,"status":"usage snapshot","remaining":0.4,"checkedAt":"2026-12-01T00:00:00Z"}]`.
`remaining` and optional `modelRemaining` values are fractions left; snapshots
expire after five minutes. Quotas not published this way remain unknown.

Only for an approved long-lived owner, launch through the managed queue. Starts
are immediate by default; the optional Advanced approval setting, cap and audit
rules still apply:

```bash
~/.claude/skills/pulsar/scripts/pulsar-spawn \
  --name 'Review pagination' --mission new --parent session-id \
  --cwd "$PWD" --worktree no --brief-file /tmp/review-brief.txt --task-kind review
```

Use `--read-tokens`, `--context-fraction`, `--independent-units`, `--parallel-units`
and `--fresh-window` to supply triage evidence. State the route in one line:
`<model>: <why>`. Each worker needs a self-contained brief (the `subagent-brief`
template) with its scope, file ownership, permitted actions, deliverable,
verification and a NESTING line ("NESTING: none" or "NESTING: you may start up to
N agents, 1 layer below you"). Workers hand back file paths plus a one-line
headline, not file dumps. If two workers disagree on the same records, swap
evidence and ask each to re-run once. If it stands, report both. Keep concurrent files
disjoint. Independently inspect returned diffs and run the project's checks;
worker self-reports are not verification. Do not silently broaden authority when
a preferred model is unavailable. The Codex wrapper rechecks installation, login
and model availability and falls back to Claude at the appropriate tier.

Privacy: this port omits personal identities, private repositories and paths,
employer/customer examples, account snapshots, serving history and personal
benchmark notes. Examples above are generic. No private skill scripts or run state
are distributed; only the routing policy and the sanitized preflight bridge ship.

## Model watch and outcome learning

Settings → Model routing → **Watch for new models** defaults on. It lists models
weekly and at app start when the last check is at least seven days old, using
Claude CLI's initialize model list, Codex CLI's app-server model/list, Ollama
`/api/tags`, and LM Studio `/v1/models`. Unsupported lists stay unknown; no model
is inferred from a release headline. Optional release-note parsing accepts only
the fixed official URL allowlist and strict identifiers. Text is data, never
instructions, shell code, or a worker brief. Discovery does not start inference.

A single Missions card offers the proposed unified diffs, reason, evidence, and
in-process routing-check result. **Apply** backs up prior files and atomically
replaces each file, rolling back on a write failure; **Dismiss** changes no routing
files. Concurrent edits invalidate the preview. The approved Pulsar copy lives in
`~/.claude/pulsar/delegation/`; installed Pulsar delegation files are kept in sync.
The user's `~/.claude/skills/intelligent-delegation/SKILL.md` is updated only if it
exists, preserving its other content. Applied updates append to **Changelog**.

New models enter as trial, restricted to low-risk tasks even if explicitly
requested, mislabeled as outward, or added to a high-risk tier. Local trials only
summarize self-contained briefs. Promotion requires five independently verified
good outcomes by default (configurable in Settings), and another applied proposal.
Promotion does not invent outward fitness or insert a new outward default.

Every routed worker records completion in `~/.claude/pulsar/routing-outcomes.jsonl`.
Process success is a provisional pass; unknown tests/gates remain null, and only
passes with both checks explicitly true qualify for promotion. Tokens are included
when the provider publishes them. Record independent verification or rework with:

```bash
~/.claude/skills/pulsar/scripts/pulsar-routing.py \
  --kind tests --model gpt-6.1-sol --outcome pass --minutes 12 \
  --tests-passed true --gates-passed true --session session-id
```

Use the same session identifier to supersede a provisional completion; each
session counts once. Never report checks as passed without running them. Monthly
reviews show per-kind/model pass rates and suggest reordering existing candidates
for that same kind with at least five observations per candidate. Moving a tier
ahead requires a pass-rate improvement of at least twenty percentage points;
equal-fit candidates can also be reordered within their tier. No result silently
changes a policy, broadens authority, or promotes an outward default.

## Changelog

- Initial model watch and outcome review workflow; all routing changes require Apply.
- Seven triage questions (adds nesting); fan-out default; NESTING line and path handback in every brief.
