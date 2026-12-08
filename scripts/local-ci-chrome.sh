#!/bin/sh
# local-ci-chrome.sh — headless Chrome for CI on the self-hosted runner.
#
# The mcp/ tests launch system Chrome headless (CHROME_PATH). On a GitHub-hosted
# image that Chrome has no profile and no keychain. On the self-hosted Mac it
# runs as the maintainer, under launchd, next to their real Chrome: it reaches
# for the login keychain (errSecInteractionNotAllowed) and the real profile, and
# some launches exit 2 at teardown. This wrapper gives every launch a throwaway
# profile and a mock keychain, so CI never touches the maintainer's browser data.
#
# Used by .github/workflows/build.yml as CHROME_PATH. Not for interactive use.

set -e

CHROME_BIN="${LOCAL_CI_CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
PROFILE="$(mktemp -d "${TMPDIR:-/tmp}/local-ci-chrome.XXXXXX")"
trap 'rm -rf "$PROFILE"' EXIT INT TERM

"$CHROME_BIN" \
  --user-data-dir="$PROFILE" \
  --use-mock-keychain \
  --password-store=basic \
  --no-first-run \
  --no-default-browser-check \
  --disable-extensions \
  --disable-background-networking \
  --disable-sync \
  "$@"
