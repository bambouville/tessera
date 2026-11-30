"""Per-peer and worker admission through the socket with a held worker dispatch."""
import os
from pathlib import Path
import select
import subprocess
import tempfile
import unittest
import test_service as fixture
from synthetic_history import History
from test_service import frame, receive


class SyntheticExpiryTests(unittest.TestCase):
    def test_large_claude_open_a_minute_after_connect(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            history = History(root, 'claude', 60000, padding=512, opaque_bytes=1536).generate()
            env = dict(os.environ, CLAUDE_CONFIG_DIR=str(root / 'claude'), PI_CODING_AGENT_DIR=str(root / 'pi'),
                       CODEX_HOME=str(root / 'codex'), KIMI_CODE_HOME=str(root / 'kimi'), XDG_DATA_HOME=str(root / 'data'))
            subprocess.run([fixture.BINARY, 'expiry', str(history.path)], env=env, check=True, timeout=30)


class AdmissionTests(unittest.TestCase):
    setUp = fixture.ServiceTests.setUp
    tearDown = fixture.ServiceTests.tearDown
    service = fixture.ServiceTests.service
    client = fixture.ServiceTests.client
    transcript = fixture.ServiceTests.transcript
    read_page = fixture.ServiceTests.read_page

    def start(self, expire=False):
        self.path = self.transcript(count=3)
        self.host = self.service(worker_gate=True, extra_environment={'EXPIRE_TEST_WINDOW': '1'} if expire else {})
        self.peer, _ = self.client()
        self.thread = self.resolve(self.path)

    def resolve(self, path):
        self.peer.sendall(frame(dict(kind='resolve', id='setup', provider='claude', transcriptRef=str(path))))
        self.allow(1)
        return receive(self.peer)['thread']

    def allow(self, count):
        for _ in range(count):
            self.assertTrue(select.select([self.host.stdout], [], [], 5)[0], 'worker dispatch')
            self.assertEqual(os.read(self.host.stdout.fileno(), 1), b'R')
            self.host.stdin.write(b'G'); self.host.stdin.flush()

    def ordinary(self, name):
        return dict(kind='resolve', id=name, provider='claude', transcriptRef=str(self.path))

    def control(self, name):
        return dict(kind='window.cancel', id=name, thread=self.thread, transaction='absent')

    def batch(self, peer, requests, refused=()):
        peer.sendall(b''.join(frame(req) for req in [*requests, dict(kind='heartbeat', id='fence')]))
        seen = []
        while True:
            message = receive(peer)
            if message['id'] == 'fence': break
            self.assertEqual(message.get('code'), 'busy', message)
            seen.append(message['id'])
        self.assertCountEqual(seen, refused)

    def test_per_peer_matrix_with_held_worker(self):
        self.start()
        o, c = self.ordinary, self.control
        for jobs, refused in [
            ([o('r1'), c('c1'), o('r2'), o('r3'), c('c2'), c('c3')], ['r3', 'c3']),
            ([c('c1'), c('c2'), o('r1'), o('r2'), o('r3'), c('c3')], ['r3', 'c3']),
            ([c('c1'), c('c2'), c('c3'), c('c4'), o('r3'), c('c5')], ['r3', 'c5']),
        ]:
            self.batch(self.peer, jobs, refused)
            self.peer.sendall(frame(dict(kind='warm', id='warm', targets=[], recent=1)))
            self.assertEqual(receive(self.peer)['kind'], 'ack')
            self.allow(4)
            self.assertCountEqual([receive(self.peer)['id'] for _ in range(4)],
                                  [j['id'] for j in jobs if j['id'] not in refused])

    def test_global_twelve_ordinary_sixteen_total(self):
        self.start()
        peers = [self.peer, *(self.client()[0] for _ in range(6))]
        for p in peers[:6]: self.batch(p, [self.ordinary('first'), self.ordinary('second')])
        self.batch(peers[6], [self.ordinary('global')], ['global'])
        for p in peers[:4]: self.batch(p, [self.control('reserved')])
        self.batch(peers[6], [self.control('full')], ['full'])
        self.allow(16)
        for i, p in enumerate(peers[:6]):
            expected = ['first', 'second'] + (['reserved'] if i < 4 else [])
            self.assertCountEqual([receive(p)['id'] for _ in expected], expected)

    def test_automatic_summary_uses_an_ordinary_slot(self):
        self.start()
        second = self.resolve(self.transcript('second', 2))
        self.batch(self.peer, [self.control('c1'), self.control('c2')])
        for thread in [self.thread, second]:
            self.peer.sendall(frame(dict(kind='subscribe', id='sub', thread=thread, interest='slow')))
            self.assertEqual(receive(self.peer)['kind'], 'subscribed')
        self.batch(self.peer, [self.ordinary('ordinary'), self.control('total')], ['ordinary', 'total'])
        self.allow(4)
        self.assertCountEqual([receive(self.peer)['kind'] for _ in range(4)],
                              ['window.cancelled', 'window.cancelled', 'summary', 'summary'])

    def test_pending_head_and_unsubscribe_cancel(self):
        self.start()
        self.peer.sendall(frame(dict(kind='window.read', id='open', thread=self.thread, operation='bootstrap', windowVersion=0)))
        self.allow(1)
        _, _, end = self.read_page(self.peer)
        head = end['window']['segmentID']
        self.peer.sendall(frame(dict(kind='window.ack', id='commit', thread=self.thread, transaction='open',
                                     windowVersion=1, viewport=[head], head=head)))
        self.allow(1); self.assertEqual(receive(self.peer)['kind'], 'window.acked')
        self.peer.sendall(frame(dict(kind='subscribe', id='sub', thread=self.thread, interest='fast',
                                     windowVersion=1, liveCursor=end['liveCursor'])))
        self.assertEqual(receive(self.peer)['kind'], 'subscribed')
        self.batch(self.peer, [dict(kind='unsubscribe', id='unsub', thread=self.thread),
                               self.ordinary('second'), self.ordinary('third'), self.control('fourth'), self.control('fifth')],
                   ['third', 'fifth'])
        self.allow(4)
        self.assertCountEqual([receive(self.peer)['id'] for _ in range(3)], ['unsub', 'second', 'fourth'])

    def test_expiry_cancel_is_control(self):
        self.start(expire=True)
        self.peer.sendall(frame(dict(kind='window.read', id='open', thread=self.thread, operation='bootstrap', windowVersion=0)))
        self.allow(1); self.read_page(self.peer)
        self.assertEqual(receive(self.peer)['reason'], 'windowAckExpired')
        self.batch(self.peer, [self.ordinary('r1'), self.ordinary('r2'), self.ordinary('r3'),
                               self.control('fourth'), self.control('fifth')], ['r3', 'fifth'])
        self.allow(4)
        results = [receive(self.peer) for _ in range(4)]
        self.assertEqual(sum(m['kind'] == 'resolved' for m in results), 2)


if __name__ == '__main__':
    unittest.main()
