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

exit 0
