$ErrorActionPreference = "Stop"
$RootDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$Node = if ($env:ORBIT_NODE_PATH) { $env:ORBIT_NODE_PATH } else { (Get-Command node -ErrorAction SilentlyContinue).Source }
$Codex = if ($env:ORBIT_CODEX_CLI) { $env:ORBIT_CODEX_CLI } else { (Get-Command codex -ErrorAction SilentlyContinue).Source }

if (-not $Node) {
  throw "Could not find Node.js. Install Node 20+ or set ORBIT_NODE_PATH, then run this installer again."
}
if (-not $Codex) {
  throw "Could not find the Codex CLI. Install or open the ChatGPT desktop app, then run this installer again."
}

$env:ORBIT_CODEX_CLI = $Codex
& $Node (Join-Path $RootDir "install.mjs")
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
