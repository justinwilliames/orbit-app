#!/usr/bin/env bash
# turn-start.sh — Pulsar plumbing. Stamps when a turn starts, per session, so
# chime.sh can tell a long task from a quick reply and ring the right bell.
#
# Wired into both Claude Code and Codex as a UserPromptSubmit hook.

input=$(cat 2>/dev/null)
sid=$(printf '%s' "$input" | /usr/bin/jq -r '.session_id // "default"' 2>/dev/null)
[ -z "$sid" ] && sid="default"
mkdir -p "$HOME/.pulsar" 2>/dev/null
date +%s > "$HOME/.pulsar/.turn-$sid" 2>/dev/null

PULSAR_TOKEN_FILE="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
PULSAR_TOKEN="$(tr -d '\r\n' < "$PULSAR_TOKEN_FILE" 2>/dev/null || true)"
printf '%s' "$input" | curl -sf --max-time 1 -H "X-Pulsar-Token: $PULSAR_TOKEN" \
  -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:7865/session/start >/dev/null 2>&1 || true
exit 0
