#!/usr/bin/env bash
# Opt-in real Claude turn. Requires Pulsar running, Setup hooks installed, CLI login,
# and automatic session starts enabled. No settings or tool permissions are changed.
set -euo pipefail
if [[ "${PULSAR_SPAWN_PERMISSION_TEST:-0}" != 1 ]]; then
  echo 'SKIP: set PULSAR_SPAWN_PERMISSION_TEST=1 for the real Claude permission smoke test.'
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
token = (home / '.pulsar/daemon-token').read_text().strip()
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def sessions():
    request = urllib.request.Request('http://127.0.0.1:7865/sessions', headers={'X-Pulsar-Token': token})
    with opener.open(request, timeout=1) as response:
        return json.load(response)['sessions']

sessions()  # Fail before a paid turn if the daemon isn't available.
# Keep artifacts and the allocated session available for manual inspection on failure.
project = Path(tempfile.mkdtemp(prefix='pulsar-permission-test-', dir=home / '.claude/pulsar'))
brief = project / 'brief.txt'
brief.write_text('Run `echo READY` with Bash and reply with its output')
result = subprocess.run([os.environ['PULSAR_SPAWN_SCRIPT'], '--name', 'Permission smoke test',
    '--mission', 'new', '--cwd', str(project), '--worktree', 'no', '--brief-file', str(brief),
    '--parent', 'permission-smoke-test'], capture_output=True, text=True, timeout=40)
if result.returncode:
    raise SystemExit(result.stderr)
reply = json.loads(result.stdout)
sid = reply.get('session_id')
if not sid:
    raise SystemExit('FAIL: launch was queued; enable automatic session starts before opting in again')
transcript = Path(reply['transcript'])
print('Testing session ' + sid + '; artifacts: ' + str(project), flush=True)
# Model/startup latency is separate: enforce <5 seconds from the first Bash
# attempt (PreToolUse or transcript tool_use), not from starting the READY seed.
startup_deadline = time.monotonic() + 120
bash_seen = None
while time.monotonic() < startup_deadline:
    uses = set()
    rows = []
    for line in transcript.read_text().splitlines():
        try:
            rows.append(json.loads(line))
        except ValueError:
            pass
    for row in rows:
        content = row.get('message', {}).get('content', [])
        for block in content if isinstance(content, list) else []:
            if block.get('type') == 'tool_use' and block.get('name') == 'Bash':
                uses.add(block['id'])
    for row in rows:
        content = row.get('message', {}).get('content', [])
        for block in content if isinstance(content, list) else []:
            if (block.get('type') == 'tool_result' and block.get('tool_use_id') in uses
                    and not block.get('is_error', False) and 'READY' in str(block.get('content', ''))):
                if bash_seen is not None and time.monotonic() - bash_seen >= 5:
                    raise SystemExit('FAIL: Bash completed after the five-second deadline')
                print('PASS: Bash returned READY')
                raise SystemExit(0)
    live = next((r for r in sessions() if r['id'] == sid or r.get('cliSessionId') == sid), None)
    call = (live or {}).get('pendingToolCall') or {}
    if uses or call.get('tool') == 'Bash':
        bash_seen = bash_seen or time.monotonic()
    if live and live['state'] == 'waiting_on_user' and (live.get('tool') == 'Bash' or call.get('tool') == 'Bash'):
        if bash_seen is not None and time.monotonic() - bash_seen >= 5:
            raise SystemExit('FAIL: waiting appeared after the five-second deadline')
        print('PASS: /sessions shows Waiting on you: ' + call.get('command', 'Bash'))
        raise SystemExit(0)
    if bash_seen is not None and time.monotonic() - bash_seen >= 5:
        raise SystemExit('FAIL: Bash neither completed nor appeared as waiting within five seconds')
    time.sleep(0.1)
raise SystemExit('FAIL: no Bash attempt within 120 seconds; inspect session ' + sid)
PY
