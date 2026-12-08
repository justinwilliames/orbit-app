#!/usr/bin/env python3
"""Offline adapter for the same policy.json consumed by Sources/Routing.

No credential files are opened. Login output is matched and discarded.
"""
import datetime
import argparse
import fcntl
import re
import stat
import json
import os
from pathlib import Path
import shutil
import subprocess
import urllib.request


def policy():
    approved = Path.home() / '.claude/pulsar/delegation/policy.json'
    if approved.is_file():
        return json.loads(approved.read_text())
    base = Path(__file__).resolve().parent
    for path in [base.parent / 'skills/orbit-delegation/policy.json',
                 base.parent.parent / 'orbit-delegation/policy.json',
                 # Compat: installs from before the Orbit skill rename.
                 base.parent.parent / 'pulsar-delegation/policy.json']:
        if path.is_file():
            return json.loads(path.read_text())
    raise ValueError('Pulsar routing policy missing; run Setup')


def resolve(kind, providers, explicit=None, triage=None, outward=False):
    table = policy()
    trial_kinds = {'summary', 'lookup', 'classify', 'lint', 'rename', 'mechanical'}
    if kind not in table['tasks']:
        raise ValueError('Unknown task kind')
    claude_only = outward or table['tasks'][kind].get('claudeOnly', False)
    if outward:
        kind = 'outward'
    triage = triage or {}
    if triage.get('requiredReadTokens', 0) > 150000 and triage.get('irreducibleReadSurface', True):
        kind = 'large-surface'
    rule = table['tasks'][kind]
    tiers = list(rule['tiers'])
    if explicit:
        aliases = dict(opus='opus', sonnet='sonnet', haiku='haiku', fable='fable',
                       **{'opus[1m]': 'opus1m', 'sonnet[1m]': 'sonnet'})
        key = aliases.get(explicit) or next((k for k, m in sorted(table['models'].items()) if m['model'] == explicit), None)
        if kind == 'large-surface' and explicit in ['opus', 'opus[1m]', 'claude-opus-5-5']:
            key = 'opus1m'
        model = table['models'].get(key, {})
        if model.get('trial') and (claude_only or kind not in trial_kinds):
            raise ValueError('Trial models are restricted to low-risk tasks')
        if not model or (claude_only and model['provider'] != 'claude') or (kind == 'large-surface' and not model.get('largeContext')):
            raise ValueError('Requested model does not fit task or live-work boundary')
        tiers.insert(0, [key])
    for tier_index, tier in enumerate(tiers):
        candidates = []
        for key in tier:
            model = table['models'][key]
            provider = model['provider']
            if model.get('trial') and (claude_only or kind not in trial_kinds):
                continue
            if model.get('explicitOnly') and not explicit:
                continue
            if claude_only and provider != 'claude':
                continue
            if provider in ['ollama', 'lmstudio', 'codexOSS'] and not rule.get('localEligible'):
                continue
            health = next((p for p in providers if p['id'] == provider), {})
            if not health.get('available'):
                continue
            quarantined = {m['model'] for m in table['models'].values() if m['provider'] == provider and m.get('trial')}
            target = (sorted(set(health.get('models') or []) - quarantined) or [None])[0] if model['model'] == '*' else model['model']
            if not target or (health.get('models') is not None and target not in health['models']):
                continue
            left = (health.get('modelRemaining') or {}).get(target, health.get('remaining'))
            if left is not None and left <= 0:
                continue
            why = ('trial, low-risk only; ' if model.get('trial') else '')
            why += ('best fit unavailable or exhausted; ' if tier_index else '')
            why += ('explicit model request; ' if explicit and tier_index == 0 else '') + rule['why']
            label = model['label'] + (' ' + target if model['model'] == '*' else '')
            candidates.append((dict(provider=provider, model=target, label=label, effort=model['effort'],
                                    why=why, largeContext=model.get('largeContext', False)), left))
        if candidates:
            # Don't invent a quota for unknown providers. Stable table order wins then.
            if all(c[1] is not None for c in candidates):
                candidates.sort(key=lambda c: -c[1])
            return candidates[0][0]
    raise ValueError('No healthy route with usage left; connect Claude Code or wait for reset')


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def local_models(provider, opener=None):
    endpoint = 'http://localhost:11434/api/tags' if provider == 'ollama' else 'http://localhost:1234/v1/models'
    opener = opener or urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    try:
        with opener.open(endpoint, timeout=1) as response:
            if response.status != 200:
                return []
            data = json.loads(response.read(1048577))
        field, name = ('models', 'name') if provider == 'ollama' else ('data', 'id')
        if not isinstance(data, dict) or not isinstance(data.get(field), list):
            return []
        return sorted(row[name] for row in data[field] if isinstance(row, dict) and isinstance(row.get(name), str) and row[name])
    except (OSError, ValueError, KeyError, TypeError):
        return []


