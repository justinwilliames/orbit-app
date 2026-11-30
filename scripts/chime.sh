#!/usr/bin/env bash
# chime.sh — Pulsar's turn-end chime for Claude Code and Codex. Sound only.
#
# DEFERS TO PULSAR: if the daemon is up AND not muted, voice speaks this
# turn and IS the cue — the chime stays silent so the two never clash. The
# chime only rings when voice won't: when muted, or the app is closed.
# So you get exactly one turn-end cue, never both: unmuted -> voice;
# muted/closed -> a chime.
#
#   • quick reply  -> soft Tink
#   • long task    -> Hero flourish (paired with turn-start.sh, which stamps the
#                     turn's start so we can tell long from short)
#
# Silence the chime on its own too: touch ~/.pulsar/chime-off.
#
# Wired in by install-hooks.sh as a Stop hook.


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

input=$(cat 2>/dev/null)
sid=$(printf '%s' "$input" | /usr/bin/jq -r '.session_id // "default"' 2>/dev/null)
[ -z "$sid" ] && sid="default"
stamp="$HOME/.pulsar/.turn-$sid"
trap 'rm -f "$stamp"' EXIT

[ -f "$HOME/.pulsar/chime-off" ] && exit 0
[ -f "$HOME/.claude/chime-off" ] && exit 0  # legacy Claude install

# Defer to Pulsar's voice. Daemon up AND not muted => it'll speak => no chime.
# Read .muted literally: only an explicit "false" (unmuted) defers. "true",
# "null", or no daemon all fall through and ring. (Don't use `.muted // true` —
# jq's // coalesces false to the fallback, which inverts the test.)
s=$(pulsar_curl -sf --max-time 1 http://127.0.0.1:7865/settings 2>/dev/null)
if [ -n "$s" ]; then
  m=$(printf '%s' "$s" | /usr/bin/jq -r '.muted' 2>/dev/null)
  [ "$m" = "false" ] && exit 0
fi

now=$(date +%s)
start=$now
[ -f "$stamp" ] && start=$(cat "$stamp" 2>/dev/null || echo "$now")
elapsed=$(( now - start ))
[ "$elapsed" -lt 0 ] && elapsed=0

THRESHOLD=45

if [ "$elapsed" -ge "$THRESHOLD" ]; then
  afplay /System/Library/Sounds/Hero.aiff >/dev/null 2>&1 &
else
  afplay /System/Library/Sounds/Tink.aiff >/dev/null 2>&1 &
fi

exit 0
