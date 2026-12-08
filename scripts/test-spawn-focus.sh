#!/usr/bin/env bash
# Opt-in acceptance only: actual Claude CLI, READY seed and READY brief.
set -euo pipefail
if [ "${PULSAR_SPAWN_FOCUS_TEST:-}" != 1 ]; then
  echo 'Skipped: set PULSAR_SPAWN_FOCUS_TEST=1 in a logged-in macOS GUI session.'
  exit 0
fi
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/runtime-python.sh"
python3 - "$SCRIPT_DIR" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

scripts = Path(sys.argv[1])
evidence = Path(tempfile.mkdtemp(prefix='pulsar-spawn-focus-'))
print('Evidence: ' + str(evidence), flush=True)
readings = []

def front():
    value = subprocess.check_output(['/usr/bin/lsappinfo', 'front'], text=True).strip()
    readings.append(dict(time=time.time(), front=value))
    (evidence / 'front.json').write_text(json.dumps(readings, indent=2) + '\n')
    if not value or 'NULL' in value:
        raise RuntimeError('lsappinfo front is unavailable; a null front app cannot prove focus preservation')
    return value

try:
    before = front()
    brief = evidence / 'brief.txt'
    brief.write_text('Reply with exactly: READY')
    args = [str(scripts / 'pulsar-spawn'), '--name', 'Pulsar focus acceptance',
            '--mission', 'new', '--cwd', str(Path.home()), '--worktree', 'no',
            '--parent', 'focus-acceptance', '--brief-file', str(brief)]
    with (evidence / 'stdout.json').open('w') as out, (evidence / 'stderr.log').open('w') as err:
        process = subprocess.Popen(args, stdout=out, stderr=err)
        while process.poll() is None:
            current = front()
            if current != before:
                raise RuntimeError('Focus changed during spawn: %s -> %s' % (before, current))
            time.sleep(0.1)
    if process.returncode:
        raise RuntimeError('Spawn failed: ' + (evidence / 'stderr.log').read_text())
    result = json.loads((evidence / 'stdout.json').read_text())
    if not result.get('session_id'):
        raise RuntimeError('No started session: enable automatic starts or approve this READY request in Missions, then rerun')
    # Follow the real brief through completion too; do not count seed-only success.
    transcript = Path(result['transcript'])
    deadline = time.monotonic() + 60
    while True:
        if front() != before:
            raise RuntimeError('Focus changed while delivering READY')
        ready = 0
        for line in transcript.read_text().splitlines():
            row = json.loads(line)
            if row.get('type') == 'assistant':
                for content in row.get('message', {}).get('content', []):
                    if content.get('type') == 'text' and content.get('text', '').strip() == 'READY':
                        ready += 1
        if ready >= 2:
            break
        if time.monotonic() >= deadline:
            raise RuntimeError('Second READY response did not finish within 60 seconds')
        time.sleep(0.1)
    # Keep sampling after completion to catch delayed app activation.
    for _ in range(20):
        time.sleep(0.1)
        if front() != before:
            raise RuntimeError('Focus changed after spawn')
    after = front()
    if before != after:
        raise RuntimeError('Focus changed: %s -> %s' % (before, after))
    print(json.dumps(dict(before=before, after=after, route=result['route'],
                          session_id=result['session_id'], samples=len(readings))))
except (OSError, ValueError, RuntimeError) as error:
    print('FAIL: ' + str(error), file=sys.stderr)
    sys.exit(1)
PY