def discover(home, claude, explicit=None, environment=None, claude_connected=None):
    def run(argv):
        try:
            return subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, timeout=5, env=environment)
        except (OSError, subprocess.TimeoutExpired):
            return None
    auth = run([claude, 'auth', 'status']) if claude and claude_connected is None else None
    try:
        connected = auth is not None and auth.returncode == 0 and json.loads(auth.stdout).get('loggedIn') is True
    except (ValueError, AttributeError):
        connected = False
    if claude_connected is not None:
        connected = claude_connected
    result = [dict(id='claude', available=connected)]
    # Explicit Claude launches need no optional-provider probes.
    if explicit and (explicit.startswith('claude-') or explicit in ['opus', 'sonnet', 'haiku', 'fable', 'opus[1m]', 'sonnet[1m]']):
        return usage(home, result)
    codex = os.environ.get('CODEX_BIN') or shutil.which('codex')
    health = dict(id='codex', available=False, executable=codex)
    if codex and os.environ.get('PULSAR_CODEX') != 'off':
        auth = run([codex, 'login', 'status'])
        status = (auth.stdout + auth.stderr).decode(errors='replace').lower() if auth else ''
        health['available'] = auth is not None and auth.returncode == 0 and 'logged in' in status and 'not logged in' not in status
        cache = home / '.codex/models_cache.json'
        if cache.exists():
            try:
                health['models'] = [row['slug'] for row in json.loads(cache.read_text())['models']]
            except (OSError, KeyError, ValueError, TypeError):
                health['models'] = []
        health['remaining'] = codex_usage(home)
    result.append(health)
    for provider in ['ollama', 'lmstudio']:
        models = local_models(provider)
        result.append(dict(id=provider, available=bool(models), models=models))
    oss = os.environ.get('PULSAR_OSS_MODEL')
    provider = os.environ.get('PULSAR_OSS_PROVIDER', 'ollama')
    if oss and codex and any(p['id'] == provider and oss in p.get('models', []) for p in result):
        result.append(dict(id='codexOSS', available=True, models=[oss], executable=codex, localProvider=provider))
    return usage(home, result)


def codex_usage(home):
    import time
    try:
        files = [p for p in (home / '.codex/sessions').rglob('*.jsonl') if time.time() - p.stat().st_mtime < 300]
        latest = max(files, key=lambda p: p.stat().st_mtime)
        with latest.open('rb') as source:
            source.seek(max(0, latest.stat().st_size - 262144))
            lines = source.read().splitlines()
        for line in reversed(lines):
            try:
                limits = json.loads(line).get('payload', {}).get('rate_limits')
                if limits:
                    values = [max(0, min(1, 1 - w['used_percent'] / 100)) for k in ['primary', 'secondary']
                              if (w := limits.get(k)) and w.get('resets_at', time.time() + 1) > time.time()]
                    return min(values) if values else None
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
    except (OSError, ValueError):
        return None


def usage(home, result):
    try:
        snapshots = json.loads((home / '.claude/pulsar/provider-usage.json').read_text())
        for snapshot in snapshots:
            date = datetime.datetime.fromisoformat(snapshot['checkedAt'].replace('Z', '+00:00'))
            age = (datetime.datetime.now(datetime.timezone.utc) - date).total_seconds()
            if 0 <= age < 300:
                for health in result:
                    if health['id'] == snapshot['id']:
                        health.update({k: snapshot[k] for k in ['remaining', 'modelRemaining'] if k in snapshot})
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return result


def record_outcome(home, kind, model, outcome, minutes, tests_passed=None, gates_passed=None, tokens=None, session=None):
    """Append actual completion/verification evidence. Unknown checks remain JSON null."""
    if kind not in policy()['tasks'] or outcome not in ['pass', 'fail', 'rework']:
        raise ValueError('Invalid routing outcome')
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._/:-]{0,159}', model):
        raise ValueError('Invalid model identifier')
    import math
    if not math.isfinite(minutes) or minutes < 0 or (tokens is not None and tokens < 0):
        raise ValueError('Invalid outcome measurement')
    row = dict(at=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
               kind=kind, model=model, outcome=outcome, tests_passed=tests_passed,
               gates_passed=gates_passed, minutes=minutes)
    if tokens is not None:
        row['tokens'] = tokens
    if session:
        row['session'] = session
    path = home / '.claude/pulsar/routing-outcomes.jsonl'
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'a') as out:
        info = os.fstat(out.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise ValueError('Outcome log must be an owned regular file')
        fcntl.flock(out, fcntl.LOCK_EX)
        os.fchmod(out.fileno(), 0o600)
        out.write(json.dumps(row, sort_keys=True) + '\n')
        out.flush()
        os.fsync(out.fileno())


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Record independently verified routing outcomes')
    parser.add_argument('--kind', required=True)
    parser.add_argument('--model', required=True)
    parser.add_argument('--outcome', choices=['pass', 'fail', 'rework'], required=True)
    parser.add_argument('--minutes', type=float, required=True)
    parser.add_argument('--tokens', type=int)
    parser.add_argument('--session')
    parser.add_argument('--tests-passed', choices=['true', 'false'])
    parser.add_argument('--gates-passed', choices=['true', 'false'])
    args = parser.parse_args()
    record_outcome(Path.home(), args.kind, args.model, args.outcome, args.minutes,
                   None if args.tests_passed is None else args.tests_passed == 'true',
                   None if args.gates_passed is None else args.gates_passed == 'true', args.tokens, args.session)
