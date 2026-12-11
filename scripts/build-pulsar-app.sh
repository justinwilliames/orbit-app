#!/bin/sh
# build-pulsar-app.sh — compile the SwiftUI menu-bar app and assemble
# a proper Orbit.app bundle. The bundle file and the names people see are
# Orbit; the bundle id, executable (Contents/MacOS/Pulsar), Swift target and
# data folders keep the Pulsar name so permissions, Keychain grants and scripts
# keep working.
#
# Requires macOS 26 (Tahoe) — the app uses Liquid Glass APIs that don't
# exist on earlier macOS versions.
# Requires Swift 6.1+ — bundled with macOS 26.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$REPO_ROOT/macos/Pulsar"
BUILD_DIR="$APP_DIR/build"
APP_BUNDLE="$BUILD_DIR/Orbit.app"

# macOS version sanity check
MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$MACOS_MAJOR" -lt 26 ]; then
  echo "Error: this app requires macOS 26 (Tahoe) or later." >&2
  echo "Current macOS: $(sw_vers -productVersion)" >&2
  echo "Use Plash or the web dashboard until you upgrade." >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "Error: swift not found. Install Xcode or Command Line Tools:" >&2
  echo "  xcode-select --install" >&2
  exit 1
fi

cd "$APP_DIR"

# Re-sync the Claude voice-integration payload from the repo's source-of-truth
# copies into the app's staging dir, so a stale Sources/Resources/claude-integration
# can never ship. These are the exact files the in-app installer drops into the
# user's ~/.claude. Keep this list in lockstep with ClaudeIntegrationInstaller.swift.
CLAUDE_STAGE="$APP_DIR/Sources/Resources/claude-integration"
echo "Syncing Claude integration payload into the app staging dir..."
mkdir -p "$CLAUDE_STAGE/scripts"
cp "$REPO_ROOT/SKILL.md"    "$CLAUDE_STAGE/SKILL.md"
cp "$REPO_ROOT/CANON.md"    "$CLAUDE_STAGE/CANON.md"
cp "$REPO_ROOT/ORCHESTRATOR.md" "$CLAUDE_STAGE/ORCHESTRATOR.md"
cp "$REPO_ROOT/voices.json" "$CLAUDE_STAGE/voices.json"
# orbit-team skill (SKILL.md + scripts) — canonical at repo orbit-team/;
# without this re-sync the embedded copy forks silently (found 2026-07-20:
# it had to be hand-copied on every edit).
mkdir -p "$CLAUDE_STAGE/skills/orbit-team/scripts"
cp "$REPO_ROOT/orbit-team/SKILL.md" "$CLAUDE_STAGE/skills/orbit-team/SKILL.md"
cp "$REPO_ROOT/orbit-team/scripts/"*.sh "$CLAUDE_STAGE/skills/orbit-team/scripts/" 2>/dev/null || true
chmod +x "$CLAUDE_STAGE/skills/orbit-team/scripts/"*.sh 2>/dev/null || true
cp "$REPO_ROOT/scripts/cast-data.py" "$CLAUDE_STAGE/scripts/cast-data.py"
cp "$REPO_ROOT/scripts/propose-brain-edit.py" "$CLAUDE_STAGE/scripts/propose-brain-edit.py"
mkdir -p "$CLAUDE_STAGE/skills/orbit-spawn"
cp "$REPO_ROOT/orbit-spawn/SKILL.md" "$CLAUDE_STAGE/skills/orbit-spawn/SKILL.md"
mkdir -p "$CLAUDE_STAGE/skills/orbit-delegation"
cp "$REPO_ROOT/skills/orbit-delegation/"* "$CLAUDE_STAGE/skills/orbit-delegation/"
for f in pulsar-events pulsar-events.py pulsar-needs pulsar-permissions pulsar-permissions.py pulsar-layout pulsar-layout.py pulsar-routing.py pulsar-worker.py codex_bridge.sh pulsar-spawn spawn-guard.sh say.sh session-start-voice.sh stop-hook.sh live-hook.sh codex.sh chime.sh turn-start.sh statusline.sh usage-record.sh statusline-usage.sh subagent-start.sh subagent-stop.sh session-ref.sh runtime-python.sh install-hooks.sh uninstall-hooks.sh; do
  cp "$REPO_ROOT/scripts/$f" "$CLAUDE_STAGE/scripts/$f"
