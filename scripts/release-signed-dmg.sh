#!/bin/bash
# release-signed-dmg.sh — build, Developer ID sign, notarise and staple an Orbit
# release .dmg on the release Mac. GitHub holds no signing secrets, so signed
# releases are made here, never in CI.
#
# Usage: scripts/release-signed-dmg.sh <version>        e.g. 0.0.12
#
# Environment:
#   SIGN_IDENTITY   Developer ID identity (default: the one below)
#   NOTARY_PROFILE  notarytool keychain profile (default: orbit-notary)
#   SKIP_BUILD=1    reuse macos/Pulsar/build/Orbit.app instead of rebuilding
#   SKIP_NOTARY=1   sign only (for a quick local check; the .dmg is NOT shippable)
#   NOTARY_ID=<id>  resume: skip build, signing and upload, and wait on this earlier
#                   submission of dist/release-<version>/Orbit-<version>.dmg
#   SPARKLE_KEY_FILE  Sparkle EdDSA private key file for the appcast entry. Without
#                   it, sign_update tries the key in the login keychain; when neither
#                   works no appcast is written and the script says so.
#
# Output in dist/release-<version>/: Orbit.app, Orbit-<version>.dmg (signed,
# notarised, stapled) and, when a Sparkle key is available, appcast.xml.
# Nothing is uploaded to GitHub: publishing is a separate, deliberate step
# (see RELEASE_CHECKLIST.md).

set -euo pipefail

VERSION="${1:-}"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: $0 <major.minor.patch>" >&2
  exit 2
fi

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Justin Williames (9H958XYZX9)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-orbit-notary}"
FEED_REPO="${FEED_REPO:-justinwilliames/orbit-releases}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$REPO_ROOT/macos/Pulsar"
APP_ENTITLEMENTS="$APP_DIR/Orbit.entitlements"
NODE_ENTITLEMENTS="$APP_DIR/Node.entitlements"
OUT="$REPO_ROOT/dist/release-$VERSION"
APP="$OUT/Orbit.app"
DMG_NAME="Orbit-$VERSION.dmg"
DMG="$OUT/$DMG_NAME"

