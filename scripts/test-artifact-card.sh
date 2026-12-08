#!/bin/bash
# Explicit live acceptance only. Publishes one tiny PRIVATE artifact; never part of CI.
set -euo pipefail
if [[ "${PULSAR_ARTIFACT_LIVE_TEST:-0}" != 1 ]]; then
    echo 'Skipped: set PULSAR_ARTIFACT_LIVE_TEST=1 to publish a tiny private artifact and check its inline card.'
    exit 0
fi
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARTIFACT_CLI="${PULSAR_CLAUDE_BIN:-$(command -v claude || true)}"
if [[ -z "$ARTIFACT_CLI" || ! -x "$ARTIFACT_CLI" ]]; then
    echo 'Claude CLI missing. Set PULSAR_CLAUDE_BIN to a connected CLI executable.' >&2
    exit 1
fi
ARTIFACT_TMP="$(mktemp -d)"
chmod 700 "$ARTIFACT_TMP"
trap 'rm -rf "$ARTIFACT_TMP"' EXIT
# Keep account-backed output private and ephemeral, and bound the real session.
python3 - "$ARTIFACT_CLI" "$ARTIFACT_TMP" <<'PY'
import os, pathlib, subprocess, sys
cli, folder = sys.argv[1:]
keys = ('HOME', 'PATH', 'LANG', 'USER', 'TMPDIR', 'SHELL', 'CLAUDE_CONFIG_DIR')
env = {key: os.environ[key] for key in keys if key in os.environ}
prompt = ('Use the Artifact tool to create/publish exactly one tiny private HTML artifact titled '
          'Pulsar artifact check containing only <h1>Private sample</h1>. '
          'Keep it private. Do not enable public/link sharing, send messages, use connectors, '
          'read files, or run commands. Return its full claude.ai artifact URL. '
          'If private artifacts are unavailable, stop and report that; do not publish publicly.')
try:
    with open(pathlib.Path(folder) / 'stream.jsonl', 'wb') as out, open(pathlib.Path(folder) / 'stderr', 'wb') as err:
        result = subprocess.run([cli, '-p', prompt, '--output-format', 'stream-json', '--verbose',
                                 '--include-partial-messages', '--no-session-persistence',
                                 '--settings', '{"disableAllHooks":true}', '--allowedTools', 'Artifact'],
                                cwd=folder, env=env, stdout=out, stderr=err, timeout=180)
    if result.returncode:
        sys.exit('Live CLI failed; private output will be removed. No card verification run.')
except subprocess.TimeoutExpired:
    sys.exit('Live CLI timed out; private output will be removed.')
PY
cd "$REPO_ROOT/macos/Pulsar"
PULSAR_ARTIFACT_LIVE_STREAM="$ARTIFACT_TMP/stream.jsonl" \
CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache" \
swift test --build-system native --disable-sandbox --filter ArtifactCardTests/testLivePublishedArtifactProducesVisibleCard
