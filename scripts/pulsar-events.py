#!/usr/bin/env python3
"""Read Pulsar's local, redacted diagnostics. Never contacts a service."""
import argparse
import datetime as dt
import fnmatch
import json
import os
from collections import deque
from pathlib import Path


def since_time(value):
    try:
        return float(value)
    except ValueError:
        try:
            return dt.datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp()
        except ValueError as error:
            raise argparse.ArgumentTypeError('Use Unix seconds or an ISO-8601 time') from error


def record_event(name, surface, target, props=None, home=None):
    """Bounded local spool; the app imports and mirrors it without contacting a service."""
    import fcntl
    import time
    import uuid
    if name not in ('spawn.request', 'spawn.outcome', 'spawn.launch_intent', 'needs.add', 'needs.resolve'):
        return
    root = Path(home) if home is not None else Path.home()
    directory = root / '.claude/pulsar/events-pending'
    try:
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        with (directory / '.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if sum(1 for _ in directory.glob('*.event.json')) >= 512:
                return
            # Callers pass explicit status/count metadata, never their command,
            # request body, question, answer, title, path, or transcript.
            clean = {'origin': 'cli'}
            for key, value in (props or {}).items():
                if key in ('status', 'ok', 'session_id', 'route') and isinstance(value, (str, bool, int)):
                    clean[key] = str(value)[:64] if isinstance(value, str) else value
            stamp = time.time()
            build = 'unknown'
            metadata = Path(__file__).with_name('events-build.txt')
            if metadata.exists():
                build = metadata.read_text().strip()[:64]
            if build == 'unknown':
                import subprocess
                import re
                try:
                    result = subprocess.run(['/usr/bin/git', '-C', str(Path(__file__).parent), 'rev-parse', '--verify', 'HEAD'], capture_output=True, text=True, timeout=1)
                    candidate = result.stdout.strip()
                    if re.fullmatch('[0-9a-f]{40,64}', candidate):
                        build = candidate
                except (OSError, subprocess.TimeoutExpired):
                    pass
            event = dict(ts=stamp, build=build, name=name, surface=surface[:96], target=str(target)[:128], props=clean)
            filename = f'{int(stamp * 1000000)}-{uuid.uuid4().hex}.event.json'
            temporary = directory / ('.' + filename)
            descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, 'w') as output:
                json.dump(event, output, separators=(',', ':'))
            os.replace(temporary, directory / filename)
    except OSError:
        pass  # Diagnostics must never prevent a spawn or a Needs-you update.


def records(directory):
    # Archives sort chronologically, current day last. Stream bounded lines so a
    # malformed/partial record cannot consume arbitrary memory or break a query.
    files = sorted(directory.glob('events-????-??-??.jsonl')) + [directory / 'events.jsonl']
    for file in files:
        try:
            with file.open('rb') as source:
                while True:
                    line = source.readline(65537)
                    if not line:
                        break
                    if len(line) > 65536:
                        while line and not line.endswith(b'\n'):
                            line = source.readline(65537)
                        continue
                    try:
                        event = json.loads(line)
                        if isinstance(event, dict) and isinstance(event.get('ts'), (int, float)):
                            yield event
                    except (ValueError, UnicodeDecodeError):
                        continue
        except FileNotFoundError:
            continue


def pending_records():
    directory = Path.home() / '.claude/pulsar/events-pending'
    for file in sorted(directory.glob('*.event.json'))[:512]:
        try:
            if file.stat().st_size > 8192:
                continue
            event = json.loads(file.read_text())
            if isinstance(event, dict) and isinstance(event.get('ts'), (int, float)):
                yield event
        except (OSError, ValueError):
            continue


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    tail = sub.add_parser('tail', help='Print the most recent N events')
    tail.add_argument('-n', type=int, default=20)
    query = sub.add_parser('query')
    query.add_argument('--since', required=True, type=since_time)
    query.add_argument('--name', default='*')
    query.add_argument('--surface')
    query.add_argument('--json', action='store_true')
    args = parser.parse_args()
    directory = Path(os.environ.get('PULSAR_EVENTS_DIR', Path.home() / 'Library/Application Support/Pulsar'))
    import itertools
    events = records(directory)
    if "PULSAR_EVENTS_DIR" not in os.environ:
        events = itertools.chain(events, pending_records())
    if args.command == 'tail':
        if not 0 <= args.n <= 10000:
            parser.error('-n must be between 0 and 10000')
        events = deque(events, maxlen=args.n)
    else:
        events = (e for e in events if e['ts'] >= args.since
                  and fnmatch.fnmatchcase(e.get('name', ''), args.name)
                  and (args.surface is None or e.get('surface') == args.surface))
    for event in events:
        if args.command == 'tail' or args.json:
            print(json.dumps(event, separators=(',', ':'), ensure_ascii=False))
        else:
            timestamp = dt.datetime.fromtimestamp(event['ts'], dt.timezone.utc).isoformat()
            print(f"{timestamp} {event.get('name', '')} surface={event.get('surface', '')} target={event.get('target', '')} {json.dumps(event.get('props', {}), ensure_ascii=False)}")


if __name__ == '__main__':
    main()
