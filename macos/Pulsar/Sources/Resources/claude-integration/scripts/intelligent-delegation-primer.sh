#!/bin/bash
# intelligent-delegation-primer — SessionStart hook (startup, resume, clear, compact).
# Puts a short core of the delegation triage from Orbit's built-in
# intelligent-delegation skill into every new session, so the session runs
# under the triage from turn 1. The full protocol loads on demand through
# Skill(intelligent-delegation).
#
# Reads ONLY the built-in copy that Orbit installs beside this script
# (<claude dir>/skills/pulsar/builtin/intelligent-delegation/SKILL.md), never a
# user's own skill of the same name. Fails open: any problem -> exit 0 with no
# output, and the session starts normally.
#
# CONTEXT BUDGET: this text rides in every session. Startup carries the question
# titles (read from the built-in skill), a one-paragraph rule and a pointer;
# source=compact carries one line. scripts/test-hook-budget.sh enforces both.
# Set ORBIT_PRIMER_TRACE=1 to print the path read to stderr.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="$SCRIPT_DIR/../builtin/intelligent-delegation/SKILL.md"
MAX=1500
[ -r "$SKILL" ] || exit 0
command -v jq >/dev/null || exit 0
[ "${ORBIT_PRIMER_TRACE:-}" = "1" ] && echo "intelligent-delegation-primer: read $SKILL" >&2
input=$(cat 2>/dev/null)
source=$(printf '%s' "$input" | jq -r '.source // "startup"' 2>/dev/null)

if [ "$source" = "compact" ]; then
  ctx="[intelligent-delegation] Context just compressed: re-triage pending work now and fan out divisible work. Full protocol: Skill(intelligent-delegation)."
else
  # The seven question titles, from the built-in skill's own list.
  questions=$(awk '/^\*\*The seven questions:\*\*/{f=1; next} f && /^\*\*The decision rule:\*\*/{exit} f' "$SKILL" \
    | grep -oE '^[0-9]\. \*\*[^*]+\*\*' | tr '\n' ' ' | sed 's/ $//')
  [ -n "$questions" ] || exit 0
  ctx="[intelligent-delegation — ACTIVE for this entire session]
Triage the first non-trivial request and every added scope BEFORE reading files. State the call in one line (exempt from terse styles): \`Delegation triage: fan-out — 3 chunks.\`
The seven questions: $questions
Decision rule: Any of 1–4 yes → delegate, siblings in ONE message; divisible chunk → NESTING grant. 5 yes → fresh large-context delegate. 1–5 no → lighter-tier sub-agent, or stay in-session if deep reasoning is needed.
Default is FAN-OUT, not serial. Working serially on divisible work needs a stated reason. Skip only for chat, one-line edits, one-read lookups, status.
Re-triage when:
- scope added, topic pivot
- Context just compressed
- about to read a 3rd file
Full protocol: Skill(intelligent-delegation). Every sub-agent brief carries a NESTING line."
fi

# Hard cap, belt and braces.
ctx=${ctx:0:$MAX}

jq -n --arg ctx "$ctx" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$ctx}}'
