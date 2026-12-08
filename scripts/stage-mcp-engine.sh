#!/bin/bash
# stage-mcp-engine.sh: put Orbit's local tools engine into an app bundle.
#
#   scripts/stage-mcp-engine.sh <Contents/Resources dir>
#
# Writes <dir>/engine/bin/node (official Node.js LTS, checksum pinned) and
# <dir>/engine/mcp (the server from mcp/ with production dependencies only).
# The drone toolkits start it through claude-integration/toolkits/toolkit-proxy.mjs.
# It bundles Node so the engine runs on a Mac with nothing else installed.
#
# Needs network once per Node version (the tarball is cached in
# ~/Library/Caches/orbit-build) and for `npm ci`. Nothing is fetched at run time.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RESOURCES="${1:?usage: stage-mcp-engine.sh <Contents/Resources dir>}"
SRC="$REPO_ROOT/mcp"

NODE_VERSION="v22.23.5"
case "$(uname -m)" in
  arm64) NODE_ARCH="arm64"; NODE_SHA="e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d" ;;
  x86_64) NODE_ARCH="x64"; NODE_SHA="c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422" ;;
  *) echo "Error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
NODE_NAME="node-$NODE_VERSION-darwin-$NODE_ARCH"
CACHE="${ORBIT_BUILD_CACHE:-$HOME/Library/Caches/orbit-build}"
TARBALL="$CACHE/$NODE_NAME.tar.gz"

mkdir -p "$CACHE"
if [ ! -f "$TARBALL" ] || [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" != "$NODE_SHA" ]; then
  echo "Downloading $NODE_NAME from nodejs.org..."
  curl -fsSL "https://nodejs.org/dist/$NODE_VERSION/$NODE_NAME.tar.gz" -o "$TARBALL.part"
  mv "$TARBALL.part" "$TARBALL"
fi
if [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" != "$NODE_SHA" ]; then
  echo "Error: $NODE_NAME checksum does not match the pinned value." >&2
  rm -f "$TARBALL"
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tar -xzf "$TARBALL" -C "$WORK" "$NODE_NAME/bin/node" "$NODE_NAME/lib/node_modules/npm"
NODE="$WORK/$NODE_NAME/bin/node"
NPM_CLI="$WORK/$NODE_NAME/lib/node_modules/npm/bin/npm-cli.js"

ENGINE="$RESOURCES/engine"
rm -rf "$ENGINE"
mkdir -p "$ENGINE/bin" "$ENGINE/mcp"
cp "$NODE" "$ENGINE/bin/node"
chmod 755 "$ENGINE/bin/node"

# Everything the server reads at run time. It loads root documents such as
# orbit.md as well as server/, skills/, data/ and docs/, so copy the whole
# folder except tests, evals, CI and the standalone installers.
for item in "$SRC"/* "$SRC"/.[!.]*; do
  case "$(basename "$item")" in
    tests|evals|codex-installer|codex-plugin|node_modules|.github|.git|.mcpb-build|.[!.]*) continue ;;
  esac
  cp -R "$item" "$ENGINE/mcp/"
done
(cd "$ENGINE/mcp" && PATH="$(dirname "$NODE"):$PATH" "$NODE" "$NPM_CLI" ci --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error)

# Native add-ons would need their own signature; the engine has none today.
if find "$ENGINE/mcp/node_modules" -name '*.node' | grep -q .; then
  echo "Error: the engine now has native add-ons; sign them before shipping." >&2
  exit 1
fi

# Smoke test: the staged engine starts and lists its tools.
COUNT="$( { printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"stage","version":"1"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'; sleep 8; } \
  | HOME="$WORK" ORBIT_UPDATE_CHECK=0 "$ENGINE/bin/node" "$ENGINE/mcp/server/index.js" 2>/dev/null \
  | "$ENGINE/bin/node" -e 'let n=0;require("readline").createInterface({input:process.stdin}).on("line",l=>{try{const o=JSON.parse(l);if(o.id===2)n=o.result.tools.length}catch{}}).on("close",()=>console.log(n))')"
if [ "${COUNT:-0}" -lt 100 ]; then
  echo "Error: the staged engine listed ${COUNT:-0} tools; expected over 100." >&2
  exit 1
fi
echo "Staged the local tools engine ($COUNT tools, $(du -sh "$ENGINE" | cut -f1)) in $ENGINE."
