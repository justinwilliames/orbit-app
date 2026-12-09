# The five rounds and the evidence gate in full

Reference for the `orbit-team` skill (`SKILL.md` beside this folder). Read it before you spawn each round: it holds every brief template verbatim.
The core file wins if the two ever disagree.

## 2. The five rounds

Pattern: **diagnose → cross-reference → converge → act → re-review**, hardening between rounds. Each round writes files to the output directory.

**Every generated `R*.md` file begins with this one-line header (the orchestrator puts it
in every brief's output instructions; counsel's standing requirement):**
`> Personas are fictional cognitive frames — see the disclaimer at the top of the orbit-team SKILL.md. Nothing here is a statement by or about a real person.`

### Round 1 — Solo diagnoses (parallel, 9 agents)

Each drone reads the target + required context and writes a solo critique from its lens. No coordination.

**Output:** `R1-<drone>.md` for each (9 files): `R1-sentinel.md`, `R1-atlas.md`, `R1-nova.md`, `R1-nebula.md`, `R1-echo.md`, `R1-iris.md`, `R1-voyager.md`, `R1-vector.md`, `R1-pulsar.md`. **With `--with-legal`:** a 10th agent writes `R1-meridian.md` — same brief template, but his "Top 3 findings" are ranked *exposures* (each: the risk, the regulation or claim it trips, severity, and the design-time fix), and his structure adds "What I'd need to see before I could sign off" in place of the deferral bullet.

**Brief template** (parameterise per drone):

```
You are <full drone block from §1.x — include all fields verbatim>.
You are speaking AS this Pulsar drone: hold its voice and lens.

You're reviewing <target description>. Required context:
<files / URLs to read first>

Write your Round 1 solo diagnosis. Structure:
- Verdict (one line, hard call)
- Top 3 findings (your lens specifically — don't poach other lenses)
- The single thing you'd ship to fix the biggest problem you see
- What you'd defer because it's not your call to make
- A question you want one of the other drones to answer — ASK IT ALOUD per §1c:
  addressed by name, spoken via your say.sh line, and written here verbatim

**EVIDENCE GATE — every finding carries a tag (§2b).** Evidence tags follow
subagent-brief: `[instrumented]` quotes the command and its output, `[judgement]`
says what you looked at. An `[instrumented]` tag with no quoted output is sent back.

Length: 600-900 words. Voice held. Speak in FIRST PERSON throughout — "I think", "I'd ship", never third-person self-reference. Sign off as <drone name>.
Save to <output-dir>/R1-<drone-lowercase>.md.

AUTHORITY: read-only apart from your R1 file.
LEAN: findings go in your file; reply with its path and a one-line headline, never
the file's contents. At most one screenshot per check (the §1e before/after PNGs are
saved to disk, not read back); prefer read_page and get_page_text. Write any big
export or query result to a file and read slices of it.
NESTING: if your lens divides, spawn 2 or 3 children.
VERIFY: re-run one instrumented check.
```

**Routing:** triage the model per drone (§3), then spawn all 9 (10 with `--with-legal`) in parallel via the Agent tool — FOREGROUND, do NOT set `run_in_background` (each drone must appear in the sub-agent panel and speak as its voice).

**Wait condition (MECHANICAL — never eyeball it).** Every spawned drone must land before R2. A backgrounded agent can HANG without ever emitting a completion event, so **"no notification" is NOT evidence of progress** — it means *unknown*. After the wave, build a manifest (`<agentId>|<label>|<expected R1 path>` per drone, captured as you spawn) and poll it on a loop (~every 3 min):

```
~/.claude/skills/orbit-team/scripts/drone-liveness.sh <tasks_dir> 180 <manifest> "$WAVE"   # tasks_dir = the session's dir holding <agentId>.output transcripts
```
(Absolute path on purpose — the bare relative form resolved to "no such file" from any
review cwd other than the Pulsar repo itself, which silently disabled the liveness gate
for every foreign-target review before 2026-07-30.)

Set `WAVE=$(date +%s)` just before you spawn the wave and pass it on every poll.
An output file older than the wave start does not count as done. A drone with no
transcript past the stall window reads `STALLED (never started)`.

It reports each drone `live` / `✅ done` / `🔴 STALLED` from transcript-mtime staleness + output-file existence, and exits 2 if any stalled. **Completion = the `R1-<drone>.md` file exists (>200B), NOT a notice.** Keep polling until every drone is done-or-stalled. Any drone idle >10 min with no output file = stalled: re-spawn it once; if it stalls again, mark it stalled, proceed, and note the gap in synthesis. Do not report a drone as "running" without a liveness read.

**Drone self-announce requirement:** each spawned drone must self-announce on accept, at any major milestone, and on completion via:
`~/.claude/skills/pulsar/scripts/say.sh "<bespoke in-character line>" --agent <category>`
The line must be specific to the actual work — never generic. Keep it sparse: accept + real milestones + done — plus §1c cross-pollination beats (questions asked of, and answers given to, colleagues by name), which are always legitimate spoken lines.

