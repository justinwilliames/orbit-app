#!/bin/bash
# Capture and measure the shipping workspace only in OffscreenTestWindow.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "${1:?Usage: module-drag-proof.sh OUTPUT_DIRECTORY}"
export PULSAR_DRAG_PROOF="$(cd "$1" && pwd)"
export PULSAR_PERF_TEST=1
flags=(--build-system native --skip-update)
if [[ "${PULSAR_SWIFTPM_DISABLE_SANDBOX:-0}" == 1 ]]; then flags+=(--disable-sandbox); fi
swift test --package-path "$REPO_ROOT/macos/Pulsar" -c release "${flags[@]}" --filter MainWindowPerformanceTests 2>&1 | tee "$PULSAR_DRAG_PROOF/performance.log"
for theme in light dark; do
    if command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -y -v error -framerate 30 -i "$PULSAR_DRAG_PROOF/frames-$theme/frame-%03d.png" \
            -an -c:v libx264 -threads 1 -pix_fmt yuv420p -movflags +faststart "$PULSAR_DRAG_PROOF/drag-$theme.mp4"
    else
        swift "$REPO_ROOT/scripts/stitch-module-drag.swift" "$PULSAR_DRAG_PROOF" "$theme"
    fi
done
