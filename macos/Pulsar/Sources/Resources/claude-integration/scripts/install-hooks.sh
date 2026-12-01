#!/usr/bin/env bash
# install-hooks.sh — wire Pulsar's Claude Code hooks into the user's
# ~/.claude/settings.json. Idempotent and non-destructive: it only ADDS the
# Pulsar hooks if absent and leaves every other hook untouched.
#
#   • Stop            → stop-hook.sh           (silent compatibility hook)
#   • Stop            → chime.sh               (free turn-end sound, no voice)
#   • SessionStart    → session-start-voice.sh (bespoke turn-end voice directive)
#   • UserPromptSubmit→ turn-start.sh          (stamps turn start for chime.sh)
#   • SubagentStart   → subagent-start.sh      (registers a drone's presence)
#   • SubagentStop    → subagent-stop.sh       (fades a drone out)
#   • statusLine      → statusline.sh          (Pulsar's persona-aware bar)
#
# Together these make Pulsar speak model-side (the model composes a fresh
# line about current work — no API key, it rides the user's own Claude Code session) AND give the session a Pulsar-themed
# status line plus a free sound chime when a turn ends. Run once after
# installing the app. Idempotent — safe to re-run.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh"
STOP_HOOK="$SCRIPT_DIR/stop-hook.sh"
SESSION_HOOK="$SCRIPT_DIR/session-start-voice.sh"
CHIME_HOOK="$SCRIPT_DIR/chime.sh"
TURNSTART_HOOK="$SCRIPT_DIR/turn-start.sh"
SUBSTART_HOOK="$SCRIPT_DIR/subagent-start.sh"
SUBSTOP_HOOK="$SCRIPT_DIR/subagent-stop.sh"
STATUSLINE="$SCRIPT_DIR/statusline.sh"
SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"

for f in "$STOP_HOOK" "$SESSION_HOOK" "$CHIME_HOOK" "$TURNSTART_HOOK" \
         "$SUBSTART_HOOK" "$SUBSTOP_HOOK" "$STATUSLINE"; do
  [ -f "$f" ] || { echo "Error: missing hook script $f" >&2; exit 1; }
  chmod +x "$f"
done

mkdir -p "$(dirname "$SETTINGS")"

STOP_HOOK="$STOP_HOOK" SESSION_HOOK="$SESSION_HOOK" CHIME_HOOK="$CHIME_HOOK" \
TURNSTART_HOOK="$TURNSTART_HOOK" \
SUBSTART_HOOK="$SUBSTART_HOOK" \
SUBSTOP_HOOK="$SUBSTOP_HOOK" STATUSLINE="$STATUSLINE" SETTINGS="$SETTINGS" python3 <<'PY'
import copy, json, os, shlex, shutil, sys, tempfile, time

settings_path = os.environ["SETTINGS"]
stop_cmd = os.environ["STOP_HOOK"]
session_cmd = os.environ["SESSION_HOOK"]
chime_cmd = os.environ["CHIME_HOOK"]
turnstart_cmd = os.environ["TURNSTART_HOOK"]
substart_cmd = os.environ["SUBSTART_HOOK"]
substop_cmd = os.environ["SUBSTOP_HOOK"]
statusline_cmd = os.environ["STATUSLINE"]

settings_exists = os.path.lexists(settings_path)
try:
    if settings_exists:
        with open(settings_path) as f:
            data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError("settings must be a JSON object")
    else:
        data = {}
except (OSError, ValueError) as exc:
    print(f"Error: cannot read settings {settings_path}: {exc}", file=sys.stderr)
    sys.exit(1)

original = copy.deepcopy(data)

hooks = data.setdefault("hooks", {})

# Retire the lane 0.5 suggestion hook, preserving foreign PreToolUse entries.
groups = hooks.get("PreToolUse", [])
for group in groups:
    group["hooks"] = [h for h in group.get("hooks", []) if not
        str(h.get("command", "")).endswith("skills/pulsar/scripts/spawn-routing-hint.sh")]
groups = [g for g in groups if g.get("hooks")]
if groups:
    hooks["PreToolUse"] = groups
else:
    hooks.pop("PreToolUse", None)


def _canon(cmd):
    # Compare RESOLVED paths, not raw strings. ~/.claude/skills/pulsar is a
    # symlink to the repo, so installing from both paths registered every hook
    # TWICE — byte-identical script, two invocations per event (audible as a
    # double chime; found by adversarial review 2026-07-30). realpath collapses
    # the two spellings to one identity.
    try:
        return os.path.realpath(str(cmd).strip().split()[0])
    except Exception:
        return str(cmd).strip()

