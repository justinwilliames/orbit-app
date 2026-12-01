#!/usr/bin/env python3
"""Opt-in real Claude CLI smoke test. Temporary HOME/config/project; no speech,
no user transcript, hooks disabled. Credentials are never copied or printed.
Usage: test-headless-live.py /absolute/path/to/claude
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

with tempfile.TemporaryDirectory(prefix="pulsar-headless-test-") as root:
    home = Path(root)
    config = home / ".claude"
    config.mkdir()
    env = dict(os.environ, HOME=root, CLAUDE_CONFIG_DIR=str(config), PULSAR_TEST="1")
    env.pop("CLAUDECODE", None)
    env.pop("CLAUDE_CODE_SESSION_ID", None)
    args = [sys.argv[1], "-p", "Reply with exactly: fixture complete", "--name", "Pulsar isolated CLI fixture",
            "--session-id", str(uuid.uuid4()), "--permission-mode", "acceptEdits",
            "--settings", '{"disableAllHooks":true}', "--setting-sources", "", "--output-format", "json"]
    try:
        result = subprocess.run(args, env=env, cwd=root, capture_output=True, text=True, timeout=45)
        print("CLI exit:", result.returncode)
        # Only the fixture response/error, never session ids, paths or credentials.
        output = (result.stdout or result.stderr).strip()
        try:
            payload = json.loads(output)
            print("CLI result:", payload.get("result", payload.get("error", "No result")))
        except ValueError:
            print("CLI error:", output[:1200].replace(root, "<fixture-home>"))
        transcripts = list(config.glob("projects/**/*.jsonl"))
        names = []
        for transcript in transcripts:
            for line in transcript.read_text().splitlines():
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if record.get("type") in ("agent-name", "name", "custom-title") or "agentName" in record:
                    names.append(record.get("agentName") or record.get("name") or record.get("customTitle"))
        print("Named transcript records:", names)
        sys.exit(result.returncode or (0 if "Pulsar isolated CLI fixture" in names else 2))
    except subprocess.TimeoutExpired:
        print("CLI error: isolated headless run exceeded 45 seconds; killed without speech or user transcript")
        sys.exit(124)
