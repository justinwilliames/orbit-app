#!/usr/bin/env bash
# A guardrail against accidental unmanaged launches, not a security boundary.
# pulsar-spawn marks its own managed CLI environment with PULSAR_SPAWN_INTERNAL=1.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh"
python3 -c '
import json, os, re, shlex, sys
if os.environ.get("PULSAR_SPAWN_INTERNAL") == "1":
    sys.exit(0)
try:
    command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
except (ValueError, AttributeError):
    sys.exit(0)

def unmanaged(command):
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>\n")
        lexer.whitespace = " \t\r"
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        return False
    segments, segment = [], []
    for token in tokens + [";"]:
        if token and all(c in ";&|()<>\n" for c in token):
            if segment: segments.append(segment)
            segment = []
        else:
            segment.append(token)
    for words in segments:
        while words:
            if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
                words = words[1:]; continue
            wrapper = os.path.basename(words[0])
            if wrapper in ("command", "exec", "nohup", "time"):
                words = words[1:]
                if words[:1] == ["--"]: words = words[1:]
                continue
            if wrapper in ("env", "timeout", "gtimeout", "nice", "caffeinate", "arch", "sudo"):
                words = words[1:]
                while words and (words[0].startswith("-") or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0])):
                    option, words = words[0], words[1:]
                    if option == "--": break
                    if option in ("-u", "--unset", "-n", "-t", "-w", "-k", "--kill-after", "-s", "--signal", "-a", "-g", "-h", "-p", "-U", "-C", "--chdir") and words:
                        words = words[1:]
                if wrapper in ("timeout", "gtimeout") and words:
                    words = words[1:]
                continue
            break
        if not words: continue
        binary = os.path.basename(words[0])
        if binary in ("sh", "bash", "zsh"):
            for index, word in enumerate(words[1:], 1):
                if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", word) and index + 1 < len(words):
                    if unmanaged(words[index + 1]): return True
                    break
        if binary != "claude": continue
        args = words[1:]
        # These commands inspect the installation/account and never start work.
        if any(a in ("--version", "-v", "--help", "-h") for a in args):
            continue
        if args and (args[0] in ("--version", "-v", "--help", "-h", "doctor", "help") or
                     args[:2] in (["auth", "status"], ["mcp", "list"], ["plugin", "list"])):
            continue
        flags = {a.split("=", 1)[0] for a in args}
        if "--bg" in flags or "--resume" in flags or "-r" in flags or (
                flags.intersection(("-p", "--print")) and "--name" in flags):
            return True
    return False

if unmanaged(command):
    replacement = "~/.claude/skills/pulsar/scripts/pulsar-spawn --name \"<name>\" --mission new --cwd \"$PWD\" --worktree yes --brief-file \"<brief-file>\" --parent \"<your-session-id>\" --task-kind coding"
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "Use Agent tool sub-agents from the Pulsar seat by default. For a user-approved long-lived owner, use exactly: " + replacement + ". Never start_session over Remote Control or a raw claude -p. This is a mistake guardrail, not a security boundary."}}))
'
