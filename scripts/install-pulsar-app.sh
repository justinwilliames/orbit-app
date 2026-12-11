#!/bin/sh
# install-pulsar-app.sh — build the app and copy it to /Applications/Orbit.app.
#
# The app was called Pulsar.app before it became Orbit. The bundle id stays
# team.yourorbit.Pulsar, so permissions and Keychain grants carry over. This script
# removes a leftover /Applications/Pulsar.app and points the user LaunchAgent
# (if one exists) at the new path.

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_BUNDLE="$REPO_ROOT/macos/Pulsar/build/Orbit.app"
TARGET="/Applications/Orbit.app"
LEGACY_TARGET="/Applications/Pulsar.app"
BUNDLE_ID="team.yourorbit.Pulsar"
AGENT_LABEL="team.yourorbit.Pulsar"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
GUI_DOMAIN="gui/$(id -u)"

# Build first
"$SCRIPT_DIR/build-pulsar-app.sh"

ICON_CHANGED=true
if [ ! -d "$TARGET" ] && [ -f "$LEGACY_TARGET/Contents/Resources/AppIcon.icns" ]; then
  ICON_REF="$LEGACY_TARGET"
else
  ICON_REF="$TARGET"
fi
if [ -f "$ICON_REF/Contents/Resources/AppIcon.icns" ] && cmp -s "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$ICON_REF/Contents/Resources/AppIcon.icns"; then
  ICON_CHANGED=false
fi

if [ -d "$TARGET" ]; then
  echo "Removing existing $TARGET ..."
  rm -rf "$TARGET"
fi

cp -R "$APP_BUNDLE" "$TARGET"
touch "$TARGET"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET"

# A LaunchAgent written by install-pulsar-app-launchd.sh before the rename still
# starts /Applications/Pulsar.app. Point it at Orbit.app. It is reloaded after the
# old process has stopped (below), so launchd never restarts the old binary.
AGENT_NEEDS_RELOAD=false
if [ -f "$AGENT_PLIST" ] && grep -q "$LEGACY_TARGET/" "$AGENT_PLIST"; then
  echo "Pointing $AGENT_PLIST at $TARGET ..."
  launchctl bootout "$GUI_DOMAIN/$AGENT_LABEL" 2>/dev/null || true
  sed -i '' "s#$LEGACY_TARGET/#$TARGET/#g" "$AGENT_PLIST"
  plutil -lint "$AGENT_PLIST" >/dev/null
  AGENT_NEEDS_RELOAD=true
fi
if [ "$ICON_CHANGED" = true ]; then
  killall Dock 2>/dev/null || true
fi

# Strip quarantine attribute since the bundle isn't notarised
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true

echo ""
echo "Installed: $TARGET"
echo ""
echo "To launch:    open \"$TARGET\""
echo "Auto-launch:  $SCRIPT_DIR/install-pulsar-app-launchd.sh"

# Quit the running app, whichever path it was started from (bundle id, not name,
# so this finds both Pulsar.app and Orbit.app).
quit_running_app() {
  # Only ask a running app to quit: telling a stopped app to quit launches it first.
  if pgrep -f "$TARGET/Contents/MacOS/Pulsar" >/dev/null || pgrep -f "$LEGACY_TARGET/Contents/MacOS/Pulsar" >/dev/null; then
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  fi
  for i in 1 2 3 4 5; do
    pgrep -f "$TARGET/Contents/MacOS/Pulsar" >/dev/null || pgrep -f "$LEGACY_TARGET/Contents/MacOS/Pulsar" >/dev/null || break
    sleep 1
  done
  for p in "$TARGET" "$LEGACY_TARGET"; do
    if pgrep -f "$p/Contents/MacOS/Pulsar" >/dev/null; then
      pkill -9 -f "$p/Contents/MacOS/Pulsar" || true
    fi
  done
}

remove_legacy_bundle() {
  if [ -d "$LEGACY_TARGET" ]; then
    echo "Removing the old $LEGACY_TARGET (renamed to Orbit.app) ..."
    rm -rf "$LEGACY_TARGET"
    "$LSREGISTER" -u "$LEGACY_TARGET" 2>/dev/null || true
  fi
}

if [ "${PULSAR_NO_RELAUNCH:-0}" = 1 ]; then
  # No relaunch asked for. Still never leave two copies behind: drop the old
  # bundle only when nothing is running from it.
  if [ -d "$LEGACY_TARGET" ] && ! pgrep -f "$LEGACY_TARGET/Contents/MacOS/Pulsar" >/dev/null; then
    remove_legacy_bundle
  elif [ -d "$LEGACY_TARGET" ]; then
    echo "Note: $LEGACY_TARGET is still running; it is removed on the next install with relaunch." >&2
  fi
  if [ "$AGENT_NEEDS_RELOAD" = true ]; then
    launchctl bootstrap "$GUI_DOMAIN" "$AGENT_PLIST" 2>/dev/null || true
  fi
  exit 0
fi

GIT_HEAD="$(/usr/libexec/PlistBuddy -c 'Print :PulsarGitCommit' "$TARGET/Contents/Info.plist")"
GIT_DIRTY="$(/usr/libexec/PlistBuddy -c 'Print :PulsarGitDirty' "$TARGET/Contents/Info.plist")"
PORT="${SPEAK_PORT:-7865}"
HEALTH_URL="http://127.0.0.1:$PORT/health"
quit_running_app
remove_legacy_bundle
for i in 1 2 3 4 5; do
  lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 || break
  sleep 1
done
PORT_BUSY=false
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  PORT_BUSY=true
  echo "Error: port $PORT is still in use after stopping Orbit." >&2
elif [ "$AGENT_NEEDS_RELOAD" = true ]; then
  # RunAtLoad starts the app from the new path.
  launchctl bootstrap "$GUI_DOMAIN" "$AGENT_PLIST" || open -a "$TARGET" || true
else
  open -a "$TARGET" || true
fi

HEALTH_BODY="$(mktemp)"
trap 'rm -f "$HEALTH_BODY"' EXIT HUP INT TERM
HEALTH_CODE=000
HEALTH_GIT=unknown
DEADLINE=$(($(date +%s) + 30))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  # /health shows the git commit only with the daemon token (minted on first launch).
  TOKEN="$(cat "$HOME/.pulsar/daemon-token" 2>/dev/null)" || TOKEN=
  HEALTH_CODE="$(curl -s -m 1 -H "X-Pulsar-Token: $TOKEN" -o "$HEALTH_BODY" -w '%{http_code}' "$HEALTH_URL")" || true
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
