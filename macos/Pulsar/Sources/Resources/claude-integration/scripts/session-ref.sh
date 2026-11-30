#!/usr/bin/env bash
# Match say.sh attribution: desktop host id (without local_), then CLI id.
# The hook payload is the fallback when Claude did not export its CLI id.
pulsar_session_ref() {
  local host_ref="${CLAUDE_CODE_HOST_SESSION_ID:-}"
  host_ref="${host_ref#local_}"
  local payload="${1:-}"
  [[ -n "$payload" ]] || payload='{}'
  /usr/bin/jq -r --arg host "$host_ref" \
    --arg cli "${CLAUDE_CODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}" \
    'if $host != "" then $host elif $cli != "" then $cli
     else .session_ref // .session_id // .sessionId // "" end' <<< "$payload" 2>/dev/null || true
}
