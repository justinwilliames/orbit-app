#!/bin/bash
# statusline-usage.sh — written into settings.json by Orbit when you already
# had a status line of your own.
#
# Records Claude Code's usage (see usage-record.sh), then runs your original
# status line command, unchanged, with the same input, and prints only its
# output. Your command is kept beside this script in statusline-usage.cmd so
# it is never re-quoted. Uninstalling Orbit puts your original status line
# object back in settings.json exactly as it was.

DIR="$(cd "$(dirname "$0")" && pwd)"
INPUT="$(cat; printf x)"; INPUT="${INPUT%x}"
printf '%s' "$INPUT" | "$DIR/usage-record.sh" >/dev/null 2>&1
ORIG="$(cat "$DIR/statusline-usage.cmd" 2>/dev/null)"
[ -n "$ORIG" ] || exit 0
printf '%s' "$INPUT" | /bin/bash -c "$ORIG"