done

echo "Building release binary (this can take a minute)..."
# The newer SwiftPM build system tries to compile MLX's .metal kernels, which
# needs Xcode's optional Metal Toolchain. We never use those kernels — the
# prebuilt mlx.metallib is fetched below — so without the toolchain, fall back
# to the native build system, which skips .metal sources.
SWIFT_BUILD_FLAGS=""
if ! xcrun metal --version >/dev/null 2>&1; then
  echo "Metal Toolchain not installed; building with --build-system native."
  SWIFT_BUILD_FLAGS="--build-system native"
fi
# shellcheck disable=SC2086
swift build -c release $SWIFT_BUILD_FLAGS

# Ask SwiftPM where it put the products rather than guessing. Older SwiftPM uses
# .build/<triple>/release; the one in Xcode 27 uses .build/out/Products/Release and
# leaves .build/release as a SYMLINK to it, which find does not descend — so every
# find-based lookup came back empty and the app shipped with no faces.
# shellcheck disable=SC2086
PRODUCTS_DIR="$(swift build -c release $SWIFT_BUILD_FLAGS --show-bin-path)"
BINARY="$PRODUCTS_DIR/Pulsar"

# Resource bundles: flat on older SwiftPM, macOS layout (Contents/Resources/) on
# newer. Print the directory that actually holds the files.
bundle_resources() {
  if [ -d "$1/Contents/Resources" ]; then echo "$1/Contents/Resources"; else echo "$1"; fi
}

if [ ! -f "$BINARY" ]; then
  echo "Error: build did not produce a Pulsar binary in $PRODUCTS_DIR" >&2
  exit 1
fi

echo "Assembling Orbit.app..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
cp "$BINARY" "$APP_BUNDLE/Contents/MacOS/Pulsar"
cp "$APP_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
GIT_HEAD="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
GIT_DIRTY=false
# Ignore only untracked design files; tracked design changes still mark the build dirty.
if [ -n "$(git -C "$REPO_ROOT" status --porcelain --untracked-files=all | sed '/^?? design\//d; /^?? "design\//d')" ]; then
  GIT_DIRTY=true
fi
/usr/libexec/PlistBuddy -c "Add :PulsarGitCommit string $GIT_HEAD" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :PulsarGitDirty string $GIT_DIRTY" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

# Bundle resources — the app icon (Info.plist sets CFBundleIconFile=AppIcon)
# and the portrait PNGs. CI's package-dmg.yml copies these; the local build
# previously skipped them, producing an icon-less /Applications bundle.
mkdir -p "$APP_BUNDLE/Contents/Resources"
cp -R "$APP_DIR/Resources/en.lproj" "$APP_BUNDLE/Contents/Resources/"
cp "$APP_DIR/Sources/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
if [ -d "$REPO_ROOT/assets/portraits" ]; then
  mkdir -p "$APP_BUNDLE/Contents/Resources/assets"
  cp -R "$REPO_ROOT/assets/portraits" "$APP_BUNDLE/Contents/Resources/assets/portraits"
fi

# Third-party notices. Sparkle's MIT licence and the Apache-2.0 grant on the
# SwiftNIO/Hummingbird tree both require their attribution text to travel with
# the distributed binary, so the notices ship inside the bundle rather than
# living only in the repo. Unguarded on purpose: a missing file fails the build
# instead of quietly shipping an app with no attribution.
cp "$REPO_ROOT/THIRD-PARTY-NOTICES.md" "$APP_BUNDLE/Contents/Resources/THIRD-PARTY-NOTICES.md"

# GUARD — every drone in the registry must have all six frame assets DECLARED in
# Package.swift, not merely present on disk. SPM cannot glob resources, so the list
# there is hand-written, and when the tenth drone was added every other stage of the
# pipeline picked it up while that list did not. The app built clean, installed clean,
# reported success, and shipped one drone that could not open its mouth. Fail loudly
# here instead.
REG="$REPO_ROOT/macos/Pulsar/Sources/Resources/cast.json"
PKG="$REPO_ROOT/macos/Pulsar/Package.swift"
if [ -f "$REG" ] && [ -f "$PKG" ]; then
  missing=""
  for d in $(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["drones"]))' "$REG"); do
    for f in mouth-0 mouth-1 mouth-2 mouth-3 mouth-4 blink; do
      grep -q "Resources/$d-$f.png" "$PKG" || missing="$missing $d-$f"
    done
  done
  if [ -n "$missing" ]; then
    echo "ERROR: frame assets missing from Package.swift resources:$missing" >&2
    echo "       Add a .copy(\"Resources/<name>.png\") line for each, or the drone ships mute." >&2
    exit 1
  fi
  echo "Frame-asset guard: every registry drone has six declared assets."
