#!/usr/bin/env python3
"""Offline fixture contract for hook forwarding and Codex lifecycle. No speech."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix="pulsar-hook-test-") as root:
    root = Path(root)
    tools = root / "bin"
    tools.mkdir()
    capture = root / "events.jsonl"
    (tools / "curl").write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
payload = sys.stdin.read()
with open(os.environ["PULSAR_EVENT_CAPTURE"], "a") as file:
    file.write(json.dumps({"url": sys.argv[-1], "body": json.loads(payload)}) + "\\n")
''')
    (tools / "codex").write_text('''#!/usr/bin/env bash
cat > "$PULSAR_BRIEF_CAPTURE"
exit 7
''')
    for tool in tools.iterdir():
        tool.chmod(0o755)
    token = root / "token"
    token.write_text("fixture-token")
    env = dict(os.environ, PATH=str(tools) + ":" + os.environ["PATH"],
               PULSAR_TOKEN_FILE=str(token), PULSAR_EVENT_CAPTURE=str(capture),
               PULSAR_DAEMON_URL="http://fixture.invalid", PULSAR_BRIEF_CAPTURE=str(root / "brief-capture"))
    events = {"SessionStart": "session/start", "UserPromptSubmit": "session/start", "PreToolUse": "tool/pre",
              "PostToolUse": "tool/post", "PostToolUseFailure": "tool/post",
              "PermissionRequest": "session/permission", "Notification": "session/notification",
              "Stop": "session/stop", "SessionEnd": "session/end"}
    for event in events:
        payload = {"hook_event_name": event, "session_id": "fixture-parent", "tool_name": "Read"}
        result = subprocess.run(["bash", str(repo / "scripts/live-hook.sh")], input=json.dumps(payload),
                                text=True, env=env, capture_output=True, check=True)
        assert not result.stdout
    brief = root / "brief.md"
    brief.write_text("Check the fixture build\nUse only fixture input.\n")
    env["CLAUDE_CODE_SESSION_ID"] = "fixture-parent"
    result = subprocess.run(["bash", str(repo / "scripts/codex.sh"), str(brief)], env=env)
    assert result.returncode == 7, result.returncode
    assert (root / "brief-capture").read_text() == brief.read_text()
    records = [json.loads(line) for line in capture.read_text().splitlines()]
    assert [record["url"] for record in records[:len(events)]] == ["http://fixture.invalid/" + route for route in events.values()]
    start, stop = records[len(events):]
    assert start["url"].endswith("/worker/start") and stop["url"].endswith("/worker/stop")
    assert start["body"] == stop["body"]
    assert start["body"]["title"] == "Check the fixture build"
    assert start["body"]["session_id"] == "fixture-parent"
    print("Live hooks: 9 lifecycle routes, named worker start/stop, parent attribution and exit-code preservation passed (no speech).")
