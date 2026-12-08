#!/usr/bin/env bash
# Persona-review fixes: untagged voice lines are logged, cast errors are one clean line,
# the Fable ID is current, the stall gate rejects stale files, uninstall removes both
# delegation primers, and the Claude payload carries no second cast.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pulsar-persona-fixes.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  ok   $1"; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

echo "row 8: say.sh logs the agent, or untagged"
LOG="$TMP/say.log"
export PULSAR_SAY_LOG="$LOG" PULSAR_SPEAK_PORT=1
HOME="$TMP/home" bash "$ROOT/scripts/say.sh" "no tag line"            >/dev/null 2>&1
HOME="$TMP/home" bash "$ROOT/scripts/say.sh" "tagged" --agent nova     >/dev/null 2>&1
check "untagged line logs the word untagged" "[ \"\$(sed -n 1p '$LOG' | cut -f2)\" = untagged ]"
check "tagged line logs the drone"           "[ \"\$(sed -n 2p '$LOG' | cut -f2)\" = nova ]"
unset PULSAR_SAY_LOG PULSAR_SPEAK_PORT

echo "row 8: cast-data.py errors are one stderr line, exit 2"
export PULSAR_SETTINGS_JSON='{}'
mkdir -p "$TMP/c/scripts" && cp "$ROOT/scripts/cast-data.py" "$TMP/c/scripts/"
python3 "$TMP/c/scripts/cast-data.py" nova >"$TMP/o" 2>"$TMP/e"; rc=$?
check "missing cast: exit 2, one line, no traceback" "[ $rc = 2 ] && [ \"\$(wc -l <'$TMP/e' | tr -d ' ')\" = 1 ] && ! grep -q Traceback '$TMP/e'"
echo '{not json' > "$TMP/c/cast.json"
python3 "$TMP/c/scripts/cast-data.py" nova >"$TMP/o" 2>"$TMP/e"; rc=$?
check "bad JSON: exit 2, one line, no traceback"     "[ $rc = 2 ] && [ \"\$(wc -l <'$TMP/e' | tr -d ' ')\" = 1 ] && ! grep -q Traceback '$TMP/e'"
python3 "$ROOT/scripts/cast-data.py" nonesuch >"$TMP/o" 2>"$TMP/e"; rc=$?
check "unknown drone: exit 2, one line, no traceback" "[ $rc = 2 ] && [ \"\$(wc -l <'$TMP/e' | tr -d ' ')\" = 1 ] && ! grep -q Traceback '$TMP/e'"
python3 "$ROOT/scripts/cast-data.py" nova >"$TMP/o" 2>"$TMP/e"; rc=$?
check "valid drone still exits 0 with a voice block"  "[ $rc = 0 ] && [ -s '$TMP/o' ] && [ ! -s '$TMP/e' ]"
unset PULSAR_SETTINGS_JSON

echo "row 10: Fable ID"
check "policy.json says claude-fable-5-2"   "grep -q '\"model\": \"claude-fable-5-2\"' '$ROOT/skills/pulsar-delegation/policy.json'"
check "pulsar-spawn alias says claude-fable-5-2" "grep -q \"'fable': 'claude-fable-5-2'\" '$ROOT/scripts/pulsar-spawn'"
check "no claude-fable-5-1 left in the repo" "! grep -rIq 'claude-fable-5-1' '$ROOT' --exclude-dir=.git --exclude-dir=.build --exclude=test-persona-fixes.sh"

echo "row 13: drone-liveness.sh"
D="$ROOT/pulsar-team/scripts/drone-liveness.sh"
mkdir -p "$TMP/tasks"; : > "$TMP/tasks/live.output"
head -c 400 /dev/zero | tr '\0' x > "$TMP/stale.md"; touch -t 202511010000 "$TMP/stale.md"
head -c 400 /dev/zero | tr '\0' x > "$TMP/fresh.md"
printf 'live|live-drone|\nghost|ghost-drone|\nold|stale-drone|%s\nnew|fresh-drone|%s\n' "$TMP/none.md" "$TMP/fresh.md" > "$TMP/m"
printf 'oldx|stale-nolog|%s\n' "$TMP/stale.md" > "$TMP/m2"
WAVE=$(( $(date +%s) - 600 ))
bash "$D" "$TMP/tasks" 180 "$TMP/m2" "$WAVE" >"$TMP/o" 2>&1; rc=$?
check "stale output + no transcript: not done, STALLED (never started), exit 2" "grep -q 'STALLED (never started)' '$TMP/o' && ! grep -q 'done' '$TMP/o' && [ $rc = 2 ]"
bash "$D" "$TMP/tasks" 180 "$TMP/m" "$WAVE" >"$TMP/o" 2>&1
check "ghost drone reports STALLED (never started)" "grep -E '^ghost-drone' '$TMP/o' | grep -q 'STALLED (never started)'"
check "fresh output counts as done"                 "grep -E '^fresh-drone' '$TMP/o' | grep -q 'done'"
check "live transcript stays live"                  "grep -E '^live-drone' '$TMP/o' | grep -q 'live'"
bash "$D" "$TMP/tasks" 180 "$TMP/m2" >"$TMP/o" 2>&1; rc=$?
check "old call form (no wave start) still works: stale file counts as done" "grep -q 'done' '$TMP/o' && [ $rc = 0 ]"
bash "$D" "$TMP/tasks" 180 "$TMP/m2" soon >"$TMP/o" 2>&1; rc=$?
check "non-numeric wave start is rejected" "[ $rc = 64 ]"
cmp -s "$D" "$ROOT/macos/Pulsar/Sources/Resources/claude-integration/skills/pulsar-team/scripts/drone-liveness.sh" && ok "payload copy identical" || bad "payload copy identical"