fi

# OrbitLogo PNGs — copied by SPM into the build's resource bundle; extract
# them into Contents/Resources/ so Bundle.main can find them via NSImage(named:).
RESOURCE_BUNDLE="$PRODUCTS_DIR/Pulsar_Pulsar.bundle"
if [ -d "$RESOURCE_BUNDLE" ]; then
  RESOURCE_BUNDLE="$(bundle_resources "$RESOURCE_BUNDLE")"
  cp "$RESOURCE_BUNDLE/cast.json" "$APP_BUNDLE/Contents/Resources/cast.json"
  cp "$RESOURCE_BUNDLE/pronunciations.default.json" "$APP_BUNDLE/Contents/Resources/pronunciations.default.json"
  cp -R "$RESOURCE_BUNDLE/Brand" "$APP_BUNDLE/Contents/Resources/Brand"
  cp -R "$RESOURCE_BUNDLE/Icons" "$APP_BUNDLE/Contents/Resources/Icons"
  cp -R "$RESOURCE_BUNDLE/Fonts" "$APP_BUNDLE/Contents/Resources/Fonts"
  # Enumerate the frame assets by PATTERN, never by a hand-written list.
  #
  # This used to be an explicit list of nine characters x six frames. When the tenth
  # drone (vector) was added, every other part of the pipeline picked it up and this
  # list did not — so the app built clean, installed clean, reported success, and
  # shipped with 54 of 60 assets and one drone that could not open its mouth. A
  # hardcoded roster in a build script is a silent-failure generator; the glob cannot
  # miss a character nobody remembered to add.
  copied=0
  for f in $(cd "$RESOURCE_BUNDLE" 2>/dev/null && ls Orbit*.png *-mouth-[0-4].png *-blink.png 2>/dev/null); do
    src="$RESOURCE_BUNDLE/$f"
    if [ -f "$src" ]; then
      cp "$src" "$APP_BUNDLE/Contents/Resources/$f"
      copied=$((copied + 1))
    fi
  done
  # Zero is a mis-located bundle, not an empty cast: this loop once copied
  # nothing, reported success, and the app shipped with blank heads.
  if [ "$copied" -eq 0 ]; then
    echo "Error: no face PNGs found in $RESOURCE_BUNDLE — the heads would ship blank." >&2
    exit 1
  fi
  echo "Copied $copied OrbitLogo + pulsar-mouth + blink PNGs to Contents/Resources."

  # Claude voice-integration payload: SPM copies the whole directory verbatim
  # into the resource bundle. Lift it into Contents/Resources/claude-integration/
  # so ClaudeIntegrationInstaller can find it via Bundle.main.resourceURL. Keep
  # the scripts executable so the installed hooks run without a chmod dance.
  CI_SRC="$RESOURCE_BUNDLE/claude-integration"
  if [ -d "$CI_SRC" ]; then
    rm -rf "$APP_BUNDLE/Contents/Resources/claude-integration"
    cp -R "$CI_SRC" "$APP_BUNDLE/Contents/Resources/claude-integration"
    chmod +x "$APP_BUNDLE/Contents/Resources/claude-integration/scripts/"*.sh 2>/dev/null || true
    echo "Copied claude-integration payload (skill + hooks + say.sh) to Contents/Resources."
  else
    echo "Warning: claude-integration payload not found in SPM bundle — in-app installer will be unavailable." >&2
  fi

  # Codex plugin payload. Unlike the Claude payload this is assembled directly
  # into the app bundle after compilation: it is a standalone local marketplace
  # containing the Pulsar skill, lifecycle hooks, and their scripts.
  "$SCRIPT_DIR/stage-codex-integration.sh" \
    "$APP_BUNDLE/Contents/Resources/codex-integration"

  # Orbit's local tools engine (mcp/) with its own Node, so the drone toolkits
  # run on a Mac with nothing else installed. ORBIT_SKIP_ENGINE=1 skips it for a
  # quick local build; that build's toolkits stay unregistered.
  if [ "${ORBIT_SKIP_ENGINE:-0}" != "1" ]; then
    "$SCRIPT_DIR/stage-mcp-engine.sh" "$APP_BUNDLE/Contents/Resources"
  else
    echo "Skipping the local tools engine (ORBIT_SKIP_ENGINE=1)."
  fi
