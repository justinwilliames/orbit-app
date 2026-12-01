#!/usr/bin/env bash
# Advisory PreToolUse hook: never denies or blocks a tool call.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh" 2>/dev/null || exit 0
INPUT="$(cat)"
printf '%s' "$INPUT" | python3 -c '
import json, sys
try:
    value = json.load(sys.stdin)
    tool = value.get("tool_input", {})
    if value.get("tool_name") in ("Agent", "Task") and tool.get("run_in_background") is True and len(tool.get("prompt", "")) > 1500:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": "This looks like session-worthy work. Use the pulsar-spawn skill and ~/.claude/skills/pulsar/scripts/pulsar-spawn for a named desktop session on Pulsar. Prepare the brief with subagent-brief, include report back to the from= address on this message, and tell the user the route and session name. Background subagents are for quick reads returning in this turn."}}))
except Exception:
    pass
' 2>/dev/null
exit 0
