#!/usr/bin/env python3
"""Propose a change to a drone's brain: python3 propose-brain-edit.py <drone> "<text>".

The proposal is appended to drones/<drone>/decisions.md as pending. This script
never writes brain.md: only the user's approval in Orbit moves a proposal there.
The context folder is ~/Library/Application Support/Pulsar/context, or
ORBIT_CONTEXT_DIR when set.
"""
import datetime
import fcntl
import json
import os
import re
import secrets
import sys
from pathlib import Path

MAX_TEXT = 2000
HEADER = ('# Decisions log\n\n'
          'Proposed changes to this drone\'s brain. Each entry is pending, approved or rejected.\n'
          'Only an approved entry enters brain.md, and only the user approves.\n')


def fail(message):
    sys.stderr.write('propose-brain-edit: ' + message + '\n')
    sys.exit(2)


def known_drones():
    here = Path(__file__).resolve().parent
    for path in (here.parent / 'cast.json',
                 here.parent / 'macos/Pulsar/Sources/Resources/cast.json',
                 here.parent.parent / 'cast.json'):
        if path.is_file():
            return set(json.loads(path.read_text(encoding='utf-8'))['drones'])
    raise FileNotFoundError('cast.json is missing; reinstall the integration')


def context_root():
    override = os.environ.get('ORBIT_CONTEXT_DIR')
    if override:
        return Path(override).expanduser()
    return Path.home() / 'Library/Application Support/Pulsar/context'


def clean(text):
    text = text.replace('\r\n', '\n').replace('\r', '\n')
    text = re.sub(r'[\x00-\x08\x0b-\x1f\x7f]', '', text)
    return text.strip()


def main():
    if len(sys.argv) != 3:
        fail('usage: propose-brain-edit.py <drone> "<text>"')
    drone, text = sys.argv[1], clean(sys.argv[2])
    try:
        drones = known_drones()
    except (OSError, ValueError, KeyError, TypeError) as error:
        fail(f'cannot read the cast: {error}')
    if drone not in drones:
        fail(f"unknown drone '{drone}' (known: {', '.join(sorted(drones))})")
    if not text:
        fail('the proposal text is empty')
    if len(text) > MAX_TEXT:
        fail(f'the proposal is {len(text)} characters; the limit is {MAX_TEXT}. Split it or shorten it.')

    now = datetime.datetime.now()
    proposal_id = 'p-' + now.strftime('%Y%m%d-%H%M%S') + '-' + secrets.token_hex(2)
    quoted = '\n'.join('> ' + line if line else '>' for line in text.split('\n'))
    entry = (f'\n## {proposal_id}\n- Date: {now.strftime("%Y-%m-%d")}\n- Status: pending\n'
             f'- Drone: {drone}\n\n{quoted}\n')

    folder = context_root() / 'drones' / drone
    try:
        folder.mkdir(parents=True, exist_ok=True)
        (folder / 'knowledge').mkdir(exist_ok=True)
        log = folder / 'decisions.md'
        with open(log, 'a+', encoding='utf-8') as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            handle.seek(0, os.SEEK_END)
            if handle.tell() == 0:
                handle.write(HEADER)
            handle.write(entry)
    except OSError as error:
        fail(f'cannot write the decisions log: {error}')
    print(f'Proposed {proposal_id} for {drone}. It waits in {log} until the user approves or rejects it.')


if __name__ == '__main__':
    main()
