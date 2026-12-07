#!/bin/bash
# intelligent-delegation-primer — SessionStart hook (startup, resume, clear, compact).
# Injects the triage protocol from Orbit's built-in intelligent-delegation skill
# into every new session, so the session runs under the delegation triage from
# turn 1 without waiting for a Skill invocation.
#
# Reads ONLY the built-in copy that Orbit installs beside this script
# (<claude dir>/skills/pulsar/builtin/intelligent-delegation/SKILL.md), never a
# user's own skill of the same name. Fails open: any problem -> exit 0 with no
# output, and the session starts normally.
#
# SIZE BUDGET: Claude Code caps hook additionalContext at 10,000 chars; over the
# cap the model sees only a short preview. Extract only the questions, the
# decision rule and the re-triage trigger names, and hard-cap at MAX chars.
# Set ORBIT_PRIMER_TRACE=1 to print the path read to stderr.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="$SCRIPT_DIR/../builtin/intelligent-delegation/SKILL.md"
MAX=8000
[ -r "$SKILL" ] || exit 0
command -v jq >/dev/null || exit 0
[ "${ORBIT_PRIMER_TRACE:-}" = "1" ] && echo "intelligent-delegation-primer: read $SKILL" >&2

# The seven questions, verbatim from the built-in skill.
questions=$(awk '/^\*\*The seven questions:\*\*/{f=1; next} f && /^\*\*The decision rule:\*\*/{exit} f' "$SKILL" | sed '/^$/d' | head -n 14)
[ -n "$questions" ] || exit 0

# The decision rule, verbatim.
rule=$(awk '/^\*\*The decision rule:\*\*/{f=1; next} f && /^\*\*/{exit} f' "$SKILL" | sed '/^$/d' | head -n 12)
[ -n "$rule" ] || exit 0

# Re-triage trigger names only: first column of the table.
triggers=$(awk '/^## Re-triage triggers/{f=1} f && /^## /&&!/^## Re-triage/{exit} f' "$SKILL" \
  | awk -F'|' '/^\| / && $2 !~ /Trigger|---/ {gsub(/^ +| +$/,"",$2); print "- " $2}' | head -n 14)

ctx="[intelligent-delegation — ACTIVE for this entire session]
Standing order: run this triage on the FIRST non-trivial request and on EVERY scope-adding follow-up, BEFORE reading files or implementing. State the call in ONE line, e.g. \`Delegation triage: in-session — single-file fix, reasoning needed here.\` or \`Delegation triage: fan-out — 3 independent chunks.\` This line is exempt from any terse-output style.

The seven questions:
$questions

Default is FAN-OUT, not serial. If 2+ parts can run independently, run them at the same time. Working serially on divisible work needs a stated reason. This holds in side sessions and in sessions started by another session, not only the top seat.

Decision rule:
$rule
Skip triage ONLY for: conversation, single-line edits, one-read lookups, status questions. Unsure → triage.

Re-triage when:
${triggers:-- scope added, topic pivot, replicated work, surprise surface, context compressed, about to read a 3rd file}

When triage says DELEGATE, invoke Skill(skill=\"intelligent-delegation\") for the full protocol. Brief every sub-agent with the subagent-brief skill, with a NESTING line in every brief. Children hand back a file path and a one-line headline, not dumps. Past ~75% context, hand off to a fresh session instead of bloating this one."

# Hard cap, belt and braces.
ctx=${ctx:0:$MAX}

jq -n --arg ctx "$ctx" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$ctx}}'
