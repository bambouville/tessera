#!/usr/bin/env python3
"""Host-free verification of the live helper and its fail-closed result checks."""
import contextlib
import importlib.util
import io
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET
import json


def module(name, filename):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


live = module('live', 'agent-forwarding-live.py')
evidence = module('evidence', 'check-agent-live-results.py')


class FragmentedSocket:
    def __init__(self, wire):
        self.wire = bytearray(wire)

    def recv(self, maximum):
        size = min(maximum, 1, len(self.wire))
        result = bytes(self.wire[:size])
        del self.wire[:size]
        return result

    def settimeout(self, seconds):
        pass


class HelperTests(unittest.TestCase):
    def test_fragmented_list_and_two_responses_remain_ordered(self):
        body = b'\x0c' + struct.pack('>I', 1) + live.ssh_string(b'public-key') + live.ssh_string(b'name')
        sock = FragmentedSocket(live.frame(body) + live.frame(b'\x05'))
        self.assertEqual([b'public-key'], live.blobs(live.response(sock)))
        self.assertEqual(b'\x05', live.response(sock))
        self.assertEqual(bytearray(), sock.wire)

    def test_bad_identity_answers_cannot_pass(self):
        for value in (b'\x05', b'\x0c\x00\x00\x00\x00trailing', b'\x0c\x00\x00\x00\x01'):
            with self.subTest(value=value), self.assertRaises((AssertionError, struct.error)):
                live.blobs(value)

    def test_bad_response_lengths_refused_before_body(self):
        for size in (0, live.CAP + 1, 0xffffffff):
            with self.subTest(size=size), self.assertRaises(AssertionError):
                live.response(FragmentedSocket(struct.pack('>I', size)))
        with self.assertRaises(EOFError):
            live.response(FragmentedSocket(b'\x00\x00'))

    def test_emergency_failure_then_close_is_bounded(self):
        live.closed(FragmentedSocket(live.frame(b'\x05')))
        with self.assertRaises(AssertionError):
            live.closed(FragmentedSocket(b'x' * (live.CAP + 10)))

    def test_remote_subprocesses_always_have_timeout_and_checked_status(self):
        class Result:
            returncode, stdout = 0, 'result'
        with patch.object(live.subprocess, 'run', return_value=Result()) as run:
            self.assertEqual('result', live.run(['ssh-add', '-l']))
            self.assertEqual(25, run.call_args.kwargs['timeout'])
            with self.assertRaises(AssertionError):
                live.run(['ssh-add', '-l'], succeeds=False)


