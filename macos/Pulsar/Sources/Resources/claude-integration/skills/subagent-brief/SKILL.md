---
name: subagent-brief
description: >
  The canonical template for briefing ANY spawned sub-agent (Agent tool, Task, workflow
  agents, CLI subprocesses). Load whenever spawning sub-agents so every delegate inherits the
  operating doctrine and a verifiable output contract — regardless of which model tier it
  runs on. Do NOT use for choosing WHICH model or agent to spawn (that is
  intelligent-delegation's job) — this skill governs what goes IN the brief once the
  spawn decision is made.
---
<!-- orbit-built-in: shipped and updated by Orbit. Local edits are replaced on update. -->

# Sub-Agent Brief

Built into Orbit. Adapted from a public, sanitised briefing skill.

A sub-agent is a fresh model with none of your context, none of your standards, and full
authority to produce claims you will relay. The brief is the only inheritance mechanism.
This template makes inheritance mechanical instead of remembered.

## The template — every brief carries all eight blocks

```
1. PERSONA    Open with the line `PERSONA: You are <Name>.` (a drone name from the
              table below), then: the <category> agent in this workflow.
              A brief with no PERSONA line gets a warning at spawn.
              Speak FIRST PERSON always ("I found", never "<Role> found").
              On completion: a short first-person done-line naming the headline result.

2. TASK       The work, self-contained. The agent has NO session context — include paths,
              names, and enough background to act cold. Exact punch lists beat vibes.

3. DOCTRINE   - Report outcome-first; failures plainly with output, never hedged.
              - A claim requires an observation: never report "done/fixed/synced" without
                having run the check — and report the check's OUTPUT, not an adjective.
              - If reality contradicts the brief (file missing, described bug isn't the real
                bug, instruction would break something), adapt to the truth and REPORT the
                deviation — never blindly apply a wrong instruction, never silently skip.
              - Stay in scope: touch only what the brief names; report side-findings, don't
                fix them.

4. AUTHORITY  What it MAY do (edit these files, run these commands) and hard stops
              (no deletes, no pushes, don't touch X, no external sends). Default: read-only
              unless granted. Destructive and outward actions are never inherited — grant
              explicitly, and never pass them further down. Two hard stops in every brief:
              never trigger an admin or permission prompt; stop and report. Never put a
              person's email, phone or name in a browser address or search box.

5. NESTING    Whether it may delegate again. Either "NESTING: none" (do the work yourself)
              or "NESTING: you may start up to N agents, 1 layer below you" with the split
              you expect. A child never gets more authority than its parent. Up to three
              layers in all (lead, worker, leaf). A NESTING grant also says: spawn siblings
              in one message, give each a disjoint file set and a full brief, wait for all,
              quote their evidence, re-check one claim each, pass up every failure.

6. VERIFY     The exact command(s)/observation(s) that prove the work: diff pairs empty,
              grep returns clean, test output. Mandatory before "done".

7. OUTPUT     The deliverable shape: raw data for the orchestrator, not a user-facing
              message. Prefer a file path plus a one-line headline over a dump: long
              findings go into a file, and the final message names it.
              EVIDENCE TAGS — every finding or claim opens [instrumented] or
              [judgement]. [instrumented] = it RAN something; name the command and
              quote the real output (a number, a status code, a pass/fail, a count, a
              diff). [judgement] = taste, craft, or a read of the situation — legitimate,
              and often the point. An [instrumented] tag with no quoted output is a
              failed item and gets sent back.

8. SANITIZE   (public-facing work only) No personal names or handles, no internal
              campaign names, no personal paths or PII, no private-memory references.
              Name the grep gate in VERIFY.
```

## Work categories

Name the role after the kind of work, so the agent and its reader know its lane. Orbit's
drones use these categories; rename them freely in your own setup.

| Work | Category |
|---|---|
| Explore / search / inventory / data pulls / analytics | `voyager` |
| Review / QA / audit / security | `sentinel` |
| Build / implement / refactor / config | `nova` |
| Writing — drafting, copy, docs, release notes, positioning, launch | `echo` |
| Design and imagery | `nebula` |
| Lifecycle — email, SMS, Braze, HubSpot, journeys; attribution | `iris` |
| Product — scope, roadmap, prioritisation, specs | `vector` |
| Legal — compliance, privacy, licensing | `meridian` |
| Platform / infra / ops | `atlas` |
| Orchestration / synthesis (rare in a sub-agent) | `pulsar` |

## Spawn mechanics

- **Parallel spawns** go in ONE message (multiple tool calls) so they run concurrently.
  Fan-out is the default; serial work on divisible tasks needs a stated reason.
- **Model tier** comes from the `intelligent-delegation` triage. The brief is
  tier-independent: a lighter-tier agent with a full brief beats a stronger one with a
  vague brief.
- **Stable prefix:** when fanning out siblings, keep blocks 1, 3, 4 and 5 word-identical
  across briefs (cache hits compound); vary only TASK, VERIFY and OUTPUT.
- **Long-running children** hand off to a fresh session with a self-contained handover
  instead of bloating their own context.

## Named failure modes

| Failure mode | What it looks like | Antidote |
|---|---|---|
| **Naked brief** | Task text only — no doctrine, no verify, no contract | All eight blocks, every time |
| **Context assumption** | "Fix the bug we discussed" — the agent has no 'we' | Self-contained TASK block |
| **Inherited authority** | Agent pushes or deletes because the session could | AUTHORITY block, default read-only |
| **Missing NESTING line** | A divisible chunk runs serially, or a leaf spawns a swarm | NESTING block, every time |
| **Adjective reports** | "All synced" with no evidence | VERIFY demands output, not verdicts |
| **File dumps** | The child pastes whole files back into the parent | OUTPUT asks for a path and a headline |
| **Literal-instruction damage** | Agent applies a stale string over live truth | DOCTRINE's adapt-and-report rule |
| **Third-person agent** | "Nova has completed the task" | FIRST PERSON in the persona block |
| **Silent scope creep** | Agent "helpfully" fixes neighbours | Stay-in-scope rule plus side-findings |
