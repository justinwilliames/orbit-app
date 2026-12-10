#!/usr/bin/env bash
# Static acceptance contract shared by the Claude and Codex installers.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CLAUDE_PAYLOAD="$REPO_ROOT/macos/Pulsar/Sources/Resources/claude-integration"
STAGE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/pulsar-parity.XXXXXX")"
CODEX_PAYLOAD="$STAGE_PARENT/codex-integration"
trap 'rm -rf "$STAGE_PARENT"' EXIT

"$SCRIPT_DIR/stage-codex-integration.sh" "$CODEX_PAYLOAD" >/dev/null

shared_scripts=(
  pulsar-routing.py pulsar-worker.py codex_bridge.sh say.sh session-start-voice.sh stop-hook.sh live-hook.sh codex.sh chime.sh turn-start.sh
  statusline.sh subagent-start.sh subagent-stop.sh session-ref.sh runtime-python.sh
)

for name in "${shared_scripts[@]}"; do
  cmp "$REPO_ROOT/scripts/$name" "$CLAUDE_PAYLOAD/scripts/$name"
  cmp "$REPO_ROOT/scripts/$name" "$CODEX_PAYLOAD/scripts/$name"
  test -x "$CODEX_PAYLOAD/scripts/$name"
done

for payload in "$CLAUDE_PAYLOAD" "$CODEX_PAYLOAD"; do
  cmp "$REPO_ROOT/orbit-team/SKILL.md" "$payload/skills/orbit-team/SKILL.md"
  cmp "$REPO_ROOT/skills/orbit-delegation/SKILL.md" "$payload/skills/orbit-delegation/SKILL.md"
  cmp "$REPO_ROOT/skills/orbit-delegation/policy.json" "$payload/skills/orbit-delegation/policy.json"
  for ref in "$REPO_ROOT"/orbit-team/reference/*.md; do
    cmp "$ref" "$payload/skills/orbit-team/reference/$(basename "$ref")"
  done
  for ref in "$CLAUDE_PAYLOAD"/skills/orbit-delegation/reference/*.md; do
    cmp "$ref" "$payload/skills/orbit-delegation/reference/$(basename "$ref")"
  done
  test -x "$payload/skills/orbit-team/scripts/drone-liveness.sh"
done
test -s "$CLAUDE_PAYLOAD/SKILL.md"
test -s "$CODEX_PAYLOAD/skills/pulsar/SKILL.md"
test -s "$CODEX_PAYLOAD/hooks/hooks.json"

events="$(/usr/bin/jq -r '.hooks | keys[]' "$CODEX_PAYLOAD/hooks/hooks.json" | sort | tr '\n' ' ')"
test "$events" = "PreToolUse SessionEnd SessionStart Stop SubagentStart SubagentStop UserPromptSubmit "

installer="$REPO_ROOT/macos/Pulsar/Sources/Engine/ClaudeIntegrationInstaller.swift"
for required in runtime-python.sh orbit-team stop-hook.sh chime.sh \
                session-start-voice.sh turn-start.sh subagent-start.sh subagent-stop.sh; do
  grep -q "$required" "$installer"
done

# Orchestrator rules: the shipped copy must match the repo copy, and the
# installer must copy it beside the skill.
cmp "$REPO_ROOT/ORCHESTRATOR.md" "$CLAUDE_PAYLOAD/ORCHESTRATOR.md"
# Reference files the short ORCHESTRATOR.md and SKILL.md cores read on demand.
for ref in "$REPO_ROOT"/reference/*.md; do
  cmp "$ref" "$CLAUDE_PAYLOAD/reference/$(basename "$ref")"
done
test "$(ls "$REPO_ROOT"/reference/*.md | wc -l)" -eq "$(ls "$CLAUDE_PAYLOAD"/reference/*.md | wc -l)"
grep -q 'referencePairs' "$installer"
grep -q '^Version: ' "$REPO_ROOT/ORCHESTRATOR.md"
grep -q '"ORCHESTRATOR.md"' "$installer"
grep -q 'ORCHESTRATOR.md' "$CLAUDE_PAYLOAD/scripts/session-start-voice.sh"

# Session spawning ships through Setup byte for byte; this payload is Claude-specific.
cmp "$REPO_ROOT/scripts/install-hooks.sh" "$CLAUDE_PAYLOAD/scripts/install-hooks.sh"
for name in pulsar-events pulsar-events.py pulsar-needs pulsar-spawn spawn-guard.sh pulsar-permissions pulsar-permissions.py pulsar-layout pulsar-layout.py uninstall-hooks.sh; do
  cmp "$REPO_ROOT/scripts/$name" "$CLAUDE_PAYLOAD/scripts/$name"
  test -x "$CLAUDE_PAYLOAD/scripts/$name"
  grep -q "\"$name\"" "$installer"
done
cmp "$REPO_ROOT/orbit-spawn/SKILL.md" "$CLAUDE_PAYLOAD/skills/orbit-spawn/SKILL.md"
for ref in "$REPO_ROOT"/orbit-spawn/reference/*.md; do
  cmp "$ref" "$CLAUDE_PAYLOAD/skills/orbit-spawn/reference/$(basename "$ref")"
done
grep -Eq '^Version: [0-9]+ ' "$REPO_ROOT/ORCHESTRATOR.md"
grep -q 'lsregister -f' "$REPO_ROOT/scripts/install-pulsar-app.sh"

# Shell install/uninstall obey the same ownership rule as Setup: a neighboring
# vendor script or a matching basename is never evidence of Pulsar ownership.
PULSAR_PARITY_REPO="$REPO_ROOT" python3 <<'PY_STATUSLINE'
import copy, json, os, shutil, subprocess, tempfile
from pathlib import Path

repo = Path(os.environ['PULSAR_PARITY_REPO'])
with tempfile.TemporaryDirectory(prefix='pulsar-hook-ownership-') as temporary:
    home = Path(temporary)
    scripts = home / '.claude/skills/pulsar/scripts'
    scripts.mkdir(parents=True)
    for name in ('install-hooks.sh', 'uninstall-hooks.sh', 'runtime-python.sh',
                 'stop-hook.sh', 'session-start-voice.sh', 'chime.sh', 'turn-start.sh',
                 'subagent-start.sh', 'subagent-stop.sh', 'statusline.sh', 'spawn-guard.sh', 'live-hook.sh'):
        shutil.copy2(repo / 'scripts' / name, scripts / name)
    # Generic third-party commands are fixture data; none are executed.
    foreign = {
        'PreToolUse': [
            {'matcher': 'Bash', 'hooks': [{'type': 'command', 'command': '/generic/vendor/spawn-guard.sh'}]},
            {'matcher': 'Agent', 'hooks': [{'type': 'command', 'command': '/generic/vendor/live-hook.sh'}]},
        ],
        'Stop': [{'matcher': '', 'hooks': [
            {'type': 'command', 'command': '/generic/vendor/stop-hook.sh'},
            {'type': 'command', 'command': '/generic/vendor/chime.sh'},
        ]}],
    }
    settings = home / '.claude/settings.json'
    environment = dict(os.environ, HOME=str(home), CLAUDE_SETTINGS=str(settings))
    for command in (str(scripts / 'vendor-status.sh'), '/generic/vendor/statusline.sh',
                    str(scripts / 'statusline-chain.sh')):
        statusline = {'type': 'command', 'command': command, 'padding': 7, 'vendor': 'generic'}
        original = {'hooks': copy.deepcopy(foreign), 'statusLine': statusline}
        settings.write_text(json.dumps(original))
        for _ in range(2):
            subprocess.run(['bash', str(scripts / 'install-hooks.sh')], env=environment,
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            installed = json.loads(settings.read_text())
            assert installed['statusLine'] == statusline, command
            for event, groups in foreign.items():
                assert installed['hooks'][event][:len(groups)] == groups, event
        subprocess.run(['bash', str(scripts / 'uninstall-hooks.sh')], env=environment,
                       check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        assert json.loads(settings.read_text()) == original, command
print('Shell ownership: neighboring/basename status lines and ordered foreign hooks preserved.')
PY_STATUSLINE

PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/test-routing.py"

cmp "$REPO_ROOT/scripts/cast-data.py" "$CLAUDE_PAYLOAD/scripts/cast-data.py"
# Drone context: the proposal script ships byte for byte in both payloads, with
# the first-use questions, and the installer copies both.
for payload in "$CLAUDE_PAYLOAD" "$CODEX_PAYLOAD"; do
  cmp "$REPO_ROOT/scripts/propose-brain-edit.py" "$payload/scripts/propose-brain-edit.py"
  cmp "$REPO_ROOT/scripts/cast-data.py" "$payload/scripts/cast-data.py"
done
cmp "$CLAUDE_PAYLOAD/context/questions.json" "$CODEX_PAYLOAD/context/questions.json"
grep -q '"propose-brain-edit.py"' "$installer"
grep -q 'context/questions.json' "$installer"
# One cast: the installer copies Resources/cast.json itself, so the Claude payload
# carries no second copy. The Codex stage still gets one.
test ! -e "$CLAUDE_PAYLOAD/cast.json"
cmp "$REPO_ROOT/macos/Pulsar/Sources/Resources/cast.json" "$CODEX_PAYLOAD/cast.json"
python3 "$REPO_ROOT/scripts/test-polish-voice.py"
echo "Integration parity checks passed."
