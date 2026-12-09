# Named failure modes

Reference for the `subagent-brief` skill (`SKILL.md` beside this folder). Read it when a sub-agent's report looks off, or when you review a brief.
The core file wins if the two ever disagree.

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
