#!/usr/bin/env bash
# Forward the local completion signal independently of speech and mute.
input=$(cat 2>/dev/null)
PULSAR_TOKEN_FILE="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
PULSAR_TOKEN="$(tr -d '\r\n' < "$PULSAR_TOKEN_FILE" 2>/dev/null || true)"
printf '%s' "$input" | curl -sf --max-time 1 -H "X-Pulsar-Token: $PULSAR_TOKEN" \
  -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:7865/session/stop >/dev/null 2>&1 || true
exit 0
