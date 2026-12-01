#!/usr/bin/env bash
# Activity is independent of voice readiness. Never print payloads or tokens.
input=$(cat 2>/dev/null)
event=$(printf '%s' "$input" | /usr/bin/jq -r '.hook_event_name // ""' 2>/dev/null)
case "$event" in
  SessionStart|UserPromptSubmit) route=session/start ;;
  PreToolUse) route=tool/pre ;;
  PostToolUse|PostToolUseFailure) route=tool/post ;;
  PermissionRequest) route=session/permission ;;
  Notification) route=session/notification ;;
  Stop) route=session/stop ;;
  SessionEnd) route=session/end ;;
  *) exit 0 ;;
esac
token_file="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
token=$(tr -d '\r\n' < "$token_file" 2>/dev/null || true)
printf '%s' "$input" | curl -sf --max-time 1 -H "X-Pulsar-Token: $token" \
  -H 'Content-Type: application/json' --data-binary @- "${PULSAR_DAEMON_URL:-http://127.0.0.1:7865}/$route" >/dev/null 2>&1 || true
exit 0