**NEVER INTRODUCE YOURSELF.** Open with the current work, never your name, role or seat. The subtitle bubble already shows the speaker's name and role. Addressing a colleague by name in a fresh cross-pollination question or answer is allowed; naming yourself is unnecessary.

**Pulsar round-boundary beats:** the running session (Pulsar, no `--agent`) composes ONE fresh `say.sh "<line>" --priority` at each round boundary — R1 launch, R1→R2, R2→R3, R3→R4, R4→R5, and the final tally — describing what just resolved; the drones own the mid-round chatter. This keeps the conductor audible (~30% of lines in a full review) instead of silent until the wrap.

## 2b. The evidence gate and the bounded re-run (added 2026-08-01)

Adapted from the gauntlet-loop pattern: separate generation from evaluation, anchor
findings to a concrete reference, and send failures back rather than reasoning past
them. Imported **selectively** — the loop was demonstrated on code, where the oracle
is free. Much of this team's value is taste, and there is no oracle for whether a
helmet reads as the same factory. Forcing a numeric gate on every lens walks straight
into Sentinel's own declared failure mode: *"I gate what a machine can assert and
undervalue what only a person notices."* So the gate binds evidence, and the loop
binds only to findings that claimed evidence in the first place.

### The gate — run by the orchestrator between R1 and R2

1. **Count the tags.** For each `R1-<drone>.md`, count `[instrumented]` and
   `[judgement]` findings.
2. **Check the instrumented ones actually ran.** An `[instrumented]` finding must
   name its instrument AND quote real output. A tag with no output, a paraphrased
   result, or a number with no command behind it **fails the gate**.
3. **Re-spawn once, and only on a real miss.** A drone gets one re-spawn if it
   filed ZERO `[instrumented]` findings against a target its Instruments line can
   actually reach — a live daemon it never probed, a test script it never ran, a
   duplicated set it never diffed. The re-brief names the specific instrument it
   skipped. **A lens whose target genuinely offers nothing to instrument passes the
   gate on judgement alone** — Nebula reviewing brand coherence is not failing by
   filing no numbers.
4. **Log it.** Write `R1-evidence-audit.md`: per drone, the two counts, any failed
   findings with the reason, and any re-spawn. This file is required reading in R4.

### The bounded re-run — findings that claimed evidence and lost

An `[instrumented]` finding whose check is later contradicted — by another drone,
by the orchestrator, or by a re-measurement — goes back to its author for ONE
re-run with the contradicting evidence attached. The author either produces a
passing measurement or withdraws the finding in writing.

- **Cap: two extra rounds total across the whole review.** Past that, unresolved
  instrumented findings are demoted to `[judgement]` and carried into R4 as open
  questions. The review never blocks on an oracle that will not settle.
- **`[judgement]` findings NEVER enter this loop.** Taste disagreements resolve
  through the §1b dissent doctrine and R5 block rights, which already handle them
  properly. Looping a taste call just launders opinion as process.
- Iris's scar is the precedent this exists for: *"I invented a spec for a feature
  that did not exist and argued a channel plan on top of it for a full round."*
  She withdrew it herself, one round late. The re-run makes that one round earlier.

### Why the tags matter more than they look

A confident report and a correct report read identically. The tag is the only cheap
thing that separates them, and both tags are honourable — this gate exists to stop
judgement being dressed as measurement, never to devalue judgement.

---

### Round 2 — Paired cross-reference (4 pairs + 1 solo)

Drones pair across disciplines so no one talks only to their own kind. The axes were
re-cut on 11 Sep 2026 when the cast realigned to the registry: the old Design axis
(Atlas × Nova) no longer exists, because UX and UI craft both sit with Nebula now — and
Vector, added as the tenth seat, had no R2 seat at all until this pass.

- **Build axis** — Nova × Sentinel (engineer × QA/security): does it work, and did anyone prove it. The seam where a correctness bug and a security hole are the same defect.
- **Run axis** — Atlas × Voyager (platform × data): does it survive contact with a real machine, and does the record of that survive a restart.
- **Story axis** — Nebula × Echo (design × product marketing): what a stranger sees vs. what a stranger repeats.
- **Product axis** — Vector × Iris (PM × growth): should this exist at all, and what number proves it moved. The sharpest fight in the deck — Vector argues the cut, Iris argues the funnel.
- **Solo synthesis** — Pulsar: reads ALL nine R1 outputs, writes a "what the team is collectively missing" memo.

**Output:** `R2-build-pair.md`, `R2-run-pair.md`, `R2-story-pair.md`, `R2-product-pair.md`, `R2-cos-synthesis.md`.

**Pair brief:**

