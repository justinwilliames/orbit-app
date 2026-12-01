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
result=0
# Both flags are required; normal fixture runs keep their original XCTest host.
if [[ "${PULSAR_ARTIFACT_LIVE_TEST:-0}" == 1 && -n "${PULSAR_ARTIFACT_LIVE_URL:-}" ]]; then
    # No package network access. Build tests without invoking the publication test.
    flags+=(--skip-update --disable-automatic-resolution -Xswiftc -enable-testing)
    swift build --package-path "$REPO_ROOT/macos/Pulsar" -c release "${flags[@]}" --build-tests
    bin_path="$(swift build --package-path "$REPO_ROOT/macos/Pulsar" -c release "${flags[@]}" --show-bin-path)"
    host_dir="$(mktemp -d "${TMPDIR:-/tmp}/pulsar-live-snapshot.XXXXXX")"
    trap 'rm -rf "$host_dir"' EXIT
    host_app="$host_dir/PulsarSnapshotHost.app"
    mkdir -p "$host_app/Contents/MacOS"
    cp "$REPO_ROOT/macos/Pulsar/Info.plist" "$host_app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable PulsarSnapshotHost' "$host_app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :LSUIElement true' "$host_app/Contents/Info.plist"
    frameworks="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Frameworks"
    xcrun clang -fobjc-arc -F "$frameworks" -framework AppKit -framework XCTest \
        -Wl,-rpath,"$frameworks" -Wl,-rpath,"$frameworks/../../usr/lib" "$REPO_ROOT/scripts/ui-snapshots-live-main.m" \
        -o "$host_app/Contents/MacOS/PulsarSnapshotHost"
    # Direct execution does not open/activate/install an app. Every test window is
    # still an alpha-zero OffscreenTestWindow; the host only selects one test.
    touch "$host_dir/started"
    if "$host_app/Contents/MacOS/PulsarSnapshotHost" "$bin_path/PulsarPackageTests.xctest"; then
        :
    else
        host_status=$?
        report="$PULSAR_UI_SNAPSHOTS/LIVE-ARTIFACT-RESULTS.md"
        if [[ ! -f "$report" || "$host_dir/started" -nt "$report" ]]; then
            cat > "$report" <<EOF
# Live artifact capture did not complete

The offscreen test host exited with status $host_status before writing a current
result report. No artifact/sign-in outcome or card title was verified. Inspect
the host's stderr/crash report; do not treat old PNGs as evidence of this run.
Expected outputs are chat-artifact-{card,expanded}-live-{light,dark}-1280.png.
EOF
        fi
        exit "$host_status"
    fi
else
    swift test --package-path "$REPO_ROOT/macos/Pulsar" -c release "${flags[@]}" --filter 'UISnapshotHarness|CastStageRecordingTests' || result=$?
fi
# CPU encoding from the offscreen GIF; hardware video encoders are unavailable in
# some managed runners. Keep the GIF as the portable motion proof.
if [[ -n "${PULSAR_UI_SNAPSHOTS:-}" ]] && command -v ffmpeg >/dev/null 2>&1 && [[ -s "$PULSAR_UI_SNAPSHOTS/visual/cast-two-speaker-swap.gif" ]]; then
    ffmpeg -y -v error -i "$PULSAR_UI_SNAPSHOTS/visual/cast-two-speaker-swap.gif" -an -c:v libx264 -threads 1 -pix_fmt yuv420p "$PULSAR_UI_SNAPSHOTS/visual/cast-two-speaker-swap.mp4"
fi
exit "$result"
