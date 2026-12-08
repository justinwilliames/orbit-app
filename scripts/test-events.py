#!/usr/bin/env python3
"""Offline CLI acceptance: rotated files, all filters, tail and partial writes."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

script = Path(__file__).with_name('pulsar-events')
with tempfile.TemporaryDirectory(prefix='pulsar-events-cli-') as temporary:
    directory = Path(temporary)
    rows = [dict(ts=1000, build='fixture', name='map.scroll', surface='map', target='map', props={}),
            dict(ts=2000, build='fixture', name='action', surface='settings', target='fixture', props={}),
            dict(ts=3000, build='fixture', name='map.render', surface='map', target='map', props={})]
    (directory / 'events-1970-01-01.jsonl').write_text(json.dumps(rows[0]) + '\n')
    (directory / 'events.jsonl').write_text('\n'.join(map(json.dumps, rows[1:])) + '\n{"partial":')
    environment = dict(os.environ, PULSAR_EVENTS_DIR=str(directory))

    def run(*args):
        output = subprocess.check_output([str(script), *args], env=environment, text=True)
        return [json.loads(line) for line in output.splitlines()]

    assert run('query', '--since', '1001', '--name', 'map.*', '--surface', 'map', '--json') == [rows[2]]
    assert run('query', '--since', '1970-01-01T00:16:40Z', '--name', 'map.s*', '--json') == [rows[0]]
    assert run('query', '--since', '1000', '--surface', 'settings', '--json') == [rows[1]]
    assert run('query', '--since', '3001', '--json') == []
    assert run('tail', '-n', '2') == rows[1:]
    assert run('tail', '-n', '0') == []
    assert subprocess.run([str(script), 'tail', '-n', '-1'], env=environment, capture_output=True).returncode != 0
print('Events CLI: all filters, rotated files, partial writes and bounded tail passed.')

with tempfile.TemporaryDirectory(prefix='pulsar-events-spool-') as temporary:
    import runpy
    helper = runpy.run_path(str(script.with_suffix('.py')))
    helper['record_event']('spawn.outcome', 'launcher', 'fixture-request',
                           {'status': 'started', 'transcript': 'private'}, home=temporary)
    files = list((Path(temporary) / '.claude/pulsar/events-pending').glob('*.event.json'))
    assert len(files) == 1
    event = json.loads(files[0].read_text())
    assert event['name'] == 'spawn.outcome' and event['props']['status'] == 'started'
    assert 'transcript' not in event['props'] and event['build'] != 'unknown'
print('Events spool: occurrence metadata and build retained; payload fields excluded.')