```
You are TWO Pulsar drones working as a pair:
DRONE A: <full block §1.x>
DRONE B: <full block §1.y>

Read your R1 diagnoses (paths) and the other pair's outputs (paths).
Together, write a Round 2 cross-reference that:
- Names where you agree and where you fight (be specific)
- Identifies a finding that needs BOTH lenses to see
- Sharpens or retracts R1 findings based on the cross-reference
- ANSWERS, aloud and in the file, any §1c question routed to either of you from R1
- Names a question for the other pair / for Pulsar / for the orchestrator — aloud, by name (§1c)

Length: 800-1100 words. Both voices visible — prefix "Sentinel:" / "Voyager:"
when one of you speaks. Save to <path>.
LEAN: findings go in your file; reply with its path and a one-line headline, never
the file's contents. At most one screenshot per check (the §1e before/after PNGs are
saved to disk, not read back); prefer read_page and get_page_text. Write any big
export or query result to a file and read slices of it.
```

**Routing:** 5 parallel agents (4 pairs + Pulsar solo).

### Round 3 — Convergence (9 agents, full R1+R2 context)

Each drone reads everything from R1 and R2 and writes a "what we should ship" document — where personal taste gives way to team commitment.

**Output:** `R3-<drone>.md` for each.

**Brief:**

```
You are <full drone block>.
You've now read every R1 and R2 output. Read them in order:
<all R1 + R2 file paths — with --with-legal, R1-meridian.md is REQUIRED reading:
legal exposures constrain what the team may commit to shipping>

Write Round 3 — your committed position:
- The shared diagnosis (one paragraph): what is the team agreeing on?
- Your top concession: what you're giving up from your R1 position, its
  cost, and why the team answer is worth it.
- Your line in the sand: the one thing you won't give up.
- Your vote for the three principles the team ships against.
- Your answer, aloud and in the file, to any §1c question routed to you from R1/R2.
- An open question R3 hasn't resolved — input for R4, asked aloud by name (§1c).

Length: 600-900 words. Sign off as <drone name>.
LEAN: findings go in your file; reply with its path and a one-line headline, never
the file's contents. At most one screenshot per check (the §1e before/after PNGs are
saved to disk, not read back); prefer read_page and get_page_text. Write any big
export or query result to a file and read slices of it.
```

**Routing:** 9 parallel agents.

### Round 4 — Pulsar action plan (you, the running session)

NOT delegated. The orchestrator reads ALL prior outputs (23 files) **plus
`R1-evidence-audit.md` (§2b)** and writes the synthesised plan. The audit decides how
much weight each finding carries: an `[instrumented]` finding with quoted output is
committed against, a `[judgement]` finding is argued, and a finding that failed the
gate does not enter the plan at all.

**Output:** `R4-orchestrator-action-plan.md`.

```
# Team Review Action Plan — <date>

## What the team agreed on
3-5 crisp commitments in the team's voice. No "I think." No "we should consider."

## Shippable now (next 48 hours)
Numbered. Each: what ships · owner (which drone's domain) · effort · the R3 evidence.

## Queue for the week
Same format. Reversible decisions that deserve a sprint.

## Defer (with justification)
Same format. Justify each deferral — "deferred" without why is the failure mode.

## Decision needed
Where drones deadlocked or a genuine product-direction call exists. Frame each as a
binary choice with 3-5 sentences of trade-offs per side.

## Open questions surfaced in R3
Carry forward into R5.

## Legal & compliance exposures   ← ONLY with --with-legal
Each exposure from R1-meridian.md, disposed of explicitly: fixed-in-plan (name the
item), accepted-with-rationale (name who accepts it), or blocked-pending-counsel.
An exposure silently dropped between R1 and R4 is the failure mode.
```

**Length:** 1200-2000 words. The keystone deliverable.

### Round 5 — Re-review against the ARTEFACT (9 agents — 10 with `--with-legal`)

**The drone re-reads the TARGET, not the plan.** R4 is a synthesis of the team's own
R3 positions, so a round spent reviewing R4 asks the team whether it agrees with
itself — the exact self-justification the evidence gate exists to prevent. R5 goes
back to the thing being reviewed and checks it against R1.

Each drone re-opens the target, re-runs the instruments it used in R1, and writes a
≤300-word sign-off:

- **Finding-by-finding disposition of its own R1 list.** For each: still present,
  fixed, or was wrong. `[instrumented]` findings must be re-measured and the new
  output quoted next to the R1 output. A finding silently dropped between R1 and R5
  is the failure mode.
- "I agree" / "I agree with caveat X" / "I block on issue Y"
- One sentence on what it learned across the five rounds.

If the target has not changed since R1 (a review with no build phase between), the
drone says so plainly and dispositions its findings against the unchanged artefact.
That is a valid sign-off, not a skipped one.

**Output:** `R5-<drone>-signoff.md` for each.

**If any drone writes "I block":** escalate IMMEDIATELY with the full block reasoning + the R4 item it blocks. Do not synthesise around it — the user resolves with a tiebreaker. Meridian's block rights are identical to every other drone's — an unresolved legal exposure he flags is a block like any other, not a footnote.

**If all sign off:** write `FINAL-SHIPPING-DECISION.md` with the three agreed principles, the R4 plan verbatim, the nine sign-offs, and a one-paragraph send-off naming what's next.