else
  echo "Error: SPM resource bundle not found in $PRODUCTS_DIR — the heads would ship blank." >&2
  exit 1
fi

# Misaki's G2P lexicon (us/gb gold+silver JSON) ships as its own SPM resource
# bundle. SwiftPM's generated Bundle.module only looks beside the main bundle
# (Orbit.app/Misaki_Misaki.bundle — outside Contents/, which codesign rejects)
# or at the absolute .build path of the machine that compiled it. The installed
# app therefore phonemised through this checkout's .build tree for a week and
# fell silent the day a disk clean-up deleted it (2026-09-02): every line failed
# at synthesis, and a fresh launch crashed on its first word. Ship the bundle in
# Contents/Resources, where MisakiResources looks first. Fatal if absent: Kokoro
# is the only engine, so a missing lexicon is a mute app.
# Copied whole: Bundle(url:) reads either layout, flat or Contents/Resources/.
MISAKI_BUNDLE="$PRODUCTS_DIR/Misaki_Misaki.bundle"
if [ ! -d "$MISAKI_BUNDLE" ]; then
  echo "Error: Misaki_Misaki.bundle not found in $PRODUCTS_DIR — Kokoro cannot phonemise without it." >&2
  exit 1
fi
rm -rf "$APP_BUNDLE/Contents/Resources/Misaki_Misaki.bundle"
cp -R "$MISAKI_BUNDLE" "$APP_BUNDLE/Contents/Resources/Misaki_Misaki.bundle"
for f in us_gold us_silver gb_gold gb_silver; do
  if [ -z "$(find "$APP_BUNDLE/Contents/Resources/Misaki_Misaki.bundle" -name "$f.json" 2>/dev/null)" ]; then
    echo "Error: $f.json missing from the shipped Misaki bundle." >&2
    exit 1
  fi
done
echo "Copied Misaki lexicon bundle to Contents/Resources."

# Every SwiftPM resource bundle ships whole in Contents/Resources, the main one
# (Pulsar_Pulsar.bundle) included. PulsarResources finds it there; Bundle.module
# would only find it on this machine's .build path. Fatal if the main one is
# absent: v0.0.9 to v0.0.11 shipped without it and crashed on every other Mac.
if [ ! -d "$PRODUCTS_DIR/Pulsar_Pulsar.bundle" ]; then
  echo "Error: Pulsar_Pulsar.bundle not found in $PRODUCTS_DIR — the app would crash on launch." >&2
  exit 1