def ensure(event, command, timeout):
    arr = hooks.setdefault(event, [])
    target = _canon(command)
    # Already present anywhere in this event's groups (symlink-aware)?
    for group in arr:
        for h in group.get("hooks", []):
            if h.get("command") == command or _canon(h.get("command", "")) == target:
                return False
    arr.append({"matcher": "", "hooks": [
        {"type": "command", "command": command, "timeout": timeout}
    ]})
    return True

live_cmd = os.path.join(os.path.dirname(stop_cmd), "live-hook.sh")
ensure("PreToolUse", live_cmd, 2)
ensure("PostToolUse", live_cmd, 2)
ensure("PostToolUseFailure", live_cmd, 2)
ensure("PermissionRequest", live_cmd, 2)
ensure("Notification", live_cmd, 2)
ensure("SessionEnd", live_cmd, 2)
added_stop = ensure("Stop", stop_cmd, 5)
added_session = ensure("SessionStart", session_cmd, 5)
added_chime = ensure("Stop", chime_cmd, 5)
added_turnstart = ensure("UserPromptSubmit", turnstart_cmd, 5)
# Drone hooks — appended ADDITIVELY alongside any existing SubagentStart/
# SubagentStop hooks (e.g. claudata, delegation-ledger). ensure() only adds
# when this exact command is absent, so re-running is a no-op.
added_substart = ensure("SubagentStart", substart_cmd, 5)
added_substop = ensure("SubagentStop", substop_cmd, 5)

# statusLine is a top-level object, not a hook. Set it only if absent or if it
# already points at a Pulsar statusline script — never clobber a custom one.
def pulsar_statusline(sl):
    if not isinstance(sl, dict) or not isinstance(sl.get("command"), str):
        return False
    try:
        words = shlex.split(sl["command"])
        if words and words[0] in ("bash", "sh"):
            words = words[1:]
        if not words:
            return False
        script = os.path.realpath(os.path.expanduser(words[0]))
        target = os.path.realpath(statusline_cmd)
        install_dir = os.path.realpath(os.path.dirname(statusline_cmd))
        return script == target or (
            script != install_dir
            and os.path.commonpath([script, install_dir]) == install_dir
        )
    except ValueError:
        return False

sl = data.get("statusLine")
if "statusLine" not in data:
    data["statusLine"] = {"type": "command", "command": statusline_cmd,
                          "refreshInterval": 30, "padding": 0}
    sl_status = "added"
elif pulsar_statusline(sl):
    if sl.get("command") != statusline_cmd:
        sl["command"] = statusline_cmd
        sl_status = "updated"
    else:
        sl_status = "already present"
else:
    sl_status = "left as-is (not Pulsar's)"

if data != original:
    # A failed backup must leave the original settings untouched.
    if settings_exists:
        backup_path = f"{settings_path}.pulsar-bak.{int(time.time())}"
        try:
            shutil.copy2(settings_path, backup_path)
        except OSError as exc:
            print(f"Error: cannot back up settings {settings_path}: {exc}", file=sys.stderr)
            sys.exit(1)

    temp_path = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=os.path.dirname(os.path.abspath(settings_path)),
                                         prefix=".settings-", suffix=".json", delete=False) as f:
            temp_path = f.name
            json.dump(data, f, indent=2)
            f.write("\n")
        with open(temp_path) as f:
            json.load(f)
        os.replace(temp_path, settings_path)
    except (OSError, ValueError) as exc:
        print(f"Error: cannot write settings {settings_path}: {exc}", file=sys.stderr)
        sys.exit(1)
    finally:
        if temp_path is not None and os.path.exists(temp_path):
            os.unlink(temp_path)

print(f"Stop hook (voice):     {'added' if added_stop else 'already present'}")
print(f"Stop hook (chime):     {'added' if added_chime else 'already present'}")
print(f"SessionStart hook:     {'added' if added_session else 'already present'}")
print(f"UserPromptSubmit hook: {'added' if added_turnstart else 'already present'}")
print(f"SubagentStart hook:    {'added' if added_substart else 'already present'}")
print(f"SubagentStop hook:     {'added' if added_substop else 'already present'}")
print(f"statusLine:            {sl_status}")
print(f"Settings:              {settings_path}")
PY

echo
echo "Done. Start a NEW Claude Code session (or open /hooks once) so the new"
echo "hooks and status line load. Pulsar will compose a bespoke line each turn"
echo "while the app is running, ring a chime when a turn ends, and fly its own"
echo "status line up top."
