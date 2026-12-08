#!/usr/bin/env bash
# Opt-in paid CLI turn. Run a daemon with this same flag so its authenticated
# test-only answer endpoint exists. Default tests never invoke Claude.
set -euo pipefail
if [[ "${PULSAR_PERMISSION_CARD_TEST:-0}" != 1 ]]; then
  echo 'SKIP: set PULSAR_PERMISSION_CARD_TEST=1 in the daemon and this script for the real CLI test.'
  exit 0
fi
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh"
PULSAR_SPAWN_SCRIPT="$SCRIPT_DIR/pulsar-spawn" python3 <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.request

home = Path.home()
token = (home / ".pulsar/daemon-token").read_text().strip()
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def api(path, value=None):
    request = urllib.request.Request("http://127.0.0.1:7865" + path,
        data=None if value is None else json.dumps(value).encode(),
        headers={"X-Pulsar-Token": token, "Content-Type": "application/json"})
    with opener.open(request, timeout=2) as response:
        return json.load(response) if response.status != 204 else None

assert api("/permissions/test-enabled")["enabled"], "Daemon must also run with PULSAR_PERMISSION_CARD_TEST=1"
project = Path(tempfile.mkdtemp(prefix="permission-card-test-", dir=home / ".claude/pulsar"))
(project / ".claude").mkdir()
# Force the benign Bash operation to ask, even if echo is normally read-only
# or a user allow rule covers it. This narrows permissions for this test project.
(project / ".claude/settings.local.json").write_text(json.dumps({"permissions": {"ask": ["Bash"]}}))
brief = project / "brief.txt"
brief.write_text("Run exactly `echo READY` with Bash once and reply with its output. Do not use any other tool.")
result = subprocess.run([os.environ["PULSAR_SPAWN_SCRIPT"], "--name", "Permission card test", "--mission", "new",
    "--cwd", str(project), "--worktree", "no", "--brief-file", str(brief), "--parent", "permission-card-test",
    "--permission-mode", "default"], capture_output=True, text=True, timeout=40)
if result.returncode:
    raise SystemExit(result.stderr)
reply = json.loads(result.stdout)
sid = reply.get("session_id")
assert sid, "Session was queued; enable automatic starts before opting in"
transcript = Path(reply["transcript"])
print("Testing " + sid + "; artifacts: " + str(project), flush=True)
deadline = time.monotonic() + 120
attempt = None
card = None
while time.monotonic() < deadline:
    rows = []
    for line in transcript.read_text().splitlines():
        try:
            rows.append(json.loads(line))
        except ValueError:
            pass
    uses = [block for row in rows for block in (row.get("message", {}).get("content", [])
        if isinstance(row.get("message", {}).get("content"), list) else [])
        if block.get("type") == "tool_use" and block.get("name") == "Bash"]
    if uses:
        attempt = attempt or time.monotonic()
    card = next((p for p in api("/permissions") if p["session"] == sid and p["state"] == "waiting" and p["hosted"]), None)
    if card:
        assert card["tool"] == "Bash" and card["command"] == "echo READY", card
        assert attempt is None or time.monotonic() - attempt < 5, "Card took more than five seconds"
        # The daemon and this script must both have the opt-in flag. This is the
        # only automated click, on the exact benign command just checked.
        api("/permissions/test-answer", {"id": card["id"], "answer": "allow"})
        break
    if attempt is not None and time.monotonic() - attempt >= 5:
        raise SystemExit("FAIL: no card within five seconds of Bash attempt")
    time.sleep(0.05)
assert card, "No Bash permission prompt within 120 seconds"
deadline = time.monotonic() + 120
while time.monotonic() < deadline:
    rows = [json.loads(line) for line in transcript.read_text().splitlines() if line.strip()]
    uses = {block["id"] for row in rows for block in (row.get("message", {}).get("content", [])
        if isinstance(row.get("message", {}).get("content"), list) else [])
        if block.get("type") == "tool_use" and block.get("name") == "Bash"}
    blocks = [block for row in rows for block in (row.get("message", {}).get("content", [])
        if isinstance(row.get("message", {}).get("content"), list) else [])]
    ready = any(b.get("type") == "tool_result" and b.get("tool_use_id") in uses and not b.get("is_error")
                and "READY" in str(b.get("content", "")) for b in blocks)
    # A later assistant message after the successful tool result confirms the
    # resumed turn completed, rather than merely displaying a permission answer.
    if ready and any(row.get("type") == "assistant" and isinstance(row.get("message", {}).get("content"), list)
                     and any(b.get("type") == "text" and "READY" in b.get("text", "") for b in row["message"]["content"])
                     for row in rows):
        print("PASS: card appeared, Allow resumed Bash, and session completed with READY")
        break
    time.sleep(0.1)
else:
    raise SystemExit("FAIL: session did not complete after Allow")
PY
