#!/bin/sh
# Assemble the smallest self-contained Codex marketplace/plugin payload that
# Pulsar's in-app installer copies to ~/.pulsar before invoking `codex plugin`.

set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 /absolute/path/to/codex-integration" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST="$1"

case "$DEST" in
  /*/codex-integration) ;;
  *)
    echo "Error: destination must be an absolute path ending in /codex-integration" >&2
    exit 2
    ;;
esac

rm -rf "$DEST"
mkdir -p \
  "$DEST/.agents/plugins" \
  "$DEST/.codex-plugin" \
  "$DEST/hooks" \
  "$DEST/skills/pulsar" \
  "$DEST/skills/orbit-team/scripts" \
  "$DEST/scripts"

cp "$REPO_ROOT/.agents/plugins/marketplace.json" "$DEST/.agents/plugins/marketplace.json"
cp "$REPO_ROOT/.codex-plugin/plugin.json" "$DEST/.codex-plugin/plugin.json"
cp "$REPO_ROOT/hooks/hooks.json" "$DEST/hooks/hooks.json"
cp "$REPO_ROOT/skills/pulsar/SKILL.md" "$DEST/skills/pulsar/SKILL.md"
cp "$REPO_ROOT/orbit-team/SKILL.md" "$DEST/skills/orbit-team/SKILL.md"
cp "$REPO_ROOT/orbit-team/scripts/drone-liveness.sh" \
  "$DEST/skills/orbit-team/scripts/drone-liveness.sh"
# Reference files the short orbit-team core reads on demand.
mkdir -p "$DEST/skills/orbit-team/reference"
cp "$REPO_ROOT/orbit-team/reference/"*.md "$DEST/skills/orbit-team/reference/"
mkdir -p "$DEST/skills/orbit-delegation"
cp "$REPO_ROOT/skills/orbit-delegation/"* "$DEST/skills/orbit-delegation/"
# Its reference files live only in the app payload (the repo copy stays flat).
mkdir -p "$DEST/skills/orbit-delegation/reference"
cp "$REPO_ROOT/macos/Pulsar/Sources/Resources/claude-integration/skills/orbit-delegation/reference/"*.md \
  "$DEST/skills/orbit-delegation/reference/"
cp "$REPO_ROOT/CANON.md" "$DEST/CANON.md"
cp "$REPO_ROOT/voices.json" "$DEST/voices.json"
cp "$REPO_ROOT/macos/Pulsar/Sources/Resources/cast.json" "$DEST/cast.json"
cp "$REPO_ROOT/scripts/cast-data.py" "$DEST/scripts/cast-data.py"
cp "$REPO_ROOT/scripts/propose-brain-edit.py" "$DEST/scripts/propose-brain-edit.py"
mkdir -p "$DEST/context"
cp "$REPO_ROOT/macos/Pulsar/Sources/Resources/claude-integration/context/questions.json" "$DEST/context/questions.json"

for name in pulsar-routing.py pulsar-worker.py codex_bridge.sh say.sh session-start-voice.sh stop-hook.sh live-hook.sh codex.sh chime.sh turn-start.sh \
            statusline.sh subagent-start.sh subagent-stop.sh session-ref.sh runtime-python.sh; do
  cp "$REPO_ROOT/scripts/$name" "$DEST/scripts/$name"
done
chmod +x "$DEST/scripts/"*.sh
chmod +x "$DEST/skills/orbit-team/scripts/drone-liveness.sh"

for required in \
  "$DEST/.agents/plugins/marketplace.json" \
  "$DEST/.codex-plugin/plugin.json" \
  "$DEST/hooks/hooks.json" \
  "$DEST/skills/pulsar/SKILL.md" \
  "$DEST/skills/orbit-team/SKILL.md" \
  "$DEST/skills/orbit-team/scripts/drone-liveness.sh" \
  "$DEST/scripts/say.sh"; do
  if [ ! -s "$required" ]; then
    echo "Error: staged Codex payload is missing $required" >&2
    exit 1
  fi
done

echo "Staged Codex integration at $DEST"
