#!/bin/sh
# install-pulsar-app.sh — build the app and copy it to /Applications/.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_BUNDLE="$REPO_ROOT/macos/Pulsar/build/Pulsar.app"
TARGET="/Applications/Pulsar.app"

# Build first
"$SCRIPT_DIR/build-pulsar-app.sh"

ICON_CHANGED=true
if [ -f "$TARGET/Contents/Resources/AppIcon.icns" ] && cmp -s "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$TARGET/Contents/Resources/AppIcon.icns"; then
  ICON_CHANGED=false
fi

if [ -d "$TARGET" ]; then
  echo "Removing existing $TARGET ..."
  rm -rf "$TARGET"
fi

cp -R "$APP_BUNDLE" "$TARGET"
touch "$TARGET"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET"
if [ "$ICON_CHANGED" = true ]; then
  killall Dock 2>/dev/null || true
fi

# Strip quarantine attribute since the bundle isn't notarised
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true

echo ""
echo "Installed: $TARGET"
echo ""
echo "To launch:    open -a Pulsar"
echo "Auto-launch:  $SCRIPT_DIR/install-pulsar-app-launchd.sh"

if [ "${PULSAR_NO_RELAUNCH:-0}" = 1 ]; then
  exit 0
fi

GIT_HEAD="$(/usr/libexec/PlistBuddy -c 'Print :PulsarGitCommit' "$TARGET/Contents/Info.plist")"
GIT_DIRTY="$(/usr/libexec/PlistBuddy -c 'Print :PulsarGitDirty' "$TARGET/Contents/Info.plist")"
PORT="${SPEAK_PORT:-7865}"
HEALTH_URL="http://127.0.0.1:$PORT/health"
osascript -e 'tell application "Pulsar" to quit' || true
for i in 1 2 3 4 5; do
  pgrep -f "$TARGET/Contents/MacOS/Pulsar" >/dev/null || break
  sleep 1
done
if pgrep -f "$TARGET/Contents/MacOS/Pulsar" >/dev/null; then
  pkill -9 -f "$TARGET/Contents/MacOS/Pulsar" || true
fi
for i in 1 2 3 4 5; do
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 || break
  sleep 1
done
PORT_BUSY=false
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  PORT_BUSY=true
  echo "Error: port $PORT is still in use after stopping Pulsar." >&2
else
  open -a "$TARGET" || true
fi

HEALTH_BODY="$(mktemp)"
trap 'rm -f "$HEALTH_BODY"' EXIT HUP INT TERM
HEALTH_CODE=000
HEALTH_GIT=unknown
DEADLINE=$(($(date +%s) + 30))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  HEALTH_CODE="$(curl -s -m 1 -o "$HEALTH_BODY" -w '%{http_code}' "$HEALTH_URL")" || true
  HEALTH_GIT="$(plutil -extract git raw -o - "$HEALTH_BODY" 2>/dev/null)" || HEALTH_GIT=unknown
  if [ "$HEALTH_CODE" = 200 ] && [ "$HEALTH_GIT" = "$GIT_HEAD" ]; then
    break
  fi
  sleep 1
done

INSTALLED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SIGNING_REQUIREMENT="$(codesign -dr - "$TARGET" 2>&1 | sed -n 's/^#* *designated => //p')"
SIGNATURE="$(codesign -dv "$TARGET" 2>&1 | grep -E '^Signature=')" || true
PID="$(pgrep -f "$TARGET/Contents/MacOS/Pulsar" | head -1)"
RECEIPT_DIR="$HOME/Library/Application Support/Pulsar"
mkdir -p "$RECEIPT_DIR"
RECEIPT="$RECEIPT_DIR/install-receipt.json"
(umask 077; python3 - "$INSTALLED_AT" "$GIT_HEAD" "$GIT_DIRTY" "$SIGNING_REQUIREMENT" "$SIGNATURE" "$PID" "$HEALTH_CODE" "$HEALTH_GIT" > "$RECEIPT" <<'PYJSON'
import json
import sys

installed_at, git_head, dirty, requirement, signature, pid, code, health_git = sys.argv[1:]
json.dump(dict(installedAt=installed_at, gitHead=git_head, dirty=dirty == "true",
               signingRequirement=requirement, signature=signature,
               pid=int(pid) if pid else None, healthCode=int(code), healthGit=health_git),
          sys.stdout, indent=2)
print()
PYJSON
)
chmod 600 "$RECEIPT"
cat "$RECEIPT"
if [ "$HEALTH_CODE" != 200 ]; then
  echo "Error: /health returned HTTP $HEALTH_CODE (expected 200)." >&2
fi
if [ "$HEALTH_GIT" != "$GIT_HEAD" ]; then
  echo "Error: /health git '$HEALTH_GIT' does not match installed build '$GIT_HEAD'." >&2
fi
[ "$PORT_BUSY" = false ] && [ "$HEALTH_CODE" = 200 ] && [ "$HEALTH_GIT" = "$GIT_HEAD" ]
