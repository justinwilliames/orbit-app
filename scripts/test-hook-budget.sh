#!/bin/bash
# test-hook-budget.sh — context budget for the hooks Orbit installs.
#
# SessionStart and SubagentStart text rides in every session, so it has a budget:
#   startup (seat, worst case)       voice + delegation primer < 3,000 bytes
#   compact re-prime (seat and other) voice + delegation primer < 1,000 bytes
#   every hook                        < 10,000 bytes (Claude Code's additionalContext cap)
#   UserPromptSubmit (turn-start.sh)  prints nothing
# It also fails when a rule the hooks must carry goes missing.
#
# Offline: a fake curl stands in for the Pulsar daemon, and HOME is a temp folder.
# Never touches the live app's port or the user's ~/.claude.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RES="$ROOT/macos/Pulsar/Sources/Resources"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
H="$TMP/home"; P="$H/.claude/skills/pulsar"
mkdir -p "$P/builtin" "$H/.pulsar" "$TMP/bin"
cp -R "$RES/claude-integration/." "$P/"
cp "$RES/cast.json" "$P/cast.json"
for d in "$RES/claude-integration/skills/"*/; do cp -R "$d" "$P/builtin/$(basename "$d")"; done
echo '{"chiefOfStaffSessionId":"seat-1"}' > "$H/.claude/command-centre.json"
cat > "$TMP/bin/curl" <<'CURL'
#!/bin/bash
[ "${FAKE_DAEMON:-up}" = "down" ] && exit 7
for a in "$@"; do url="$a"; done
case "$url" in
  */settings) s="${FAKE_SETTINGS:-}"; [ -n "$s" ] || s='{}'; printf '%s' "$s" ;;
  *) printf '{}' ;;
esac
CURL
chmod +x "$TMP/bin/curl"

fail=0
pass() { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }
# run <script> <json input>: prints the additionalContext
run() {
  printf '%s' "$2" | env -i PATH="$TMP/bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" HOME="$H" \
    FAKE_DAEMON="${FAKE_DAEMON:-up}" FAKE_SETTINGS="${FAKE_SETTINGS:-}" \
    bash "$P/scripts/$1" 2>/dev/null | /usr/bin/jq -r '.hookSpecificOutput.additionalContext // empty'
}
bytes() { printf '%s' "$1" | wc -c | tr -d ' '; }
has() { case "$2" in *"$3"*) pass "$1";; *) bad "$1 (missing: $3)";; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1 (found: $3)";; *) pass "$1";; esac; }
under() { if [ "$2" -lt "$3" ]; then pass "$1 ($2 < $3)"; else bad "$1 ($2 >= $3)"; fi; }
inp() { printf '{"hook_event_name":"SessionStart","source":"%s","session_id":"%s"}' "$1" "$2"; }

# Budgets, personas on, polite.
for src in startup resume clear compact; do
  for sid in seat-1 other-9; do
    v=$(run session-start-voice.sh "$(inp $src $sid)"); d=$(run intelligent-delegation-primer.sh "$(inp $src $sid)")
    t=$(( $(bytes "$v") + $(bytes "$d") ))
    if [ "$src" = compact ]; then under "compact/$sid total" "$t" 1000; else under "$src/$sid total" "$t" 3000; fi
  done
done

seat=$(run session-start-voice.sh "$(inp startup seat-1)")
for s in "Sub-agent-first" "Agent tool" "worktree isolation" "pulsar-spawn" "only for a long-lived owner the user approves once" \
         "Never start_session over Remote Control" "never a raw claude -p" "Never tell the user to go to another session" \
         "Live outward steps" "on the user direct ask there" "You are the Pulsar seat" "ORCHESTRATOR.md" "after every compaction" \
         "Voice is ACTIVE" "say.sh" "200 characters" "cast-data.py <your drone>" "--names" "verbatim in the spawn prompt" \
         "POLITE" "Never introduce yourself" "no emoji" "Respect mute" "stay silent if say.sh fails"; do
  has "startup seat: $s" "$seat" "$s"
done
other=$(run session-start-voice.sh "$(inp startup other-9)")
hasnt "startup other: no seat note" "$other" "You are the Pulsar seat"
has "startup other: sub-agent-first" "$other" "Sub-agent-first"
bio=$(/usr/bin/jq -r '.drones.nova.personality.bio' "$P/cast.json")
hasnt "startup: no cast personality block inline" "$seat" "${bio:0:60}"

cseat=$(run session-start-voice.sh "$(inp compact seat-1)")
for s in "re-read" "ORCHESTRATOR.md" "Never start_session over Remote Control" "never a raw claude -p" "pulsar-spawn only" \
         "Live outward steps" "say.sh" "200-character cap" "cast-data.py <drone>"; do
  has "compact seat: $s" "$cseat" "$s"
done
cother=$(run session-start-voice.sh "$(inp compact other-9)")
hasnt "compact other: no seat note" "$cother" "ORCHESTRATOR.md"

prim=$(run intelligent-delegation-primer.sh "$(inp startup seat-1)")
for s in "1. **Scope**" "4. **Parallelism**" "7. **Nesting**" "Default is FAN-OUT, not serial" "needs a stated reason" \
         "Any of 1–4 yes" "Re-triage when:" "- Context just compressed" "Skill(intelligent-delegation)" "NESTING line"; do
  has "primer: $s" "$prim" "$s"
