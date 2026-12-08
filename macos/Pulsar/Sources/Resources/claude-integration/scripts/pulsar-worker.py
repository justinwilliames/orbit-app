#!/usr/bin/env python3
"""A bounded model worker. Credentials stay in each provider's own tool.

Local HTTP routes produce a proposed text result; they have no connectors or
filesystem tools. Codex OSS is the local route that can execute scoped edits.
"""
import argparse
import importlib.util
import time
import sys
import json
import os
from pathlib import Path
import signal
import subprocess
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def local_request(provider, model, prompt):
    if provider == 'ollama':
        url = 'http://localhost:11434/api/generate'
        body = dict(model=model, prompt=prompt, stream=False)
    else:
        url = 'http://localhost:1234/v1/chat/completions'
        body = dict(model=model, messages=[dict(role='user', content=prompt)], stream=False)
    request = urllib.request.Request(url, data=json.dumps(body).encode(), headers={'Content-Type': 'application/json'})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(request, timeout=300) as response:
        result = json.load(response)
    return result


def observed(command, args):
    child = subprocess.Popen(command, start_new_session=True, stdout=subprocess.PIPE)
    def stop(*_):
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    pending = b''
    def telemetry(line):
        try:
            row = json.loads(line)
            usage = row.get('usage', {})
            if 'total_tokens' in usage:
                args.tokens = int(usage['total_tokens'])
            elif 'input_tokens' in usage and 'output_tokens' in usage:
                args.tokens = int(usage['input_tokens']) + int(usage['output_tokens'])
            if row.get('type') == 'result' and row.get('is_error') is True:
                args.failed_result = True
            if isinstance(row.get('modelUsage'), dict) and len(row['modelUsage']) == 1:
                args.actual_model = next(iter(row['modelUsage']))
        except (ValueError, TypeError, AttributeError):
            pass
    while True:
        chunk = child.stdout.read1(16384)
        if not chunk:
            break
        sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
        pending += chunk
        while b'\n' in pending:
            line, pending = pending.split(b'\n', 1)
            telemetry(line)
        if len(pending) > 1048576:
            pending = b''
    if pending:
        telemetry(pending)
    return child.wait()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--provider', choices=['claude', 'codex', 'codexOSS', 'ollama', 'lmstudio'], required=True)
    for flag in ['model', 'effort', 'cwd', 'id']:
        parser.add_argument('--' + flag, required=True)
    parser.add_argument('--home', default=str(Path.home()))
    parser.add_argument('--brief-file')
    parser.add_argument('--kind', default='reasoning')
    parser.add_argument('--command-json')
    parser.add_argument('--worktree', action='store_true')
    parser.add_argument('--executable')
    parser.add_argument('--permission-mode', choices=['default', 'acceptEdits', 'plan'], default='acceptEdits')
    parser.add_argument('--name', default='Pulsar worker')
    parser.add_argument('--local-provider', choices=['ollama', 'lmstudio'], default='ollama')
    args = parser.parse_args()
    started = time.monotonic()
    args.tokens = None
    args.actual_model = args.model
    args.failed_result = False
    code = 1
    try:
        code = work(args)
        return code
    finally:
        spec = importlib.util.spec_from_file_location('routing', Path(__file__).with_name('pulsar-routing.py'))
        routing = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(routing)
        routing.record_outcome(Path(args.home), args.kind, args.actual_model,
                               'pass' if code == 0 and not args.failed_result else 'fail',
                               (time.monotonic() - started) / 60, tokens=args.tokens, session=args.id)


def work(args):
    cwd = Path(args.cwd).resolve(strict=True)
    if args.provider == 'claude':
        command = json.loads(args.command_json)
        if not isinstance(command, list) or not all(isinstance(s, str) for s in command):
            raise ValueError('Invalid CLI argument vector')
        return observed([args.executable] + command, args)
    brief = Path(args.brief_file).read_text()
    if args.provider in ['ollama', 'lmstudio']:
        result = local_request(args.provider, args.model, brief)
        if args.provider == 'ollama':
            if 'eval_count' in result and 'prompt_eval_count' in result:
                args.tokens = result['eval_count'] + result['prompt_eval_count']
            text = result['response']
        else:
            args.tokens = result.get('usage', {}).get('total_tokens')
            text = result['choices'][0]['message']['content']
        print(text, flush=True)
        return 0
    if args.worktree:
        worktree = cwd / '.pulsar-worktrees' / args.id
        worktree.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['git', '-C', str(cwd), 'worktree', 'add', '--detach', str(worktree), 'HEAD'], check=True)
        cwd = worktree
    command = [str(Path(__file__).resolve().parent / 'codex.sh'), args.brief_file,
               '--skip-git-repo-check', '--json', '-C', str(cwd), '-s', 'read-only' if args.permission_mode == 'plan' else 'workspace-write', '-m', args.model,
               '-c', 'model_reasoning_effort="' + args.effort + '"']
    if args.provider == 'codexOSS':
        command += ['--oss', '--local-provider', args.local_provider]
    env = dict(os.environ)
    # Let process discovery join this worker to the launcher's existing lane.
    env['PULSAR_CODEX_WORKER_ID'] = args.id
    env['PULSAR_PERMISSION_MODE'] = args.permission_mode
    env['PULSAR_PERMISSION_MCP_CONFIG'] = json.dumps({'mcpServers': {'pulsar_permissions': {
        'command': str(Path(__file__).resolve().parent / 'pulsar-permissions'),
        'args': ['--session', args.id, '--name', args.name, '--cwd', str(cwd)]}}})
    if args.executable:
        env['CODEX_BIN'] = args.executable
    os.environ.update(env)
    return observed(command, args)


if __name__ == '__main__':
    raise SystemExit(main())
