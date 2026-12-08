#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

find_node() {
  if [[ -n "${ORBIT_NODE_PATH:-}" && -x "${ORBIT_NODE_PATH}" ]]; then
    printf '%s\n' "${ORBIT_NODE_PATH}"
  elif command -v node >/dev/null 2>&1; then
    command -v node
  elif [[ -x "/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node" ]]; then
    printf '%s\n' "/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node"
  else
    return 1
  fi
}

find_codex() {
  if [[ -n "${ORBIT_CODEX_CLI:-}" && -x "${ORBIT_CODEX_CLI}" ]]; then
    printf '%s\n' "${ORBIT_CODEX_CLI}"
  elif command -v codex >/dev/null 2>&1; then
    command -v codex
  elif [[ -x "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" ]]; then
    printf '%s\n' "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
  else
    return 1
  fi
}

NODE_BIN="$(find_node || true)"
CODEX_BIN="$(find_codex || true)"
if [[ -z "$NODE_BIN" ]]; then
  echo "Could not find Node.js. Install Node 20+ or set ORBIT_NODE_PATH, then run this installer again." >&2
  exit 1
fi
if [[ -z "$CODEX_BIN" ]]; then
  echo "Could not find the Codex CLI. Install or open the ChatGPT desktop app, then run this installer again." >&2
  exit 1
fi

ORBIT_CODEX_CLI="$CODEX_BIN" \
"$NODE_BIN" "$ROOT_DIR/install.mjs"
