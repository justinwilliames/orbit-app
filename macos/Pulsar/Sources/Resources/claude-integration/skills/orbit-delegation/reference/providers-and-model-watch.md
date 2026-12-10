# Provider health, usage, privacy and model watch

Reference for the `orbit-delegation` skill (`SKILL.md` beside this folder). Read it when provider health or usage matters to a route, when a model-watch card appears, or when you record a routed worker's outcome.
The core file wins if the two ever disagree.

## Provider health and usage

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

## Privacy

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