done
cprim=$(run intelligent-delegation-primer.sh "$(inp compact seat-1)")
has "primer compact: one line" "$cprim" "Skill(intelligent-delegation)"
under "primer compact lines" "$(printf '%s\n' "$cprim" | wc -l | tr -d ' ')" 2

# Register, personas off, muted, daemon down.
pm=$(FAKE_SETTINGS='{"expletives_enabled":true}' run session-start-voice.sh "$(inp startup other-9)")
has "expletives on: register" "$pm" "POTTY MOUTH"
cpm=$(FAKE_SETTINGS='{"expletives_enabled":true}' run session-start-voice.sh "$(inp compact other-9)")
has "expletives on: compact register" "$cpm" "POTTY MOUTH"
off=$(FAKE_SETTINGS='{"personas_enabled":false}' run session-start-voice.sh "$(inp startup other-9)")
has "personas off: role titles" "$off" "Use plain role titles only"
has "personas off: 200 cap" "$off" "200 characters"
hasnt "personas off: no persona register" "$off" "No drone borrows"
muted=$(FAKE_SETTINGS='{"muted":true}' run session-start-voice.sh "$(inp startup seat-1)")
hasnt "muted: no voice directive" "$muted" "say.sh"
has "muted: seat note kept" "$muted" "ORCHESTRATOR.md"
down=$(FAKE_DAEMON=down run session-start-voice.sh "$(inp startup seat-1)")
hasnt "daemon down: no voice directive" "$down" "say.sh"
has "daemon down: seat note kept" "$down" "after every compaction"

# Per-hook cap, SubagentStart, UserPromptSubmit.
for v in "$seat" "$prim" "$pm" "$off"; do under "hook under 10,000" "$(bytes "$v")" 10000; done
sub=$(run subagent-delegation-primer.sh '{"hook_event_name":"SubagentStart","session_id":"seat-1"}')
under "SubagentStart primer" "$(bytes "$sub")" 1000
# SubagentStart voice directive (subagent-start.sh). Sub-agents never see
# SessionStart, so this is the only way they learn to speak. It must reach them
# when voice is on, and stay silent when muted, scoped out or the app is down.
sin() { printf '{"hook_event_name":"SubagentStart","session_id":"%s","agent_id":"a-%s","agent_type":"%s"}' "$1" "$1" "$2"; }
sv=$(run subagent-start.sh "$(sin other-9 Explore)")
for s in "say.sh --agent voyager" "accept the task" "milestone or surprise" "every few minutes" "when you finish" \
         "200 characters" "No member, client or personal data" "Polite" "If say.sh fails, carry on"; do
  has "subagent voice: $s" "$sv" "$s"
done
under "subagent voice size" "$(bytes "$sv")" 1000
sg=$(run subagent-start.sh "$(sin other-9 general-purpose)")
has "subagent voice: generic agent speaks as atlas" "$sg" "--agent atlas"
sm=$(FAKE_SETTINGS='{"muted":true}' run subagent-start.sh "$(sin other-9 Explore)")
hasnt "subagent muted: no voice directive" "$sm" "say.sh"
sx=$(FAKE_SETTINGS='{"voices":"mute"}' run subagent-start.sh "$(sin other-9 Explore)")
hasnt "subagent scope mute: no voice directive" "$sx" "say.sh"
so=$(FAKE_SETTINGS='{"voices":"orchestrator"}' run subagent-start.sh "$(sin other-9 Explore)")
hasnt "subagent scope Pulsar-only, other session: no directive" "$so" "say.sh"
ss=$(FAKE_SETTINGS='{"voices":"orchestrator"}' run subagent-start.sh "$(sin seat-1 Explore)")
has "subagent scope Pulsar-only, seat's own sub-agent: directive" "$ss" "say.sh --agent voyager"
sd=$(FAKE_DAEMON=down run subagent-start.sh "$(sin other-9 Explore)")
hasnt "subagent daemon down: no voice directive" "$sd" "say.sh"
sp=$(FAKE_SETTINGS='{"personas_enabled":false}' run subagent-start.sh "$(sin other-9 Explore)")
has "subagent personas off: plain role" "$sp" "Plain role title only"
for i in 1 2; do
  u=$(printf '{"hook_event_name":"UserPromptSubmit","session_id":"seat-1","prompt":"hi"}' \
      | env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$H" bash "$P/scripts/turn-start.sh" 2>/dev/null | wc -c | tr -d ' ')
  [ "$u" = 0 ] && pass "turn-start prompt $i prints nothing" || bad "turn-start prompt $i printed $u bytes"
done

# The source and payload copies must match, or the budget measured here is not what ships.
for f in session-start-voice.sh intelligent-delegation-primer.sh subagent-delegation-primer.sh turn-start.sh subagent-start.sh; do
  cmp -s "$ROOT/scripts/$f" "$RES/claude-integration/scripts/$f" && pass "payload copy: $f" || bad "payload copy differs: $f"
done

[ "$fail" = 0 ] && echo "hook budget: all checks passed" || { echo "hook budget: FAILED"; exit 1; }
