#!/usr/bin/env bash
# session-start-voice.sh — Claude Code SessionStart hook.
#
# Makes the spoken voice MODEL-SIDE and reliable for any install, without
# depending on the user's personal CLAUDE.md or on the skill auto-surfacing.
#
# When the Pulsar daemon is up, it injects a directive (via the SessionStart
# `additionalContext` channel) telling eligible agents to compose a fresh
# say.sh line about their current work. The model is already generating text,
# so composing a line adds no latency and no API key — it rides the user's
# existing Claude Code session.
#
# App-gated: when the daemon is down (or muted), this injects NOTHING. Fast and
# silent on failure so it can't slow session start.

set -e
input=$(cat 2>/dev/null)
printf '%s' "$input" | bash "$(dirname "$0")/live-hook.sh"

# --- Pulsar daemon auth ------------------------------------------------------
# The app mints a random token into ~/.pulsar/daemon-token (0600) when it starts
# and requires it in the X-Pulsar-Token header on every route except GET /health.
# GRACEFUL FIRST RUN: if the file is absent (app never launched yet) we send NO
# header at all — the daemon only enforces once it has a token, so a token-less
# client still works in that window instead of hard-failing with 401.
PULSAR_TOKEN_FILE="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
PULSAR_TOKEN=""
if [ -r "$PULSAR_TOKEN_FILE" ]; then
  PULSAR_TOKEN="$(tr -d '\r\n' < "$PULSAR_TOKEN_FILE" 2>/dev/null || echo "")"
fi
pulsar_curl() {
  if [ -n "$PULSAR_TOKEN" ]; then
    curl -H "X-Pulsar-Token: $PULSAR_TOKEN" "$@"
  else
    curl "$@"
  fi
}
# ----------------------------------------------------------------------------


DAEMON="http://127.0.0.1:7865"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SAY="$SCRIPT_DIR/say.sh"
. "$SCRIPT_DIR/runtime-python.sh"
. "$SCRIPT_DIR/session-ref.sh"

# --- Orchestrator rules ------------------------------------------------------
# The Orchestrator seat loads ORCHESTRATOR.md (installed beside this skill) on
# every start, whether or not the app is running or muted. The seat is the
# session named in ~/.claude/command-centre.json (chiefOfStaffSessionId), or any
# session started with PULSAR_SEAT=orchestrator (for example a headless CLI seat).
ORCH_FILE="$(cd "$SCRIPT_DIR/.." && pwd)/ORCHESTRATOR.md"
ORCH_NOTE="Sub-agent-first: the Orchestrator delegates by default as its own sub-agents with the Agent tool; use worktree isolation when work ends in a branch or PR. Pulsar-spawn is only for a long-lived owner the user approves once (a build or all-day campaign). To start a session, always use pulsar-spawn (~/.claude/skills/pulsar/scripts/pulsar-spawn). Never start_session over Remote Control, never a raw claude -p. Never tell the user to go to another session to type, approve or check anything; bring previews, questions and results back into the Orchestrator chat. Live outward steps (sends, CRM writes) happen in the Orchestrator own session on the user direct ask there."
if [ -r "$ORCH_FILE" ]; then
  _seat="$(/usr/bin/jq -r '.chiefOfStaffSessionId // ""' "$HOME/.claude/command-centre.json" 2>/dev/null || true)"
  _seat="${_seat#local_}"
  _ref="$(pulsar_session_ref "$input")"
  _ref="${_ref#local_}"
  if [ "${PULSAR_SEAT:-}" = "orchestrator" ] || { [ -n "$_seat" ] && [ "$_seat" = "$_ref" ]; }; then
    _version="$(grep -m1 '^Version:' "$ORCH_FILE" 2>/dev/null | sed 's/^Version: *//' || true)"
    ORCH_NOTE="$ORCH_NOTE You are the Pulsar Orchestrator seat. Read ${ORCH_FILE} (version ${_version:-unknown}) now, and again after every compaction, and follow it. Its rules override your defaults; the user's explicit instructions override it."
  fi
