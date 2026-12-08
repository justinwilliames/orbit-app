#!/usr/bin/env python3
"""CLI boundary contract, always isolated from the owner's inbox."""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

CLI = Path(__file__).resolve().parent / 'pulsar-needs'


class NeedsCLI(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pulsar-needs-test-')
        self.addCleanup(self.temp.cleanup)
        self.environment = dict(os.environ, HOME=self.temp.name)
        self.environment.pop('CLAUDE_CODE_SESSION_ID', None)
        self.path = Path(self.temp.name) / '.claude/pulsar/asks.json'

    def run_cli(self, *args, ok=True):
        result = subprocess.run([str(CLI), *args], env=self.environment, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, ok, result.stderr)
        return json.loads(result.stdout) if ok else result

    def add(self, id='sample', **kwargs):
        return self.run_cli('add', '--id', id, '--title', 'Choose direction', '--question', 'Ocean or forest?', '--option', 'Ocean', '--option', 'Forest', **kwargs)

    def test_round_trip_versions_and_resolve(self):
        first = self.add()
        self.assertIs(type(first['version']), int)
        self.assertEqual(first['waiting_on'], 'user')
        self.assertEqual(self.add()['version'], 2)
        self.assertEqual(self.run_cli('list')['schema'], 2)
        self.assertEqual(len(self.run_cli('list')['asks']), 1)
        self.assertEqual(self.run_cli('resolve', '--id', 'sample', '--note', 'Handled')['state'], 'done')
        self.assertEqual(self.run_cli('list')['asks'][0]['note'], 'Handled')

    def test_target_defaults_to_the_calling_session(self):
        self.assertEqual(self.add('bare')['target'], {})
        self.environment['CLAUDE_CODE_SESSION_ID'] = '11111111-2222-3333-4444-555555555555'
        self.assertEqual(self.add('own')['target'], {'cli_session_id': '11111111-2222-3333-4444-555555555555'})
        named = self.run_cli('add', '--id', 'named', '--title', 'A', '--question', 'B?', '--session', 'chosen-session')
        self.assertEqual(named['target'], {'cli_session_id': 'chosen-session'})

    def test_invalid_input_preserves_file(self):
        self.add()
        original = self.path.read_bytes()
        for args in [('add', '--id', '', '--title', 'Sample', '--question', 'Choose?'),
                     ('add', '--id', 'new', '--title', 'Sample', '--question', 'Choose?', '--option', 'A', '--option', 'A'),
                     ('add', '--id', 'new', '--title', 'Sample', '--question', 'Choose?', '--kind', 'approve_outward'),
                     ('resolve', '--id', 'missing')]:
            self.run_cli(*args, ok=False)
            self.assertEqual(self.path.read_bytes(), original)
        document = json.loads(original)
        document['asks'][0]['version'] = '2'
        self.path.write_text(json.dumps(document))
        listed = self.run_cli('list')
        self.assertEqual(listed['asks'], [])
        self.assertEqual(listed['invalid'][0]['id'], 'sample')

    def test_one_bad_row_never_blocks_the_rest(self):
        bad = dict(self.add('old'), kind='approve_outward')
        self.path.write_text(json.dumps({'schema': 2, 'asks': [bad, 'junk']}))
        self.add('new')
        listed = self.run_cli('list')
        self.assertEqual([a['id'] for a in listed['asks']], ['new'])
        self.assertEqual(len(listed['invalid']), 2)
        self.assertEqual(json.loads(self.path.read_text())['asks'][:2], [bad, 'junk'])
        self.assertEqual(self.run_cli('resolve', '--id', 'old')['state'], 'done')

    def test_existing_inline_previews_survive_new_pushes(self):
        row = self.add()
        row['kind'] = 'approve_outward'
        row['preview'] = {'text': 'Sample draft', 'sha256': hashlib.sha256(b'Sample draft').hexdigest()}
        self.path.write_text(json.dumps({'schema': 2, 'asks': [row]}))
        self.add('second')
        self.assertEqual(self.run_cli('list')['asks'][0]['preview']['text'], 'Sample draft')

    def test_concurrent_writers_do_not_lose_asks(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(self.add, [str(n) for n in range(12)]))
        self.assertEqual(len(self.run_cli('list')['asks']), 12)
        self.assertFalse(list(self.path.parent.glob('.asks-*')))


if __name__ == '__main__':
    unittest.main()
