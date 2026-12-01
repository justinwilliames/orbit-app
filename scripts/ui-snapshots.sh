#!/bin/bash
# Render the shipping UI with fixture data in transparent offscreen test windows.
# Matches the app recipe's release configuration and native-build fallback for MLX.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 0 ]]; then
    mkdir -p "$1"
    export PULSAR_UI_SNAPSHOTS="$(cd "$1" && pwd)"
fi
flags=()
if ! xcrun metal --version >/dev/null 2>&1; then
    flags+=(--build-system native)
fi
# Opt in to SwiftPM's sandbox flag only in an already sandboxed automation runner.
# This does not change the source policy build plugin or app compilation settings.
if [[ "${PULSAR_SWIFTPM_DISABLE_SANDBOX:-0}" == 1 ]]; then flags+=(--disable-sandbox); fi
swift test --package-path "$REPO_ROOT/macos/Pulsar" -c release "${flags[@]}" --filter UISnapshotHarness
