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
  cmp "$REPO_ROOT/pulsar-team/SKILL.md" "$payload/skills/pulsar-team/SKILL.md"
  cmp "$REPO_ROOT/skills/pulsar-delegation/SKILL.md" "$payload/skills/pulsar-delegation/SKILL.md"
  cmp "$REPO_ROOT/skills/pulsar-delegation/policy.json" "$payload/skills/pulsar-delegation/policy.json"
  test -x "$payload/skills/pulsar-team/scripts/drone-liveness.sh"
done
test -s "$CLAUDE_PAYLOAD/SKILL.md"
test -s "$CODEX_PAYLOAD/skills/pulsar/SKILL.md"
test -s "$CODEX_PAYLOAD/hooks/hooks.json"

events="$(/usr/bin/jq -r '.hooks | keys[]' "$CODEX_PAYLOAD/hooks/hooks.json" | sort | tr '\n' ' ')"
test "$events" = "PreToolUse SessionEnd SessionStart Stop SubagentStart SubagentStop UserPromptSubmit "

installer="$REPO_ROOT/macos/Pulsar/Sources/Engine/ClaudeIntegrationInstaller.swift"
for required in runtime-python.sh pulsar-team stop-hook.sh chime.sh \
                session-start-voice.sh turn-start.sh subagent-start.sh subagent-stop.sh; do
  grep -q "$required" "$installer"
done

# Orchestrator rules: the shipped copy must match the repo copy, and the
# installer must copy it beside the skill.
cmp "$REPO_ROOT/ORCHESTRATOR.md" "$CLAUDE_PAYLOAD/ORCHESTRATOR.md"
grep -q '^Version: ' "$REPO_ROOT/ORCHESTRATOR.md"
grep -q '"ORCHESTRATOR.md"' "$installer"
grep -q 'ORCHESTRATOR.md' "$CLAUDE_PAYLOAD/scripts/session-start-voice.sh"

# Session spawning ships through Setup byte for byte; this payload is Claude-specific.
cmp "$REPO_ROOT/scripts/install-hooks.sh" "$CLAUDE_PAYLOAD/scripts/install-hooks.sh"
for name in pulsar-spawn pulsar-permissions pulsar-permissions.py uninstall-hooks.sh; do
  cmp "$REPO_ROOT/scripts/$name" "$CLAUDE_PAYLOAD/scripts/$name"
  test -x "$CLAUDE_PAYLOAD/scripts/$name"
  grep -q "\"$name\"" "$installer"
done
cmp "$REPO_ROOT/pulsar-spawn/SKILL.md" "$CLAUDE_PAYLOAD/skills/pulsar-spawn/SKILL.md"
grep -q '^Version: 2 ' "$REPO_ROOT/ORCHESTRATOR.md"
grep -q 'lsregister -f' "$REPO_ROOT/scripts/install-pulsar-app.sh"

PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/test-routing.py"

cmp "$REPO_ROOT/scripts/cast-data.py" "$CLAUDE_PAYLOAD/scripts/cast-data.py"
cmp "$REPO_ROOT/macos/Pulsar/Sources/Resources/cast.json" "$CLAUDE_PAYLOAD/cast.json"
cmp "$CLAUDE_PAYLOAD/cast.json" "$CODEX_PAYLOAD/cast.json"
python3 "$REPO_ROOT/scripts/test-polish-voice.py"
echo "Integration parity checks passed."
