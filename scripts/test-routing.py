#!/usr/bin/env python3
"""Policy/adapter parity and discovery tests: fake tools and no sockets."""
import importlib.util
import json
from pathlib import Path
import tempfile
import os
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('routing', Path(__file__).with_name('pulsar-routing.py'))
routing = importlib.util.module_from_spec(spec)
spec.loader.exec_module(routing)


class RoutingTests(unittest.TestCase):
    def setUp(self):
        # Assert bundled defaults independently of the user's approved policy.
        home = tempfile.TemporaryDirectory(prefix='routing-policy-fixture-')
        self.addCleanup(home.cleanup)
        patcher = patch.object(routing.Path, 'home', return_value=Path(home.name))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_every_kind_claude_only_and_optional_providers(self):
        claude = dict(id='claude', available=True)
        full = [claude, dict(id='codex', available=True), dict(id='ollama', available=True, models=['local'])]
        for kind in routing.policy()['tasks']:
            route = routing.resolve(kind, [claude])
            self.assertEqual(route['provider'], 'claude', kind)
            self.assertNotIn('fable', route['model'])
            selected = routing.resolve(kind, full)
            if kind in ['coding', 'tests']:
                self.assertEqual(selected['model'], 'gpt-6.1-sol')
            if kind == 'review':
                self.assertEqual(selected['model'], 'gpt-6-astra')
            self.assertEqual(routing.resolve(kind, full, outward=True)['provider'], 'claude')

    def test_fit_quota_exhaustion_fable_and_large_surface(self):
        claude = dict(id='claude', available=True, remaining=0.01)
        codex = dict(id='codex', available=True, remaining=1)
        self.assertEqual(routing.resolve('architecture', [claude, codex])['provider'], 'claude')
        codex['remaining'] = 0
        self.assertEqual(routing.resolve('coding', [claude, codex])['model'], 'claude-sonnet-5-5')
        self.assertEqual(routing.resolve('reasoning', [claude], explicit='fable')['model'], 'claude-fable-5-1')
        claude['modelRemaining'] = {'claude-fable-5-1': 0}
        self.assertEqual(routing.resolve('reasoning', [claude], explicit='fable')['model'], 'claude-opus-5-5')
        route = routing.resolve('coding', [claude], triage=dict(requiredReadTokens=280000))
        self.assertTrue(route['largeContext'])
        with self.assertRaises(ValueError):
            routing.resolve('outward', [codex], explicit='gpt-6.1-sol')

    def test_claude_only_discovery_and_login_output_never_retained(self):
        class Output:
            returncode = 0
            stdout = b'{"loggedIn":true}'
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(routing.subprocess, 'run', return_value=Output()), \
             patch.object(routing.shutil, 'which', return_value=None), \
             patch.object(routing, 'local_models', return_value=[]), \
             patch.dict(routing.os.environ, {}, clear=True):
            health = routing.discover(Path(directory), '/fake/claude')
            self.assertEqual([p['id'] for p in health if p['available']], ['claude'])
            self.assertNotIn('stdout', json.dumps(health))
            for kind in routing.policy()['tasks']:
                self.assertEqual(routing.resolve(kind, health)['provider'], 'claude')

    def test_discovery_uses_pinned_clean_environment_without_reauthenticating_claude(self):
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(routing.subprocess, 'run') as run, \
             patch.object(routing.shutil, 'which', return_value='/fake/codex'), \
             patch.object(routing, 'local_models', return_value=[]):
            run.return_value = subprocess.CompletedProcess([], 0, b'Logged in', b'')
            environment = dict(HOME=directory, PATH='/usr/bin:/bin', CLAUDE_CONFIG_DIR=directory + '/account')
            health = routing.discover(Path(directory), '/fake/claude', environment=environment, claude_connected=True)
            self.assertTrue(health[0]['available'])
            run.assert_called_once()
            self.assertEqual(run.call_args.args[0], ['/fake/codex', 'login', 'status'])
            self.assertEqual(run.call_args.kwargs['env'], environment)

    def test_failed_and_malformed_local_model_lists_are_unavailable(self):
        class Response:
            status = 200
            def __enter__(self): return self
            def __exit__(self, *args): pass
            def read(self, count): return b'{"models":[{"name":"small"}]}'
        class Opener:
            def open(self, *args, **kwargs): return Response()
        self.assertEqual(routing.local_models('ollama', Opener()), ['small'])
        class Offline:
            def open(self, *args, **kwargs): raise OSError('offline')
        self.assertEqual(routing.local_models('lmstudio', Offline()), [])

    def test_worker_preserves_plan_mode_account_and_permission_bridge(self):
        spec = importlib.util.spec_from_file_location('worker', Path(__file__).with_name('pulsar-worker.py'))
        worker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(worker)
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {'CLAUDE_CONFIG_DIR': directory + '/work'}):
            root = Path(directory)
            brief = root / 'brief.txt'
            brief.write_text('Review only')
            args = type('Args', (), dict(provider='codex', brief_file=str(brief), model='gpt-6.1-sol', effort='medium',
                        cwd=directory, id='review-worker', home=directory, permission_mode='plan', name='Review only',
                        worktree=False, executable='/fake/codex', local_provider='ollama'))()
            def observe(command, _):
                self.assertEqual(command[command.index('-s') + 1], 'read-only')
                self.assertEqual(os.environ['CLAUDE_CONFIG_DIR'], directory + '/work')
                self.assertEqual(os.environ['PULSAR_PERMISSION_MODE'], 'plan')
                config = json.loads(os.environ['PULSAR_PERMISSION_MCP_CONFIG'])
                self.assertIn('review-worker', config['mcpServers']['pulsar_permissions']['args'])
                return 0
            with patch.object(worker, 'observed', side_effect=observe):
                self.assertEqual(worker.work(args), 0)

    def test_codex_wrapper_falls_back_to_claude_without_codex_or_credentials(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fake = root / 'claude'
            fake.write_text('''#!/bin/bash
if [ "$1" = auth ]; then echo '{"loggedIn":true}'; exit 0; fi
printf '%s\\n' "$@" > "$PULSAR_CAPTURE"
cat >/dev/null
echo DONE
''')
            fake.chmod(0o700)
            brief = root / 'brief.txt'
            brief.write_text('Repair pagination\nA precise scoped patch.')
            capture = root / 'argv'
            env = dict(HOME=str(root), PATH='/usr/bin:/bin', CLAUDE_BIN=str(fake),
                       CODEX_BIN=str(root / 'missing-codex'), PULSAR_CAPTURE=str(capture), PULSAR_CODEX='off')
            wrapper = str(Path(__file__).with_name('codex.sh'))
            for model, expected in [('gpt-6.1-sol', 'claude-sonnet-5-5'), ('gpt-6-astra', 'claude-opus-5-5')]:
                result = subprocess.run([wrapper, str(brief), '-m', model], env=env,
                                        capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(expected, capture.read_text())
                self.assertIn('acceptEdits', capture.read_text())
                self.assertNotIn('bypassPermissions', capture.read_text())
            env['PULSAR_PERMISSION_MODE'] = 'plan'
            env['PULSAR_PERMISSION_MCP_CONFIG'] = '{"mcpServers":{"pulsar_permissions":{}}}'
            result = subprocess.run([wrapper, str(brief), '-m', 'gpt-6.1-sol'], env=env, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('plan', capture.read_text())
            self.assertIn('mcp__pulsar_permissions__approve', capture.read_text())
            self.assertIn(env['PULSAR_PERMISSION_MCP_CONFIG'], capture.read_text())


if __name__ == '__main__':
    unittest.main()
