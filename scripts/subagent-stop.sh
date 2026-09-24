#!/usr/bin/env bash
# subagent-stop.sh — Pulsar plumbing. Fires when a Claude Code sub-agent
# finishes (SubagentStop hook). Tells the app to fade the corresponding drone
# out by POSTing {agent_id} to /subagent/stop.
#
# It does NOT speak a canned "<Name>, done." line — agents report their own
# completion bespoke. This hook only clears drone PRESENCE.
#
# Claude Code passes hook JSON on STDIN. We parse with python3 (no jq).
# Best-effort: NEVER blocks Claude Code (always exits 0), but the stop POST is
# retried up to 3 times, and a total failure is logged (not silently dropped) —
# a swallowed stop is the root of "ghost drones" that never fade out.

set -euo pipefail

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


SPEAK_PORT="${SPEAK_PORT:-7865}"
DAEMON="http://127.0.0.1:$SPEAK_PORT"
FAIL_LOG="${PULSAR_HOOK_LOG:-$HOME/.pulsar/hook-failures.log}"

input=$(cat 2>/dev/null || true)

BODY=$(printf '%s' "$input" | AGENT_ID_FALLBACK="$(uuidgen 2>/dev/null || true)" python3 -c '
import json, os, sys

try:
    d = json.load(sys.stdin)
except Exception:
    d = {}

# agent_id: prefer the real per-agent id. NEVER fall back to session_id — two
# siblings share one session_id, so a session_id-keyed stop would evict BOTH
# drones (one sibling finishing kills the other). A generated uuid can never
# collide: worst case the stop no-ops (the staleness sweep is the backstop),
# which is strictly safer than a shared-id double-eviction.
agent_id = str(d.get("agent_id") or d.get("agentId") or os.environ.get("AGENT_ID_FALLBACK") or "").strip()
print(json.dumps({"agent_id": agent_id}))
' 2>/dev/null || true)

[ -z "$BODY" ] && exit 0

AGENT_ID=$(printf '%s' "$BODY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("agent_id",""))' 2>/dev/null || true)
[ -z "$AGENT_ID" ] && exit 0

# Clear the drone (orbit/swarm presence). NO say.sh call — the agent reports
# its own completion. Retry up to 3 times with a short back-off so a momentary
# hiccup under load doesn't leave a ghost drone stuck in orbit. Best-effort:
# on total failure we LOG (never block Claude Code, but no longer silent).
ok=0
for attempt in 1 2 3; do
  if pulsar_curl -sf --max-time 4 -X POST -H "Content-Type: application/json" \
       -d "$BODY" "$DAEMON/subagent/stop" >/dev/null 2>&1; then
    ok=1
    break
  fi
  [ "$attempt" -lt 3 ] && sleep 0.3 2>/dev/null || sleep 1 2>/dev/null || true
done

if [ "$ok" -ne 1 ]; then
  { mkdir -p "$(dirname "$FAIL_LOG")" 2>/dev/null || true
    ts=$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)
    printf '%s subagent-stop FAILED after 3 attempts for %s\n' "$ts" "$BODY" \
      >> "$FAIL_LOG"
  } 2>/dev/null || true
fi
exit 0
