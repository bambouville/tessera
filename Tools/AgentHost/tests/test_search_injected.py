"""Real ReadWorker search without a service socket; synthetic transcripts only."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest

DRIVER = str(Path(sys.argv.pop(1)).resolve())
SESSION = '00000000-0000-0000-0000-000000000001'


class InjectedSearchTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='tessera-search-injected-')
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve()
        environment = dict(os.environ, CLAUDE_CONFIG_DIR=str(self.root / 'claude'),
                           CODEX_HOME=str(self.root / 'codex'), PI_CODING_AGENT_DIR=str(self.root / 'pi'))
        self.process = subprocess.Popen([DRIVER, str(self.root / 'unused.db')], env=environment,
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.sequence = 0

    def tearDown(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=5)
        self.process.stdout.close()
        self.process.stderr.close()

    def call(self, **request):
        self.sequence += 1
        request['id'] = f'request-{self.sequence}'
        self.process.stdin.write(json.dumps(dict(operation='worker', request=json.dumps(request))) + '\n')
        self.process.stdin.flush()
        self.assertTrue(select.select([self.process.stdout], [], [], 10)[0], 'worker deadline')
        reply = json.loads(self.process.stdout.readline())
        self.assertIn('frames', reply, reply)
        frames = reply['frames']
        self.assertFalse(reply.get('failed'), frames)
        return frames

    def resolve(self, rows, provider='claude'):
        path = (self.root / 'claude/projects/project' / f'{SESSION}.jsonl' if provider == 'claude'
                else self.root / 'codex/sessions' / f'rollout-{SESSION}.jsonl')
        path.parent.mkdir(parents=True)
        path.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        frames = self.call(kind='resolve', provider=provider, transcriptRef=str(path))
        self.assertEqual(frames[0]['kind'], 'resolved', frames)
        return frames[0]['thread']

    @staticmethod
    def message(identifier, parent, text, meta=False):
        return dict(type='user', uuid=identifier, parentUuid=parent, isMeta=meta,
                    message=dict(role='user', content=text))

    def test_hidden_match_cannot_spend_limit_one(self):
        thread = self.resolve([self.message('shown', None, 'needle visible'),
                               self.message('hidden', 'shown', 'needle injected', True)])
        frames = self.call(kind='search', query='needle', threads=[thread], limit=1)
        records = [frame for frame in frames if frame['kind'] == 'search.record']
        self.assertEqual([row['providerRecordID'] for row in records], ['shown'])
        self.assertEqual(frames[-1]['records'], 1)
        self.assertEqual(frames[-1]['scannedRecords'], 2)
        self.assertNotIn('cursor', frames[-1])

    def test_hidden_matches_do_not_spend_reply_room_or_break_resume(self):
        rows, expected, parent = [], [], None
        for index in range(40):
            visible = f'visible-{index}'
            rows.append(self.message(visible, parent, f'needle shown {index} ' + 'x' * 16000))
            expected.append(visible)
            parent = f'hidden-{index}'
            rows.append(self.message(parent, visible, 'needle injected ' + 'z' * 16000, True))
        # The newest displayed match follows a hidden match in file order too.
        rows.append(self.message('newest', parent, 'needle newest'))
        expected.append('newest')
        thread = self.resolve(rows)
        found, cursor, replies, scanned = [], None, 0, 0
        while True:
            fields = dict(cursor=cursor) if cursor else dict(query='needle', threads=[thread], limit=100)
            frames = self.call(kind='search', **fields)
            replies += 1
            records = [frame for frame in frames if frame['kind'] == 'search.record']
            self.assertTrue(all(not row['record'].get('isMeta') for row in records))
            self.assertEqual(frames[-1]['records'], len(records))
            self.assertNotIn('oversizedRecords', frames[-1])
            found += [row['providerRecordID'] for row in records]
            scanned += frames[-1]['scannedRecords']
            self.assertLess(sum(len(json.dumps(frame).encode()) for frame in frames), 200 * 1024)
            cursor = frames[-1].get('cursor')
            if not cursor:
                break
            self.assertLess(replies, 12)
        self.assertGreater(replies, 1)
        self.assertEqual(found, list(reversed(expected)))
        self.assertEqual(scanned, len(rows))

    def test_false_visible_completion_remains_searchable(self):
        # Legacy task_complete has visible=false but the app renders its
        # completion summary. Only injected records should be excluded.
        thread = self.resolve([
            dict(type='session_meta', payload=dict(id=SESSION, history_mode='legacy')),
            dict(type='event_msg', payload=dict(type='task_complete', last_agent_message='needle completion'))
        ], provider='codex')
        frames = self.call(kind='search', query='needle', threads=[thread], limit=1)
        records = [frame for frame in frames if frame['kind'] == 'search.record']
        self.assertEqual(len(records), 1, frames)
        self.assertEqual(records[0]['record']['type'], 'completion')
        self.assertEqual(records[0]['record']['summary'], 'needle completion')


if __name__ == '__main__':
    unittest.main()
