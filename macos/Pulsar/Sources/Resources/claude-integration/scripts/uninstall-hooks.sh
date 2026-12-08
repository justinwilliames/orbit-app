#!/usr/bin/env bash
# uninstall-hooks.sh — the revert path for the Pulsar hooks.
# Removes all managed hooks install-hooks.sh wires — matching the in-app
# "Remove Pulsar from Claude Code" button, which this is the manual equivalent of:
#
#   • SubagentStart    → subagent-start.sh
#   • SubagentStop     → subagent-stop.sh
#   • Stop             → stop-hook.sh, chime.sh
#   • UserPromptSubmit → turn-start.sh
#   • SessionStart     → session-start-voice.sh, intelligent-delegation-primer.sh
#   • SubagentStart    → subagent-delegation-primer.sh (as well as subagent-start.sh)
#
# EVERYTHING ELSE is left untouched. Pulsar's own statusLine is removed, while
# custom status lines and non-Pulsar hooks sharing those events all survive.
#
# If install-hooks.sh left a backup (settings.json.pulsar-bak.*), we mention
# the most recent one so the user can hand-restore if they want a full revert;
# but the default action is a surgical removal of just the hooks Pulsar
# manages, not a blanket rollback (which would also nuke unrelated later
# changes). Third-party hooks and custom status lines are left untouched.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh"
SUBSTART_HOOK="$SCRIPT_DIR/subagent-start.sh"
SUBSTOP_HOOK="$SCRIPT_DIR/subagent-stop.sh"
SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"

if [ ! -f "$SETTINGS" ]; then
  echo "No settings file at $SETTINGS — nothing to uninstall."
  exit 0
fi

# Note the most recent backup (informational only).
LATEST_BAK=""
for b in "$SETTINGS".pulsar-bak.*; do
  [ -f "$b" ] && LATEST_BAK="$b"
done

# Back up the current state before we edit (so THIS removal is also revertible).
cp "$SETTINGS" "$SETTINGS.pulsar-uninstall-bak.$(date +%s 2>/dev/null || echo bak)" 2>/dev/null || true

SUBSTART_HOOK="$SUBSTART_HOOK" SUBSTOP_HOOK="$SUBSTOP_HOOK" \
SETTINGS="$SETTINGS" python3 <<'PY'
import json, os, shlex

settings_path = os.environ["SETTINGS"]
substart_cmd = os.environ["SUBSTART_HOOK"]
substop_cmd = os.environ["SUBSTOP_HOOK"]

with open(settings_path) as f:
    try:
        data = json.load(f)
    except Exception:
        data = {}

hooks = data.get("hooks", {})

# Match only Pulsar-owned paths, never a third-party basename collision.
def script_path(command):
    if not isinstance(command, str):
        return None
    try:
        words = shlex.split(command)
        if words and os.path.basename(words[0]) in ("bash", "sh"):
            words = words[1:]
        return words[0] if len(words) == 1 else None
    except ValueError:
        return None

def exact_script(command, target_abs):
    if command == target_abs:
        return True
    script = script_path(command)
    return script is not None and os.path.realpath(os.path.expanduser(script)) == os.path.realpath(target_abs)

def matches(cmd, target_abs):
    if exact_script(cmd, target_abs):
        return True
    script = script_path(cmd)
    # The installed suffix also recognizes a moved/older Pulsar installation.
    return script is not None and script.endswith("/skills/pulsar/scripts/" + os.path.basename(target_abs))

def strip_event(event, target_abs):
    removed = 0
    arr = hooks.get(event)
    if not isinstance(arr, list):
        return 0
    new_groups = []
    for group in arr:
        inner = group.get("hooks", []) if isinstance(group, dict) else []
        kept = [h for h in inner if not matches(h.get("command"), target_abs)]
        removed += len(inner) - len(kept)
        if kept:
            group["hooks"] = kept
            new_groups.append(group)
        elif not isinstance(group, dict) or "hooks" not in group:
            # Preserve anything that isn't a standard hook group untouched.
            new_groups.append(group)
        # else: group's hooks all removed -> drop the now-empty group.
    if new_groups:
        hooks[event] = new_groups
    else:
        hooks.pop(event, None)
    return removed

# FULL reversal, not just the two drone hooks. install-hooks.sh wires SIX; this
# script removed TWO, so a user reversing by hand was left with voice firing on
# every turn and no indication the rollback was partial — while the in-app
# "Remove Pulsar" button removed all six (found by adversarial review
# 2026-07-30).
script_dir = os.path.dirname(substart_cmd)
MANAGED = [
    ("PreToolUse",      "spawn-routing-hint.sh"),
    ("PreToolUse",      "spawn-guard.sh"),
    ("SubagentStart",    "subagent-start.sh"),
    ("SubagentStop",     "subagent-stop.sh"),
    ("Stop",             "stop-hook.sh"),
    ("Stop",             "chime.sh"),
    ("UserPromptSubmit", "turn-start.sh"),
    ("PreToolUse", "live-hook.sh"),
    ("PostToolUse", "live-hook.sh"),
    ("PostToolUseFailure", "live-hook.sh"),
    ("PermissionRequest", "live-hook.sh"),
    ("Notification", "live-hook.sh"),
    ("SessionEnd", "live-hook.sh"),
    ("SessionStart",     "session-start-voice.sh"),
    # The two delegation primers the app wires (ClaudeIntegrationInstaller.delegationHookScripts).
    ("SessionStart",     "intelligent-delegation-primer.sh"),
    ("SubagentStart",    "subagent-delegation-primer.sh"),
]
results = []
for event, script in MANAGED:
    n = strip_event(event, os.path.join(script_dir, script))
    results.append((event, script, n))

# Match the taskbar app's uninstaller: remove the top-level statusLine only
# when it is Pulsar-owned. A custom status line remains untouched.
status_result = "not present"
status_line = data.get("statusLine")
if isinstance(status_line, dict):
    command = status_line.get("command")
    if exact_script(command, os.path.join(script_dir, "statusline.sh")):
        data.pop("statusLine", None)
        status_result = "removed"
    else:
        status_result = "left as-is (custom)"
removed_start = next((n for e, s, n in results if s == "subagent-start.sh"), 0)
removed_stop = next((n for e, s, n in results if s == "subagent-stop.sh"), 0)

# Drop the hooks key entirely only if it ended up empty.
if isinstance(data.get("hooks"), dict) and not data["hooks"]:
    data.pop("hooks", None)

with open(settings_path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")

for event, script, n in results:
    label = f"{event} → {script}"
    print(f"{label:<44} {'removed' if n else 'not present'}")
print(f"{'statusLine':<44} {status_result}")
print(f"{'Settings:':<44} {settings_path}")
PY

echo
if [ -n "$LATEST_BAK" ]; then
  echo "A pre-install backup exists if you want a full revert instead:"
  echo "  $LATEST_BAK"
fi
echo "Done. Pulsar's hooks and status line are removed; non-Pulsar settings"
echo "are untouched. Start a NEW Claude Code session (or open /hooks) to reload."