IFS='.' read -r MAJ MIN PAT <<< "$VERSION"
BUILD_NUMBER=$(( 10#$MAJ * 1000000 + 10#$MIN * 1000 + 10#$PAT ))

if ! security find-identity -v -p codesigning | grep -qF "\"$SIGN_IDENTITY\""; then
  echo "Error: signing identity not in the keychain: $SIGN_IDENTITY" >&2
  exit 1
fi

# 1. Build (unsigned beyond ad-hoc; resource-bundle release check runs inside).
if [ -n "${NOTARY_ID:-}" ]; then
  [ -f "$DMG" ] || { echo "Error: NOTARY_ID set but $DMG does not exist." >&2; exit 1; }
  echo "Resuming notarisation $NOTARY_ID for $DMG."
elif [ "${SKIP_BUILD:-0}" != "1" ]; then
  "$SCRIPT_DIR/build-pulsar-app.sh"
fi
[ -n "${NOTARY_ID:-}" ] || [ -d "$APP_DIR/build/Orbit.app" ] || { echo "Error: $APP_DIR/build/Orbit.app not found." >&2; exit 1; }

if [ -z "${NOTARY_ID:-}" ]; then
rm -rf "$OUT"
mkdir -p "$OUT"
ditto "$APP_DIR/build/Orbit.app" "$APP"

# 2. Stamp the version (same axis as package-dmg.yml and the appcast).
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
echo "Stamped Orbit $VERSION (build $BUILD_NUMBER)."

sign() {
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"
}

# 3. Sign inside-out. Every Mach-O outside Sparkle first (bundled Node, native
#    addons, dylibs, mlx.metallib is not Mach-O and is sealed as a resource).
#    Deepest paths first so a container is never signed before its contents.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
count=0
while IFS= read -r f; do
  case "$f" in "$SPARKLE"/*) continue ;; "$APP/Contents/MacOS/Pulsar") continue ;; esac
  if file -b "$f" | grep -q 'Mach-O'; then
    if [ "$(basename "$f")" = "node" ]; then
      sign --entitlements "$NODE_ENTITLEMENTS" "$f"
    else
      sign "$f"
    fi
    count=$((count + 1))
  fi
done < <(find "$APP/Contents" -type f -not -path "$SPARKLE/*" | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-)
echo "Signed $count nested Mach-O files."

# Sparkle, in the order its documentation gives for Developer ID signing.
for xpc in "$SPARKLE"/Versions/B/XPCServices/*.xpc; do
  [ -d "$xpc" ] && sign "$xpc"
done
sign "$SPARKLE/Versions/B/Autoupdate"
sign "$SPARKLE/Versions/B/Updater.app"
sign "$SPARKLE"

# The app last, with the entitlements its Info.plist usage descriptions need.
sign --entitlements "$APP_ENTITLEMENTS" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
"$SCRIPT_DIR/check-app-resources.sh" "$APP"

# 4. DMG, then sign the DMG.
STAGE="$OUT/dmg-staging"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Orbit.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Orbit" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
codesign --verify --verbose=2 "$DMG"
echo "Built and signed $DMG."
fi

if [ "${SKIP_NOTARY:-0}" = "1" ]; then
  echo "SKIP_NOTARY=1: not notarised. Do not ship this .dmg."
  exit 0
fi

# 5. Notarise, then staple the ticket to the DMG.
# notarytool's own --wait dies on a single network drop, so upload without it and
# poll the status, tolerating transient errors.
ID="${NOTARY_ID:-}"
if [ -z "$ID" ]; then
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" | tee "$OUT/notary-submit.txt"
  ID="$(awk '/^ *id:/ { print $2; exit }' "$OUT/notary-submit.txt")"
  [ -n "$ID" ] || { echo "Error: no submission id from notarytool." >&2; exit 1; }
fi
echo "Notarisation submission: $ID (resume with NOTARY_ID=$ID if interrupted)."
STATUS=""
while :; do
  STATUS="$(xcrun notarytool info "$ID" --keychain-profile "$NOTARY_PROFILE" 2>/dev/null | awk -F': ' '/^ *status:/ { print $2; exit }' || true)"
  case "$STATUS" in
    "In Progress"|"") sleep 30 ;;
    *) break ;;
  esac
done
echo "Notarisation status: $STATUS"
if [ "$STATUS" != "Accepted" ]; then
  xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" "$OUT/notary-log.json" || true
  echo "Error: notarisation was not accepted. Log: $OUT/notary-log.json" >&2
  exit 1
fi
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

# 6. Appcast entry, signed with the Sparkle EdDSA key, when one is available here.
SIGN_UPDATE="$(command -v sign_update || true)"
# The EdDSA tool ships in Sparkle's binary artifact. Never the DSA script in
# old_dsa_scripts/, which has the same name and signs with the retired format.
if [ -z "$SIGN_UPDATE" ]; then
  SIGN_UPDATE="$(find "$APP_DIR/.build/artifacts" -type f -name sign_update -path '*/Sparkle/bin/*' -not -path '*old_dsa*' -perm -u+x 2>/dev/null | head -n 1 || true)"
fi
SIG_OUTPUT=""
if [ -n "$SIGN_UPDATE" ]; then
  if [ -n "${SPARKLE_KEY_FILE:-}" ]; then
    SIG_OUTPUT="$("$SIGN_UPDATE" -f "$SPARKLE_KEY_FILE" "$DMG" 2>/dev/null || true)"
  else
    SIG_OUTPUT="$("$SIGN_UPDATE" "$DMG" 2>/dev/null || true)"
  fi
fi
ED_SIGNATURE="$(echo "$SIG_OUTPUT" | grep -oE 'sparkle:edSignature="[^"]*"' | sed 's/.*="\(.*\)"/\1/' || true)"
DMG_LENGTH="$(echo "$SIG_OUTPUT" | grep -oE 'length="[^"]*"' | sed 's/.*="\(.*\)"/\1/' || true)"
if [ -z "$ED_SIGNATURE" ] || [ -z "$DMG_LENGTH" ]; then
  echo "No Sparkle EdDSA key or sign_update here: no appcast.xml written. Publish the release without touching the update feed."
else
  PUB_DATE="$(LC_TIME=C date -u +"%a, %d %b %Y %H:%M:%S +0000")"
  cat > "$OUT/appcast.xml" <<APPCAST
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Orbit</title>
    <link>https://github.com/$FEED_REPO/releases/latest</link>
    <description>Orbit gives Claude Code and Codex a local voice. Speech stays on your Mac; model downloads and update links use the network.</description>
    <language>en</language>
    <item>
      <title>Orbit $VERSION</title>
      <link>https://github.com/$FEED_REPO/releases/tag/v$VERSION</link>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <pubDate>$PUB_DATE</pubDate>
      <enclosure
        url="https://github.com/$FEED_REPO/releases/download/v$VERSION/$DMG_NAME"
        length="$DMG_LENGTH"
        type="application/octet-stream"
        sparkle:edSignature="$ED_SIGNATURE" />
    </item>
  </channel>
</rss>
APPCAST
  echo "Wrote $OUT/appcast.xml."
fi

echo ""
echo "Release files in $OUT:"
ls -la "$OUT"
