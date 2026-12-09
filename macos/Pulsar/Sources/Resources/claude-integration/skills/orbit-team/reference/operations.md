# Routing, escalation, deliverables

Reference for the `orbit-team` skill (`SKILL.md` beside this folder). Read it before the model triage for a round, when an escalation fires, and when you write RUN.md.
The core file wins if the two ever disagree.

## 3. Routing intelligence — MODEL TRIAGE (do this BEFORE spawning)

Read the sibling `orbit-delegation` skill and use its shared `policy.json`.
Run its seven-question triage for each drone's actual work. A `model_preference`
is a hint, never an entitlement or a reason to override fit. Claude owns design,
ambiguous judgment, copy and all outward/connector work. Codex earns precise
coding and independent code-review lanes when healthy. Low-risk mechanical work
may use local; live work never does. Usage only breaks equal-fit ties. Fable is
metered and explicit-only, never an automatic synthesis or escalation choice.
A missing Codex/local provider leaves every lane on the appropriate Claude tier.

**Workflow-engine visualisation (the user's standing ask, 30 Jul 2026).** When a round is a
pure parallel fan-out — R1, R3, R5 — run it as ONE Workflow call so the user gets the live
`/workflows` progress tree alongside the audible swarm: `meta.phases` named for the round,
one `agent()` per drone with `label: "R1:<drone>"`, `phase: "Round 1"`, `model` from the
§3 triage, `agentType: 'general-purpose'`, and the same briefs verbatim (say.sh
self-announce included — the app swarm and the workflow tree are complementary views).
The skill invocation itself is the Workflow opt-in. Where it does NOT make sense, don't
force it: R4 is orchestrator-only prose; R2's pair briefs are few enough that direct
spawns cost nothing; and any round where live §1c consult loops are likely stays on
direct Agent spawns — workflow agents cannot be SendMessage-continued mid-script, so
consults inside a workflow degrade to next-round routing. Rule of thumb: big fan-out +
no expected mid-round consults → Workflow; otherwise direct foreground spawns.

**Worktree:** default no — reviews are read-only.

**Context budget:** R1 + R2 + R3 spawn 21 agents. If the orchestrator is past 60% context when R1 fires, cap every drone at "report under 800 words." R4 is the most token-heavy single act — keep ≥30% budget for it.

---

## 4. Escalation conditions

Five conditions fire a "decision needed" interrupt to the user:

1. **Round 1 stall** — `drone-liveness.sh` flags more than 1 of 9 as 🔴 STALLED (idle >10 min, no output file). Pause and report — a silent hang is the default failure mode of background agents, so detect it mechanically, never by waiting for a notification that a hung agent never sends.
2. **Round 3 deadlock** — two drones commit to incompatible "lines in the sand." Name it in R4 under "Decision needed" with both positions.
3. **Round 5 block** — any sign-off says "block." Surface it; the user resolves.
4. **Required context missing** — a lens can't do useful work (e.g. Voyager with no schema). Pause and ask.
5. **Scope creep** — the team surfaces work clearly outside scope. Note it in R4 as "outside scope, queue separately" rather than expanding the pass.

Escalation format:

```
# Decision needed

**Context:** <one paragraph>
**The fork:** <A> vs <B>
**Trade-offs:** A wins/loses · B wins/loses
**Recommendation (Pulsar's view):** <one line + 2 sentences>
**Cost of waiting:** <what happens on a 24h delay>
```

---

## 5. Deliverables

- `R1-{sentinel,atlas,nova,nebula,echo,iris,voyager,vector,pulsar}.md` (9) — plus `R1-meridian.md` with `--with-legal`
- `R2-build-pair.md`, `R2-run-pair.md`, `R2-story-pair.md`, `R2-product-pair.md`, `R2-cos-synthesis.md` (5)
- `R3-<drone>.md` × 9
- `R4-orchestrator-action-plan.md`
- `R5-<drone>-signoff.md` × 9 — plus `R5-meridian-signoff.md` with `--with-legal`
- `FINAL-SHIPPING-DECISION.md` (only if no R5 blocks)
- `RUN.md` — the run's own instrument, four blocks: **CONTRACT** (spawn manifest, model
  per drone, files expected vs landed, rounds completed) / **FINDINGS** (id · drone ·
  claim · `path:line` or `unverified` · falsifiable check · disposition) / **SINGLETONS**
  (findings only one lens produced — the coverage evidence) / **OUTCOMES** (dispositions
  of the PRIOR run's R4 items, with commits). **R5 may not sign off without the OUTCOMES
  block filled against the previous run** — a review that can't say what happened to its
  last plan is recording actions, not outcomes.

Total: 36 files (38 with `--with-legal`), counting `R1-evidence-audit.md`. Wall-clock: 45-90 min depending on agent latency. The 36 files ARE the deliverable; the orchestrator's chat summary caps at 500 words (wall-clock, sign-off tally, the 3 shippable-now items, the top decision-needed, a pointer to FINAL-SHIPPING-DECISION.md).

---

## 6. Anti-patterns

1. **Don't let the orchestrator critique on the drones' behalf.** Drones have voice, taste, and named lines in the sand. The orchestrator synthesises — never substitutes.
2. **Don't run rounds sequentially when they could be parallel.** R1 = 9, R2 = 5, R3 = 9, R5 = 9 parallel. R4 is orchestrator-only.
3. **Don't merge drones to save tokens.** Nine distinct frames is the point.
4. **Don't skip R5** — the only round where the team commits collectively.
5. **Don't summarise R1s in the R2/R3 briefs.** Give the full files; compression = lossy convergence.
6. **Don't propose new features in the plan unless a drone surfaced it.** The team hardens what exists.
7. **Don't triage everything to Opus** (§3). Match the model to the lens's depth this round.
