#!/usr/bin/env python3
"""Offline persona-off contract: fake curl; no daemon, accounts, speech or network."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parent.parent
with tempfile.TemporaryDirectory(prefix="pulsar-polish-") as directory:
    root = Path(directory)
    tools = root / "bin"
    tools.mkdir()
    curl = tools / "curl"
    curl.write_text('''#!/usr/bin/env python3
import os, sys
if sys.argv[-1].endswith("/settings"):
    print(os.environ["PULSAR_SETTINGS_JSON"])
else:
    print("{}")
''')
    curl.chmod(0o755)
    env = dict(os.environ, PATH=str(tools) + ":" + os.environ["PATH"], PULSAR_SETTINGS_JSON='{"personas_enabled":false,"muted":false}',
               PULSAR_TOKEN_FILE=str(root / "absent-token"))
    # Child-process fixture home and empty session refs keep all account/config reads isolated.
    env.update(HOME=str(root), PULSAR_SEAT="", CLAUDE_CODE_HOST_SESSION_ID="", CLAUDE_CODE_SESSION_ID="", CLAUDE_SESSION_ID="")
    result = subprocess.run(["bash", str(repo / "scripts/session-start-voice.sh")], input='{}', text=True,
                            capture_output=True, check=True, env=env, timeout=8)
    directive = json.loads(result.stdout)["hookSpecificOutput"]["additionalContext"]
    assert "Use plain role titles only" in directive
    assert "default voice for every role" in directive
    assert "No drone borrows" not in directive
    assert "warm, encouraging" not in directive
    assert "jokes, references or catchphrases" in directive
    cast = json.loads((repo / "macos/Pulsar/Sources/Resources/cast.json").read_text())
    block = subprocess.run(["python3", str(repo / "scripts/cast-data.py"), "--all"], env=env,
                           text=True, capture_output=True, check=True).stdout
    for category, drone in cast["drones"].items():
        assert drone["role"] in block
        # Every block is labelled with the role title. The seat's role title is its name ("Pulsar",
        # cast.json), so the persona-name check applies only where the two differ.
        assert f"{drone['role']} (--agent {category})" in block
        assert drone["name"] == drone["role"] or f"{drone['name']} (--agent" not in block
        personality = drone.get("personality", {})
        assert not personality.get("bio") or personality["bio"] not in directive
    assert "personas_enabled" in (repo / "macos/Pulsar/Sources/HTTPServer/PulsarHTTPServer.swift").read_text()
    print("Persona-off directive and cast-data: all ten roles, neutral voice, no persona bios; offline fixtures passed.")
