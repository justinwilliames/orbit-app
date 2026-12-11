#!/bin/sh
# check-app-resources.sh — release check: every SwiftPM resource bundle is inside
# Orbit.app, and no code reaches for Bundle.module.
#
# Usage: scripts/check-app-resources.sh <Orbit.app> [swift-build-products-dir]
#
# Why: SwiftPM's generated Bundle.module looks only at Orbit.app/<name>.bundle
# (outside Contents/, which codesign rejects) and at the absolute .build path of
# the machine that compiled it. It calls fatalError when both are missing. The
# DMG job never shipped Pulsar_Pulsar.bundle, so v0.0.9 to v0.0.11 launched on
# the build runner (where the .build path existed) and crashed everywhere else:
#   Fatal error: could not load resource bundle: from .../Orbit.app/Pulsar_Pulsar.bundle
#
# Run by package-dmg.yml before the .dmg is made, and by build-pulsar-app.sh.
# Exits non-zero, naming every problem, if:
#   - Contents/Resources/Pulsar_Pulsar.bundle is missing or has no cast.json;
#   - Contents/Resources/Misaki_Misaki.bundle is missing;
#   - any *.bundle in the products dir (when given) is not in Contents/Resources;
#   - Bundle.module is used in macos/Pulsar/Sources outside PulsarResources.swift.

set -u

APP="${1:-}"
PRODUCTS="${2:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "usage: $0 <Orbit.app> [swift-build-products-dir]" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RES="$APP/Contents/Resources"
MAIN_BUNDLE="Pulsar_Pulsar.bundle"
fail=0

err() { echo "RELEASE CHECK FAILED: $*" >&2; fail=1; }

if [ ! -d "$RES/$MAIN_BUNDLE" ]; then
  err "$MAIN_BUNDLE is not in $RES. The app will crash on launch (Bundle.module fatalError)."
elif [ -z "$(find "$RES/$MAIN_BUNDLE" -name cast.json 2>/dev/null)" ]; then
  err "$RES/$MAIN_BUNDLE has no cast.json. It is empty or the wrong bundle."
fi

if [ ! -d "$RES/Misaki_Misaki.bundle" ]; then
  err "Misaki_Misaki.bundle is not in $RES. The voice engine cannot phonemise."
fi

if [ -n "$PRODUCTS" ]; then
  if [ ! -d "$PRODUCTS" ]; then
    err "products dir $PRODUCTS does not exist."
  else
    for b in "$PRODUCTS"/*.bundle; do
      [ -d "$b" ] || continue
      name="$(basename "$b")"
      [ -d "$RES/$name" ] || err "$name was built by swift build but is not in $RES."
    done
  fi
fi

SRC="$REPO_ROOT/macos/Pulsar/Sources"
if [ -d "$SRC" ]; then
  hits="$(grep -rnE 'Bundle\.module([^A-Za-z0-9_]|$)' "$SRC" --include='*.swift' \
    | grep -v '/Engine/PulsarResources.swift:' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)"
  if [ -n "$hits" ]; then
    err "Bundle.module is used outside PulsarResources.swift. It crashes on any Mac but the build machine. Use PulsarResources instead:"
    echo "$hits" >&2
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "Release check passed: $MAIN_BUNDLE and every built resource bundle are in $RES; no stray Bundle.module."