class DaemonTests(unittest.TestCase):
    def test_config_is_loopback_and_only_trusts_run_owned_authority(self):
        root = Path('/tmp/tessera-agent-live-offline')
        config = live.sshd_config(root, 'fixture', 49152)
        for line in ('ListenAddress 127.0.0.1', 'UsePAM no', 'StrictModes no', 'MaxAuthTries 2',
                     'DisableForwarding yes', 'AllowAgentForwarding no', 'AllowTcpForwarding no', 'AllowStreamLocalForwarding no', 'PermitUserRC no', 'LogLevel VERBOSE'):
            self.assertIn(line + '\n', config)
        paths = [line.split(' ', 1)[1] for line in config.splitlines()
                 if line.startswith(('HostKey ', 'PidFile ', 'AuthorizedKeysFile '))]
        self.assertTrue(all(value.startswith(str(root) + '/') for value in paths))
        self.assertNotIn('/.ssh/authorized_keys', config)
        with self.assertRaises(AssertionError):
            live.sshd_config(root, 'fixture\nPermitRootLogin yes', 49152)

    def test_missing_sshd_is_a_setup_failure(self):
        with patch.object(live.os, 'access', return_value=False), patch.object(live.shutil, 'which', return_value=None):
            with self.assertRaisesRegex(AssertionError, 'tool=sshd'):
                live.sshd_executable()

    def test_startup_failure_stops_owned_daemon_and_preserves_log(self):
        with tempfile.TemporaryDirectory(prefix='tessera-agent-live-', dir='/tmp') as name:
            root = Path(name)
            (root / 'allowed.pub').write_text('ecdsa-sha2-nistp256 PUBLIC\n')
            class Reservation:
                def __enter__(self): return self
                def __exit__(self, *_): pass
                def bind(self, address): self.address = address
                def getsockname(self): return ('127.0.0.1', 49152)
            class Process:
                def poll(self): return 1
                def wait(self, timeout): self.timeout = timeout
            process = Process()
            with patch.object(live, 'sshd_executable', return_value='/usr/sbin/sshd'), \
                 patch.object(live, 'run') as run, patch.object(live.socket, 'socket', return_value=Reservation()), \
                 patch.object(live.subprocess, 'Popen', return_value=process) as start, \
                 patch.object(live, 'stop_sshd') as stop:
                with self.assertRaises(AssertionError):
                    live.RunSSHD(root, 'fixture').__enter__()
                self.assertEqual([live.sys.executable, str(root / 'helper.py'), 'launch-sshd', '--root', str(root)], start.call_args.args[0])
                self.assertTrue(start.call_args.kwargs['start_new_session'])
                self.assertEqual(['/usr/sbin/sshd', '-t', '-f', str(root / 'sshd_config')], run.call_args.args[0])
                stop.assert_called_once_with(root)
                self.assertEqual(5, process.timeout)
                self.assertTrue((root / 'sshd.log').exists())
                self.assertEqual((root / 'allowed.pub').read_bytes(), (root / 'sshd_authorized_keys').read_bytes())

    def test_reused_pid_is_never_signalled(self):
        with patch.object(live, 'owned_processes', side_effect=[{123: 456}, {}, {}]), \
             patch.object(live.os, 'pidfd_open', return_value=99, create=True), \
             patch.object(live, 'process_identity', return_value=(1, 457)), \
             patch.object(live.os, 'close') as close, \
             patch.object(live.signal, 'pidfd_send_signal', create=True) as send:
            live._stop_sshd_locked(Path('/tmp/tessera-agent-live-offline'))
            send.assert_not_called()
            close.assert_called_once_with(99)

    def test_stop_signals_verified_pidfd_and_waits_for_exit(self):
        with patch.object(live, 'owned_processes', side_effect=[{123: 456}, {}, {}]), \
             patch.object(live.os, 'pidfd_open', return_value=99, create=True), \
             patch.object(live, 'process_identity', return_value=(1, 456)), \
             patch.object(live.os, 'close') as close, \
             patch.object(live, 'process_session', return_value=123), \
             patch.object(live, 'stopped_or_exited', return_value=True), \
             patch.object(live.signal, 'pidfd_send_signal', create=True) as send, \
             patch.object(live.select, 'select', return_value=([99], [], [])):
            live._stop_sshd_locked(Path('/tmp/tessera-agent-live-offline'))
            self.assertEqual([(99, live.signal.SIGSTOP), (99, live.signal.SIGTERM), (99, live.signal.SIGCONT)],
                             [call.args for call in send.call_args_list])
            close.assert_called_once_with(99)

    def test_listener_is_frozen_before_discovering_a_new_child(self):
        discoveries = iter([{123: 456}, {123: 456, 124: 457}, {}, {}])
        def discover(*_):
            result = next(discoveries)
            if 124 in result:
                self.assertIn((99, live.signal.SIGSTOP), [call.args for call in send.call_args_list])
            return result
        with patch.object(live, 'owned_processes', side_effect=discover), \
             patch.object(live.os, 'pidfd_open', side_effect=[99, 100], create=True), \
             patch.object(live, 'process_identity', side_effect=lambda pid: (1, 456) if pid == 123 else (123, 457)), \
             patch.object(live, 'process_session', return_value=123), \
             patch.object(live, 'stopped_or_exited', return_value=True), \
             patch.object(live.os, 'close') as close, \
             patch.object(live.signal, 'pidfd_send_signal', create=True) as send, \
             patch.object(live.select, 'select', return_value=([99, 100], [], [])):
            live._stop_sshd_locked(Path('/tmp/tessera-agent-live-offline'))
            signals = [call.args for call in send.call_args_list]
            self.assertLess(signals.index((100, live.signal.SIGSTOP)), signals.index((99, live.signal.SIGTERM)))
            self.assertIn((100, live.signal.SIGTERM), signals)
            self.assertEqual(2, close.call_count)

    def test_launcher_journals_before_sshd_can_fork(self):
        with tempfile.TemporaryDirectory(prefix='tessera-agent-live-', dir='/tmp') as name:
            root = Path(name)
            def execv(executable, arguments):
                journal = json.loads((root / 'sshd.owner.json').read_text())
                self.assertEqual(123, journal['session'])
                self.assertEqual(456, journal['startTicks'])
                self.assertEqual(['/usr/sbin/sshd', '-D', '-e', '-f', str(root / 'sshd_config')], arguments)
            with patch.object(live, 'sshd_executable', return_value='/usr/sbin/sshd'), \
                 patch.object(live.os, 'getpid', return_value=123), \
                 patch.object(live, 'process_identity', return_value=(1, 456)), \
                 patch.object(live, 'process_session', return_value=123), \
                 patch.object(live, 'boot_id', return_value='boot'), patch.object(live.os, 'execv', side_effect=execv) as execute:
                live.launch_sshd(root)
                execute.assert_called_once()

    def test_journal_recovers_orphan_session_and_refuses_reused_leader(self):
        with tempfile.TemporaryDirectory(prefix='tessera-agent-live-', dir='/tmp') as name:
            root = Path(name)
            (root / 'sshd.owner.json').write_text(json.dumps(dict(pid=123, startTicks=456, session=123,
                root=str(root), uid=live.os.getuid(), boot='boot')))
            with patch.object(live, 'boot_id', return_value='boot'), patch.object(live, 'process_identity', return_value=None), \
                 patch.object(live.os, 'pidfd_open', side_effect=ProcessLookupError, create=True):
                self.assertEqual({123}, live.journal_sessions(root))
            with patch.object(live, 'boot_id', return_value='boot'), \
                 patch.object(live, 'process_identity', return_value=(1, 457)), patch.object(live, 'process_session', return_value=123):
                with self.assertRaisesRegex(AssertionError, 'PID was reused'):
                    live.journal_sessions(root)
            with patch.object(live, 'boot_id', return_value='another-boot'):
                self.assertEqual(set(), live.journal_sessions(root))

    def test_launch_cleanup_lock_is_exclusive_and_close_on_exec(self):
        with tempfile.TemporaryDirectory(prefix='tessera-agent-live-', dir='/tmp') as name:
            root = Path(name)
            with live.root_lock(root) as active:
                self.assertTrue(live.fcntl.fcntl(active, live.fcntl.F_GETFD) & live.fcntl.FD_CLOEXEC)
                descriptor = live.os.open(root / 'sshd.lock', live.os.O_RDWR)
                try:
                    with self.assertRaises(BlockingIOError):
                        live.fcntl.flock(descriptor, live.fcntl.LOCK_EX | live.fcntl.LOCK_NB)
                finally:
                    live.os.close(descriptor)
            with live.root_lock(root):
                pass
            with patch.object(live, '_stop_sshd_locked'):
                live.cleanup(root)
            with patch.object(live.os, 'execv') as execute:
                with self.assertRaises(FileNotFoundError):
                    live.launch_sshd(root)
                execute.assert_not_called()

    def test_interrupted_freeze_kills_stable_targets_before_returning(self):
        with patch.object(live, 'owned_processes', return_value={123: 456}), \
             patch.object(live.os, 'pidfd_open', return_value=99, create=True), \
             patch.object(live, 'process_identity', return_value=(1, 456)), \
             patch.object(live, 'process_session', return_value=123), \
             patch.object(live, 'stopped_or_exited', side_effect=SystemExit(143)), \
             patch.object(live.os, 'close') as close, \
             patch.object(live.signal, 'pidfd_send_signal', create=True) as send:
            with self.assertRaises(SystemExit):
                live._stop_sshd_locked(Path('/tmp/tessera-agent-live-offline'))
            self.assertIn((99, live.signal.SIGKILL), [call.args for call in send.call_args_list])
            close.assert_called_once_with(99)

    def test_cleanup_rejects_unowned_or_non_run_paths(self):
        with self.assertRaises(AssertionError):
            live.cleanup('/tmp')
        with tempfile.TemporaryDirectory(prefix='tessera-agent-live-', dir='/tmp') as name:
            root = Path(name)
            with patch.object(live, '_stop_sshd_locked') as stop:
                live.cleanup(root)
                stop.assert_called_once_with(root)
                self.assertFalse(root.exists())


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def check(self, platform, path, *extra):
        with patch.object(sys, 'argv', ['check', platform, str(path), *extra]), contextlib.redirect_stdout(io.StringIO()):
            evidence.main()

    def android(self, missing=False, issue=None):
        root = ET.Element('testsuite')
        names = sorted(evidence.ANDROID_CASES)
        for name in names[:-1] if missing else names:
            case = ET.SubElement(root, 'testcase', classname='com.bambouville.tessera.feature.session.SSHAgentLiveInstrumentedTest', name=name)
            if issue and name == names[0]:
                ET.SubElement(case, issue)
        for name in sorted(evidence.ANDROID_EVIDENCE_CASES):
            ET.SubElement(root, 'testcase', classname='com.bambouville.tessera.feature.session.SSHAgentLiveEvidenceTest', name=name)
        ET.ElementTree(root).write(self.root / 'TEST-live.xml')

    def test_android_exact_suite_accepted(self):
        self.android()
        self.check('android', self.root)

    def test_android_missing_evidence_regressions_rejected(self):
        self.android()
        path = self.root / 'TEST-live.xml'
        tree = ET.parse(path)
        for case in list(tree.getroot()):
            if case.get('classname', '').endswith('.SSHAgentLiveEvidenceTest'):
                tree.getroot().remove(case)
        tree.write(path)
        with self.assertRaisesRegex(AssertionError, 'evidence regressions did not run'):
            self.check('android', self.root)

    def test_android_missing_held_traffic_case_or_marker_rejected(self):
        self.android()
        log = self.root / 'log'
        log.write_text(self.marker_log().replace('TESSERA_AGENT_FWD_HELD_TRAFFIC_OK', 'missing'))
        with self.assertRaises(AssertionError):
            self.check('markers', log, 'android', str(self.root))
        path = self.root / 'TEST-live.xml'
        tree = ET.parse(path)
        for case in list(tree.getroot()):
            if case.get('name') == 'heldApprovalKeepsOtherChannelTraffic':
                tree.getroot().remove(case)
        tree.write(path)
        with self.assertRaises(AssertionError):
            self.check('android', self.root)

    def test_android_skip_failure_error_and_missing_case_rejected(self):
        for issue in ('skipped', 'failure', 'error', None):
            with self.subTest(issue=issue):
                self.android(missing=issue is None, issue=issue)
                with self.assertRaises(AssertionError):
                    self.check('android', self.root)

    def test_ios_full_and_focused_suite_accepted(self):
        path = self.root / 'tests.json'
        for names, selection in ((evidence.IOS_CASES, 'TesseraTests/RealHostAgentForwardingIntegrationTests'),
                                 ({'test_liveAgentList'}, 'TesseraTests/RealHostAgentForwardingIntegrationTests/test_liveAgentList')):
            path.write_text(json.dumps({'children': [{'nodeType': 'Test Case', 'name': name + '()', 'result': 'Passed'} for name in names]}))
            self.check('ios', path, selection)

    def test_ios_skips_missing_and_duplicate_cases_rejected(self):
        path = self.root / 'tests.json'
        for results in ([], ['Skipped'], ['Passed', 'Passed']):
            path.write_text(json.dumps([{'nodeType': 'Test Case', 'name': 'test_liveAgentList()', 'result': value} for value in results]))
            with self.subTest(results=results), self.assertRaises(AssertionError):
                self.check('ios', path, 'TesseraTests/RealHostAgentForwardingIntegrationTests/test_liveAgentList')

    def marker_log(self, platform='android', git='TESSERA_AGENT_FWD_GIT_OK'):
        markers = ['TESSERA_AGENT_FWD_' + name + '_OK' for name in evidence.MARKERS] + [git]
        if platform == 'android':
            markers.append('TESSERA_AGENT_FWD_HELD_TRAFFIC_OK')
        return '\n'.join(markers + [f'TESSERA_AGENT_FWD_SUMMARY platform={platform} markers=' + ','.join(sorted(markers))])

    def test_markers_require_every_case_and_explicit_git_result(self):
        self.android()
        path = self.root / 'log'
        for git in ('TESSERA_AGENT_FWD_GIT_OK', 'TESSERA_AGENT_FWD_GIT_SKIP'):
            path.write_text(self.marker_log(git=git))
            self.check('markers', path, 'android', str(self.root))
        path.write_text(self.marker_log().replace('TESSERA_AGENT_FWD_GIT_OK', 'missing'))
        with self.assertRaises(AssertionError):
            self.check('markers', path, 'android', str(self.root))
        path.write_text(self.marker_log().replace('TESSERA_AGENT_FWD_LIST_OK', 'missing'))
        with self.assertRaises(AssertionError):
            self.check('markers', path, 'android', str(self.root))

    def test_all_success_markers_cannot_override_failed_android_results(self):
        self.android(issue='failure')
        path = self.root / 'log'
        path.write_text(self.marker_log())
        with self.assertRaises(AssertionError):
            self.check('markers', path, 'android', str(self.root))

    def test_remote_output_and_partial_or_duplicate_summary_do_not_prove_success(self):
        self.android()
        path = self.root / 'log'
        for log in (self.marker_log().replace('TESSERA_AGENT_FWD_', 'TESSERA_AGENT_REMOTE_'),
                    self.marker_log() + '\n' + self.marker_log(),
                    self.marker_log().replace('markers=TESSERA_AGENT_FWD_', 'markers=missing,TESSERA_AGENT_FWD_')):
            path.write_text(log)
            with self.subTest(log=log), self.assertRaises(AssertionError):
                self.check('markers', path, 'android', str(self.root))

    def test_marker_log_without_actual_results_is_rejected(self):
        path = self.root / 'log'
        path.write_text(self.marker_log())
        with self.assertRaisesRegex(AssertionError, 'requires platform and result'):
            self.check('markers', path)

    def test_ios_failed_assertion_rejects_an_all_success_marker_log(self):
        results = self.root / 'tests.json'
        cases = [{'nodeType': 'Test Case', 'name': name + '()', 'result': 'Passed'} for name in sorted(evidence.IOS_CASES)]
        cases[0]['result'] = 'Failed'
        results.write_text(json.dumps(cases))
        log = self.root / 'log'
        log.write_text(self.marker_log(platform='ios'))
        with self.assertRaises(AssertionError):
            self.check('markers', log, 'ios', str(results))

    def test_suite_level_failure_cannot_be_hidden_by_passing_android_cases(self):
        self.android()
        path = self.root / 'TEST-live.xml'
        tree = ET.parse(path)
        tree.getroot().set('errors', '1')
        tree.write(path)
        with self.assertRaises(AssertionError):
            self.check('android', self.root)

    def test_suite_level_failure_cannot_be_hidden_by_passing_ios_cases(self):
        path = self.root / 'tests.json'
        path.write_text(json.dumps({'result': 'Failed', 'children': [
            {'nodeType': 'Test Case', 'name': name + '()', 'result': 'Passed'} for name in evidence.IOS_CASES]}))
        with self.assertRaises(AssertionError):
            self.check('ios', path, 'TesseraTests/RealHostAgentForwardingIntegrationTests')


if __name__ == '__main__':
    unittest.main()