fi
# Emit the collected context (Orchestrator note, then any voice directive) and stop.
emit() {
  local text="$ORCH_NOTE"
  if [ -n "${1:-}" ]; then text="${text:+$text

}$1"; fi
  [ -z "$text" ] && exit 0
  printf '%s' "$text" | /usr/bin/jq -Rsc \
    '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: .}}'
  exit 0
}
# ----------------------------------------------------------------------------

# Daemon up? If not, stay dormant — emit nothing.
#
# BOOT-RACE GUARD: after a reboot, Claude Code sessions can start BEFORE launchd
# finishes bringing the Pulsar daemon up. A single probe would lose that race and
# mark the whole session voice-dormant even though the daemon lands a second later.
# So poll briefly (~5s) for it to come up. This is CHEAP when the daemon is down
# for real (a refused localhost connection fails instantly, so each miss costs only
# the 0.5s sleep) and INSTANT when it's already up (first probe wins) — it only
# ever waits during the narrow post-boot window.
_up=""
for _ in $(seq 1 10); do
  if pulsar_curl -sf --connect-timeout 1 "$DAEMON/health" >/dev/null 2>&1; then _up=1; break; fi
  sleep 0.5
done
[ -z "$_up" ] && emit

printf '%s' "$input" | pulsar_curl -sf --max-time 1 -H 'Content-Type: application/json' --data-binary @- "$DAEMON/session/start" >/dev/null 2>&1 || true

# One settings fetch; parse everything from it.
SETTINGS=$(pulsar_curl -sf --connect-timeout 1 "$DAEMON/settings" 2>/dev/null || echo "{}")

MUTED=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .muted then "true" else "false" end' 2>/dev/null || echo "false")
[ "$MUTED" = "true" ] && emit

EXPLETIVES=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .expletives_enabled then "true" else "false" end' 2>/dev/null || echo "false")

if [ "$EXPLETIVES" = "true" ]; then
  REGISTER_NOTE="POTTY MOUTH: uncensored vocabulary; keep the speaker's cast personality."
else
  REGISTER_NOTE="POLITE: no profanity; keep the speaker's cast personality."
fi

CAST_PERSONALITIES=$(PULSAR_SETTINGS_JSON="$SETTINGS" python3 "$SCRIPT_DIR/cast-data.py" --all) || emit

PERSONAS=$(printf '%s' "$SETTINGS" | /usr/bin/jq -r 'if .personas_enabled == false then "false" else "true" end')
if [ "$PERSONAS" = "false" ]; then
  DIRECTIVE="Voice is active this session. At the end of an eligible turn, compose one factual line about the current work and call:
  ${SAY} \"<fresh factual update>\"
Use plain role titles only. Do not use character names, persona voices, jokes, references or catchphrases. Include the role instructions below in every spawn prompt. Category ids in --agent are routing metadata only; never say them aloud. The daemon uses the default voice for every role. Subtitles must match the spoken line. Respect mute and enqueue instead of talking over a playing line. Stay silent if say.sh fails.
${CAST_PERSONALITIES}"
else
DIRECTIVE="Voice is ACTIVE this session — the Pulsar app is running. At the end of each eligible assistant turn, compose a line about what actually happened and call:
  ${SAY} \"<fresh line about current work>\"
Every spoken line is freshly written by the agent about its current work, with no canned pools or stock fallback. There is no length cap beyond say.sh's existing 200-character hard cap, which the agent bar relies on. Seats are never announced; never speak a seat title or a title followed by a completion announcement. Voices follow the user’s Pulsar setting: All sessions by default, Orchestrator only, or Mute. No seat is special-cased for playback. Session titles are plain words: no emoji or emoji prefixes. Each drone speaks in its own register. Write in first person about the work, never introduce yourself. Pulsar is warm, encouraging and lightly funny. Each drone uses the cast personality below: preamble, bio, talk, humour and examples. Include the matching block verbatim in every drone seat/spawn prompt.
${CAST_PERSONALITIES} No drone borrows another's register. Make a reference only when this work earns it; most lines make none. Never reuse a joke from earlier in the session. ${REGISTER_NOTE} Do not talk over a playing line. Respect mute, and stay silent if say.sh fails."

fi

# Emit as SessionStart additionalContext (JSON on stdout). emit() passes the text
# via stdin so multi-line text with quotes can't be mangled by the shell.
emit "$DIRECTIVE"
