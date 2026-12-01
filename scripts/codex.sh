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
parent=${CLAUDE_CODE_SESSION_ID:-${CLAUDE_CODE_HOST_SESSION_ID:-}}
worker="worker-$(uuidgen | tr '[:upper:]' '[:lower:]')"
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
codex exec "$@" - < "$brief"
