#!/usr/bin/env bash
# Usage: codex.sh brief.md [codex exec options...]
# Pass CLAUDE_CODE_SESSION_ID from the launching session. The brief's first line
# is the lane's visible name; its contents go to Codex over stdin, not ps args.
set -uo pipefail
brief=${1:?Usage: codex.sh brief.md [codex exec options...]}
shift
[ -r "$brief" ] || { echo 'Cannot read Codex brief' >&2; exit 2; }
name=$(head -n 1 "$brief" | cut -c 1-160)
export PULSAR_CODEX_NAME="${name// /_}"
parent=${PULSAR_PARENT_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-${CLAUDE_CODE_HOST_SESSION_ID:-}}}
worker="${PULSAR_CODEX_WORKER_ID:-worker-$(uuidgen | tr '[:upper:]' '[:lower:]')}"
export PULSAR_CODEX_WORKER_ID="$worker"
token_file="${PULSAR_TOKEN_FILE:-$HOME/.pulsar/daemon-token}"
token=$(tr -d '\r\n' < "$token_file" 2>/dev/null || true)
notify() {
  [ -n "$parent" ] || return 0
  /usr/bin/jq -n --arg parent "$parent" --arg worker "$worker" --arg title "$name" \
    '{session_id:$parent,worker_id:$worker,title:$title}' | \
    curl -sf --max-time 1 -H "X-Pulsar-Token: $token" -H 'Content-Type: application/json' \
    --data-binary @- "${PULSAR_DAEMON_URL:-http://127.0.0.1:7865}/worker/$1" >/dev/null 2>&1 || true
}
trap 'notify stop' EXIT
notify start
# Port of intelligent-delegation's installed/login/model preflight and Claude bridge.
. "$(dirname "$0")/codex_bridge.sh"
model=""; effort=medium; sandbox=workspace-write; oss=0
previous=""
for argument in "$@"; do
  case "$previous" in
    -m|--model) model="$argument" ;;
    -s|--sandbox) sandbox="$argument" ;;
    -c) case "$argument" in model_reasoning_effort=*) effort=${argument#*=}; effort=$(printf '%s' "$effort" | tr -d '"') ;; esac ;;
  esac
  [ "$argument" != --oss ] || oss=1
  previous="$argument"
done
if [ "$oss" = 0 ]; then
  codex_bridge_preflight "$model"
  if [ "$CODEX_BRIDGE_OK" != 1 ]; then
    claude_bin=$(codex_bridge_find_claude)
    [ -n "$claude_bin" ] || { echo 'Connect Claude Code or Codex in its own tool.' >&2; exit 1; }
    lane=impl
    case "$model:$effort" in *astra*|*:high|*:xhigh) lane=review ;; esac
    cmodel=$(codex_bridge_claude_model "$lane")
    # Probe auth without emitting login details.
    "$claude_bin" auth status 2>/dev/null | /usr/bin/jq -e '.loggedIn == true' >/dev/null || exit 1
    codex_bridge_note "$CODEX_BRIDGE_REASON" "$cmodel"
    permission_mode=${PULSAR_PERMISSION_MODE:-$(codex_bridge_permission_mode "$sandbox")}
    bridge_args=("$claude_bin" -p --model "$cmodel" --output-format json --permission-mode "$permission_mode")
    if [ -n "${PULSAR_PERMISSION_MCP_CONFIG:-}" ]; then
      bridge_args+=(--permission-prompt-tool mcp__pulsar_permissions__approve --mcp-config "$PULSAR_PERMISSION_MCP_CONFIG")
    fi
    "${bridge_args[@]}" < "$brief"
    exit $?
  fi
else
  CODEX_BRIDGE_BIN=${CODEX_BIN:-codex}
fi
"$CODEX_BRIDGE_BIN" exec "$@" - < "$brief" &
child=$!
trap 'kill -TERM "$child" 2>/dev/null || true; notify stop; exit 143' TERM INT
wait "$child"
