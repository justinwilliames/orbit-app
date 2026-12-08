#!/bin/sh
# test-toolkits-swift.sh: compile Toolkits.swift with its test harness and run it.
# Stub key store and recording runner only: no Keychain, no claude or codex.
set -e
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$REPO_ROOT/macos/Pulsar"
BIN="$(mktemp -d)/toolkit-tests"
swiftc -swift-version 5 -parse-as-library -o "$BIN" \
  "$APP_DIR/Sources/Engine/Toolkits.swift" \
  "$APP_DIR/Tests/HarnessStubs/ToolkitHarnessStubs.swift" \
  "$APP_DIR/Tests/ToolkitTests.swift"
"$BIN" "$REPO_ROOT"