echo "row 17: uninstall removes both primers, one cast"
H="$TMP/h/.claude"; mkdir -p "$H/skills/pulsar/scripts"
cp "$ROOT/scripts/uninstall-hooks.sh" "$ROOT/scripts/runtime-python.sh" "$H/skills/pulsar/scripts/"
python3 - "$H" <<'PY'
import json, sys
h = sys.argv[1]; s = h + '/skills/pulsar/scripts/'
cmd = lambda n: {'type': 'command', 'command': s + n}
json.dump({'hooks': {
  'SessionStart': [{'hooks': [cmd('intelligent-delegation-primer.sh'), {'type': 'command', 'command': '/mine/keep.sh'}]}],
  'SubagentStart': [{'hooks': [cmd('subagent-delegation-primer.sh'), cmd('subagent-start.sh')]}]}},
  open(h + '/settings.json', 'w'))
PY
HOME="$TMP/h" CLAUDE_SETTINGS="$H/settings.json" bash "$H/skills/pulsar/scripts/uninstall-hooks.sh" >/dev/null 2>&1
check "primers gone, user hook kept" "python3 -c \"import json; d=json.load(open('$H/settings.json')); c=[h['command'] for g in d['hooks']['SessionStart'] for h in g['hooks']]; assert c==['/mine/keep.sh'], c; assert 'SubagentStart' not in d['hooks']\""
check "Claude payload has no second cast.json" "[ ! -e '$ROOT/macos/Pulsar/Sources/Resources/claude-integration/cast.json' ]"
check "Resources/cast.json still present" "[ -s '$ROOT/macos/Pulsar/Sources/Resources/cast.json' ]"

echo "decide 2: a brief with no PERSONA line warns, never refuses"
mkdir -p "$TMP/pb"
printf 'TASK: do a thing\n' > "$TMP/pb/none.txt"
printf 'PERSONA: You are Nova.\nTASK: do a thing\n' > "$TMP/pb/with.txt"
spawn_err() { bash "$ROOT/scripts/pulsar-spawn" --name t --mission new --parent p --cwd /nonexistent-dir \
  --worktree no --brief-file "$1" 2>&1 >/dev/null; }
check "missing PERSONA: one warning line names it" "[ \"\$(spawn_err '$TMP/pb/none.txt' | grep -c 'warning: brief has no PERSONA: line')\" = 1 ]"
check "PERSONA present: no warning"                "! spawn_err '$TMP/pb/with.txt' | grep -q 'warning: brief has no PERSONA'"

echo "rows 11, 14, 15, 16 and decide 3: shipped skill text"
P="$ROOT/macos/Pulsar/Sources/Resources/claude-integration"
check "subagent-brief hard stops"      "grep -q 'never trigger an admin or permission prompt' '$P/skills/subagent-brief/SKILL.md'"
check "subagent-brief lists all drones" "for d in echo iris vector meridian; do grep -q \"| \\\`\$d\\\` |\" '$P/skills/subagent-brief/SKILL.md' || exit 1; done"
check "reconcile step in delegation"   "grep -q 'swap\$' '$ROOT/skills/pulsar-delegation/SKILL.md' || grep -q 'swap evidence' '$ROOT/skills/pulsar-delegation/SKILL.md'"
check "primer: nesting by default"     "grep -q 'No NESTING line: when the work divides, spawn 2 or 3 children' '$P/scripts/subagent-delegation-primer.sh'"
check "pulsar-team lean mode"          "grep -q '^## Lean mode' '$ROOT/pulsar-team/SKILL.md'"
check "pulsar-team: no dev-only paths" "! grep -n '~/code/pulsar/scripts\\|~/code/pulsar/pulsar-team/scripts' '$ROOT/pulsar-team/SKILL.md'"

echo "persona fixes: $pass passed, $fail failed"
[ "$fail" = 0 ]