fi
for b in "$PRODUCTS_DIR"/*.bundle; do
  [ -d "$b" ] || continue
  rm -rf "$APP_BUNDLE/Contents/Resources/$(basename "$b")"
  cp -R "$b" "$APP_BUNDLE/Contents/Resources/$(basename "$b")"
  echo "Copied $(basename "$b") to Contents/Resources."
done
"$SCRIPT_DIR/check-app-resources.sh" "$APP_BUNDLE" "$PRODUCTS_DIR"

# Embed Sparkle.framework. The binary loads @rpath/Sparkle.framework/... and
# carries an @executable_path/../Frameworks rpath (set in Package.swift), so
# the framework must live at Contents/Frameworks. The 0.2.0 attempt linked
# Sparkle but skipped this embed step and crashed at dyld before drawing a
# pixel — keep this in lockstep with package-dmg.yml's identical block.
FRAMEWORK_SRC="$(dirname "$BINARY")/Sparkle.framework"
if [ ! -d "$FRAMEWORK_SRC" ]; then
  echo "Error: Sparkle.framework not found next to the binary ($FRAMEWORK_SRC)." >&2
  echo "Did 'swift build' resolve the Sparkle SPM dependency?" >&2
  exit 1
fi
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
rm -rf "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
# ditto preserves the framework's Versions/ symlink layout (cp -R mangles it).
ditto "$FRAMEWORK_SRC" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"

# Embed MLX's Metal shader library, for the Kokoro voice engine.
#
# `swift build` cannot compile MLX's Metal kernels (mlx-swift's README states this
# outright), and the failure is silent: the build exits 0 and MLX only dies at
# runtime with "Failed to load the default metallib". So fetch the matching
# precompiled shaders and colocate them with the executable — MLX checks the
# binary's own directory FIRST (backend/metal/device.cpp), before any bundle path.
#
# FATAL if it fails. This was a warning back when Kokoro was opt-in and macOS
# `say` was the fallback. That fallback was deleted on 2026-08-14 ("remove MacOS
# voices — make Kokoro compulsory"), so a missing metallib now means MLX dies at
# first synthesis and the app is permanently mute, with nothing to degrade to.
METALLIB_DEST="$APP_BUNDLE/Contents/MacOS/mlx.metallib"
# Absolute path: the script cd's to $APP_DIR above, so a $0-relative path breaks.
if ! "$SCRIPT_DIR/fetch-mlx-metallib.sh" "$METALLIB_DEST"; then
  echo "Error: could not fetch mlx.metallib. Kokoro is the ONLY voice engine, so" >&2
  echo "       this app would install and never speak. Refusing to ship it." >&2
  exit 1
fi
echo "Kokoro engine: Metal shaders embedded ($(du -h "$METALLIB_DEST" | cut -f1))."

# Ad-hoc sign, inside-out: the embedded framework first (--deep catches its
# nested XPC services + Updater.app + Autoupdate), then the whole app last so
# its signature seals the framework and resources. Ad-hoc (`--sign -`) is
# sufficient: Sparkle validates updates via the EdDSA signature
# (SUPublicEDKey), not a Developer ID.
#
# Local builds: if scripts/make-local-signing-identity.sh has created the
# stable "Pulsar Local Signing" identity, use it instead, so Keychain
# "Always Allow" grants survive rebuilds. CI and other machines stay ad-hoc.
SIGN_ID="-"
SIGN_KEYCHAIN_ARGS=()
LOCAL_KC="$HOME/Library/Keychains/pulsar-local-signing.keychain-db"
LOCAL_KC_PASS="$HOME/.pulsar/signing-keychain-pass"
if [ -z "${CI:-}" ] && [ -f "$LOCAL_KC" ] && [ -f "$LOCAL_KC_PASS" ]; then
  security unlock-keychain -p "$(cat "$LOCAL_KC_PASS")" "$LOCAL_KC"
  SIGN_ID="Pulsar Local Signing"
  SIGN_KEYCHAIN_ARGS=(--keychain "$LOCAL_KC")
  echo "Signing with the local identity \"$SIGN_ID\"."
fi
codesign --force --deep --sign "$SIGN_ID" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
codesign --force --deep --sign "$SIGN_ID" ${SIGN_KEYCHAIN_ARGS[@]+"${SIGN_KEYCHAIN_ARGS[@]}"} "$APP_BUNDLE"

# Fail loudly on a broken signature — that is precisely the launch-time
# regression Sparkle introduced last time.
if ! codesign --verify --deep --strict "$APP_BUNDLE"; then
  echo "Error: codesign verification failed on $APP_BUNDLE" >&2
  exit 1
fi

echo ""
echo "Built: $APP_BUNDLE"
echo "To install:  $SCRIPT_DIR/install-pulsar-app.sh"
echo "To run now:  open '$APP_BUNDLE'"
echo "Build complete!"
