#!/usr/bin/env python3
"""Run only inside a run-owned /tmp directory, in the forwarded shell.

The apps install this exact source from their runner's base64 fixture config.
Only the optional run-owned loopback sshd trusts the supplied public key.
"""
import argparse
import contextlib
import fcntl
import base64
import os
import json
import sys
import re
import select
import signal
from pathlib import Path
import shlex
import shutil
import socket
import struct
import subprocess
import time

CAP = 262144


def ssh_string(value):
    return struct.pack('>I', len(value)) + value


def frame(body):
    return ssh_string(body)


def exact(sock, size):
    result = bytearray()
    while len(result) < size:
        chunk = sock.recv(size - len(result))
        if not chunk:
            raise EOFError('agent closed')
        result.extend(chunk)
    return bytes(result)


def response(sock):
    size = struct.unpack('>I', exact(sock, 4))[0]
    assert 0 < size <= CAP, size
    return exact(sock, size)


def connect():
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(8)
    try:
        sock.connect(os.environ['SSH_AUTH_SOCK'])
    except BaseException:
        sock.close()
        raise
    return sock


def identities(sock):
    sock.sendall(frame(b'\x0b'))
    return response(sock)


def blobs(body):
    assert body[0] == 12, body.hex()
    count = struct.unpack('>I', body[1:5])[0]
    offset, result = 5, []
    for _ in range(count):
        fields = []
        for _ in range(2):
            size = struct.unpack('>I', body[offset:offset + 4])[0]
            offset += 4
            assert size <= len(body) - offset
            fields.append(body[offset:offset + size])
            offset += size
        result.append(fields[0])
    assert offset == len(body)
    return result


def run(args, succeeds=True, timeout=25):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            timeout=timeout, text=True, env=os.environ.copy())
    if succeeds:
        assert result.returncode == 0, (args[0], result.returncode, result.stdout)
    else:
        assert result.returncode != 0, (args[0], result.stdout)
    return result.stdout


def listed(expected):
    with connect() as sock:
        assert blobs(identities(sock)) == expected


def fresh(expected):
    # Peer CLOSE and local permit retirement are asynchronous.
    deadline = time.monotonic() + 10
    while True:
        try:
            listed(expected)
            output = run(['ssh-add', '-l'])
            assert len(output.strip().splitlines()) == len(expected)
            return
        except (AssertionError, EOFError, OSError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(.1)


def closed(sock, timeout=8):
    sock.settimeout(timeout)
    try:
        # An emergency failure reply may precede EOF. Bound retained data too.
        received = bytearray()
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                return
            received.extend(chunk)
            assert len(received) <= CAP + 9
    except (ConnectionResetError, BrokenPipeError):
        return


def checked_root(value):
    root = Path(value)
    assert root.parent == Path('/tmp') and re.fullmatch(r'tessera-agent-live-[A-Za-z0-9._-]+', root.name), value
    assert not root.is_symlink() and root.is_dir() and root.stat().st_uid == os.getuid(), value
    return root


def sshd_executable():
    executable = '/usr/sbin/sshd' if os.access('/usr/sbin/sshd', os.X_OK) else shutil.which('sshd')
    assert executable, 'TESSERA_AGENT_FWD_PREREQUISITE_MISSING tool=sshd'
    assert hasattr(os, 'pidfd_open') and hasattr(signal, 'pidfd_send_signal'), 'Linux pidfd support required for safe sshd cleanup'
    return str(Path(executable).resolve())


def process_identity(pid, require_owner=True):
    """Kernel start ticks prevent an old journal/PID from reaching a reused PID."""
    try:
        path = Path('/proc') / str(pid)
        if require_owner and path.stat().st_uid != os.getuid():
            return None
        fields = (path / 'stat').read_text().rsplit(')', 1)[1].split()
        return int(fields[1]), int(fields[19])
    except (FileNotFoundError, ProcessLookupError, PermissionError):
        return None


def owned_processes(root, known=None, sessions=()):
    config = str(root / 'sshd_config')
    processes, listeners = {}, set()
    for path in Path('/proc').iterdir():
        if not path.name.isdigit():
            continue
        pid = int(path.name)
        identity = process_identity(pid)
        if identity is None:
            continue
        try:
            fields = (path / 'stat').read_text().rsplit(')', 1)[1].split()
            if fields[0] == 'Z':
                continue
            processes[pid] = identity
            if int(fields[3]) in sessions:
                listeners.add(pid)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        try:
            command = (path / 'cmdline').read_bytes().replace(b'\0', b' ').decode(errors='replace')
            executable = (path / 'exe').resolve(strict=True).name
            if executable == 'sshd' and re.search(r'(?:^|\s)' + re.escape(config) + r'(?=\s|$)', command):
                listeners.add(pid)
                if isinstance(sessions, set) and int(fields[3]) == pid:
                    sessions.add(pid)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pass
    owned = set(listeners)
    if known:
        owned.update(pid for pid, ticks in known.items() if processes.get(pid, (None, None))[1] == ticks)
    while True:
        children = {pid for pid, (parent, _) in processes.items() if parent in owned}
        added = children - owned
        if not added:
            break
        owned.update(added)
    ordered = sorted(pid for pid in owned if processes[pid][0] not in owned)
    while len(ordered) < len(owned):
        next_layer = sorted(pid for pid in owned if pid not in ordered and processes[pid][0] in ordered)
        if not next_layer:
            next_layer = sorted(owned - set(ordered))
        ordered.extend(next_layer)
    return {pid: processes[pid][1] for pid in ordered}


def boot_id():
    return Path('/proc/sys/kernel/random/boot_id').read_text().strip()


@contextlib.contextmanager
def root_lock(root):
    descriptor = os.open(root / 'sshd.lock', os.O_CREAT | os.O_RDWR | os.O_CLOEXEC | os.O_NOFOLLOW, 0o600)
    try:
        deadline = time.monotonic() + 3
        while True:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                assert time.monotonic() < deadline, 'run-owned sshd lock timed out'
                time.sleep(.01)
        checked_root(root)
        assert os.fstat(descriptor).st_ino == (root / 'sshd.lock').stat().st_ino, 'sshd lock was replaced'
        yield descriptor
    finally:
        os.close(descriptor)


def launch_sshd(root):
    # Cleanup holds this same lock through journal discovery and rmtree. If
    # cleanup wins before launch starts, the missing directory prevents exec.
    with root_lock(root):
        executable = sshd_executable()
        pid = os.getpid()
        identity = process_identity(pid)
        assert identity is not None and process_session(pid) == pid, 'sshd launcher must own its session'
        owner = dict(pid=pid, startTicks=identity[1], session=pid, uid=os.getuid(), boot=boot_id(), root=str(root))
        temporary = root / 'sshd.owner.json.tmp'
        temporary.write_text(json.dumps(owner))
        temporary.replace(root / 'sshd.owner.json')
        # CLOEXEC releases the lock only after the ownership record exists.
        os.execv(executable, [executable, '-D', '-e', '-f', str(root / 'sshd_config')])


def journal_sessions(root):
    path = root / 'sshd.owner.json'
    if not path.exists():
        return set()
    assert not path.is_symlink()
    owner = json.loads(path.read_text())
    assert owner['root'] == str(root) and owner['uid'] == os.getuid()
    if owner['boot'] != boot_id():
        return set()  # No process from a previous boot can still exist.
    pid = owner['pid']
    assert isinstance(pid, int) and pid > 1 and owner['session'] == pid
    identity = process_identity(pid, require_owner=False)
    if identity is not None:
        assert identity[1] == owner['startTicks'] and process_session(pid) == pid, 'sshd journal PID was reused'
    else:
        # A hidden/inaccessible live leader is not proof of an orphan session.
        try:
            descriptor = os.pidfd_open(pid)
        except ProcessLookupError:
            pass
        else:
            try:
                assert select.select([descriptor], [], [], 0)[0], 'cannot validate live sshd journal leader'
            finally:
                os.close(descriptor)
    return {pid}


def process_session(pid):
    try:
        return int((Path('/proc') / str(pid) / 'stat').read_text().rsplit(')', 1)[1].split()[3])
    except (FileNotFoundError, ProcessLookupError):
        return None


def stopped_or_exited(pid, identity, descriptor):
    if select.select([descriptor], [], [], 0)[0]:
        return True
    if process_identity(pid) != identity:
        return True
    try:
        state = (Path('/proc') / str(pid) / 'stat').read_text().rsplit(')', 1)[1].split()[0]
        return state in ('T', 't', 'Z')
    except (FileNotFoundError, ProcessLookupError):
        return True


def _stop_sshd_locked(root):
    """Freeze owned ancestors before discovering children; signal stable pidfds."""
    descriptors, known, sessions = {}, {}, journal_sessions(root)
    finished = False
    try:
        deadline = time.monotonic() + 3
        while True:
            found = owned_processes(root, known, sessions)
            added = False
            # Parents before children: once stopped, no new child can escape
            # the next discovery. A run-owned session also finds orphaned
            # pre-auth children if their listener exited before our first STOP.
            for pid, ticks in found.items():
                if pid in known:
                    continue
                try:
                    descriptor = os.pidfd_open(pid)
                except ProcessLookupError:
                    continue
                identity = process_identity(pid)
                if identity is None or identity[1] != ticks:
                    os.close(descriptor)
                    continue
                known[pid] = ticks
                descriptors[pid] = descriptor
                try:
                    session = process_session(pid)
                    # Only a session leader discovered through the owned tree
                    # establishes a session capability; never an account SID.
                    if session == pid:
                        sessions.add(pid)
                    signal.pidfd_send_signal(descriptor, signal.SIGSTOP)
                except (ProcessLookupError, FileNotFoundError):
                    pass
                while not stopped_or_exited(pid, identity, descriptor):
                    assert time.monotonic() < deadline, 'owned sshd did not stop'
                    time.sleep(.01)
                added = True
            if not added:
                break
            assert time.monotonic() < deadline, 'owned sshd tree did not settle'
        for descriptor in descriptors.values():
            try:
                signal.pidfd_send_signal(descriptor, signal.SIGTERM)
                signal.pidfd_send_signal(descriptor, signal.SIGCONT)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 3
        waiting = list(descriptors.values())
        while waiting and time.monotonic() < deadline:
            exited, _, _ = select.select(waiting, [], [], max(0, deadline - time.monotonic()))
            waiting = [item for item in waiting if item not in exited]
        for descriptor in waiting:
            try:
                signal.pidfd_send_signal(descriptor, signal.SIGKILL)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 2
        while waiting and time.monotonic() < deadline:
            exited, _, _ = select.select(waiting, [], [], max(0, deadline - time.monotonic()))
            waiting = [item for item in waiting if item not in exited]
        assert not waiting and not owned_processes(root, known, sessions), 'run-owned sshd survived cleanup'
        finished = True
    finally:
        for descriptor in descriptors.values():
            if not finished:
                try:
                    signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            os.close(descriptor)


def stop_sshd(root):
    with root_lock(root):
        _stop_sshd_locked(root)


def cleanup(root):
    root = checked_root(root)
    with root_lock(root):
        _stop_sshd_locked(root)
        shutil.rmtree(root)


def sshd_config(root, user, port):
    assert re.fullmatch('[a-z_][a-z0-9_-]*', user), user
    assert 1024 < port <= 65535
    return '\n'.join([
        f'Port {port}', 'AddressFamily inet', 'ListenAddress 127.0.0.1',
        f'HostKey {root}/sshd_host_ed25519', f'PidFile {root}/sshd.pid',
        f'AuthorizedKeysFile {root}/sshd_authorized_keys', 'AuthorizedKeysCommand none',
        'UsePAM no', 'StrictModes no', 'PubkeyAuthentication yes',
        'AuthenticationMethods publickey', 'PasswordAuthentication no',
        'KbdInteractiveAuthentication no', 'HostbasedAuthentication no',
        'PermitRootLogin no', f'AllowUsers {user}', 'MaxAuthTries 2', 'MaxSessions 2', 'LoginGraceTime 10',
        'DisableForwarding yes', 'AllowAgentForwarding no', 'AllowTcpForwarding no', 'AllowStreamLocalForwarding no', 'X11Forwarding no',
        'PermitTunnel no', 'GatewayPorts no', 'PermitUserEnvironment no', 'PermitUserRC no',
        'UseDNS no', 'PrintMotd no', 'PrintLastLog no', 'LogLevel VERBOSE', '',
    ])


class RunSSHD:
    def __init__(self, root, user):
        self.root, self.user = root, user
        self.process = None
        self.log = None

    def __enter__(self):
        executable = sshd_executable()
        try:
            run(['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-f', str(self.root / 'sshd_host_ed25519')])
            (self.root / 'sshd_authorized_keys').write_bytes((self.root / 'allowed.pub').read_bytes())
            # Release the reservation immediately before sshd binds. A lost race
            # fails setup; it never connects to another listener after sshd exits.
            with socket.socket(socket.AF_INET) as reservation:
                reservation.bind(('127.0.0.1', 0))
                port = reservation.getsockname()[1]
            config = self.root / 'sshd_config'
            config.write_text(sshd_config(self.root, self.user, port))
            run([executable, '-t', '-f', str(config)])
            self.log = (self.root / 'sshd.log').open('ab')
            self.process = subprocess.Popen([sys.executable, str(self.root / 'helper.py'), 'launch-sshd', '--root', str(self.root)],
                stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log, start_new_session=True)
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                assert self.process.poll() is None, (self.root / 'sshd.log').read_text()
                try:
                    with socket.create_connection(('127.0.0.1', port), timeout=.2):
                        assert self.process.poll() is None, (self.root / 'sshd.log').read_text()
                        return port
                except OSError:
                    time.sleep(.05)
            raise AssertionError('run-owned sshd did not listen within 5 seconds')
        except BaseException:
            self.__exit__(None, None, None)
            raise

    def __exit__(self, *_):
        try:
            stop_sshd(self.root)
            if self.process is not None:
                self.process.wait(timeout=5)
        finally:
            if self.log is not None:
                self.log.close()


def ssh_arguments(root, port):
    return ['ssh', '-F', '/dev/null', '-p', str(port),
            '-o', 'StrictHostKeyChecking=no', '-o', f'UserKnownHostsFile={root}/known_hosts',
            '-o', 'IdentitiesOnly=no', '-o', 'IdentityFile=none',
            '-o', 'PreferredAuthentications=publickey', '-o', 'PasswordAuthentication=no',
            '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ConnectionAttempts=1']


def onward(args, root, port):
    ssh = ssh_arguments(root, port)
    if args.case == 'ssh':
        run(ssh + [f'{args.user}@127.0.0.1', 'true'])
    else:
        run(['git', 'init', '--bare', 'repo.git'])
        env_before = os.environ.get('GIT_SSH_COMMAND')
        try:
            os.environ['GIT_SSH_COMMAND'] = shlex.join(ssh)
            run(['git', 'ls-remote', f'{args.user}@127.0.0.1:{root}/repo.git'])
        finally:
            if env_before is None:
                os.environ.pop('GIT_SSH_COMMAND', None)
            else:
                os.environ['GIT_SSH_COMMAND'] = env_before


def main():
    def interrupted(number, _frame):
        # Unwind context managers/kill frozen pidfds before timeout's KILL.
        raise SystemExit(128 + number)
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    parser = argparse.ArgumentParser()
    parser.add_argument('case')
    parser.add_argument('--root', required=True)
    parser.add_argument('--user')
    parser.add_argument('--port', type=int)
    parser.add_argument('--fingerprint')
    parser.add_argument('--destination', choices=('fixture', 'run-sshd'), default='fixture')
    args = parser.parse_args()
    if args.case == 'cleanup-prefix':
        assert re.fullmatch('/tmp/tessera-agent-live-[A-Za-z0-9._-]+-', args.root)
        for root in Path('/tmp').glob(Path(args.root).name + '*'):
            cleanup(root)
        assert not list(Path('/tmp').glob(Path(args.root).name + '*')), 'run directories survived cleanup'
        return
    root = checked_root(args.root)
    if args.case == 'cleanup':
        cleanup(root)
        return
    if args.case == 'launch-sshd':
        launch_sshd(root)
        return
    assert args.user and args.port and args.fingerprint, 'missing live case parameters'
    os.chdir(root)
    os.environ['LC_ALL'] = 'C'
    if args.destination == 'run-sshd':
        sshd_executable()  # Required even when git is absent or a case only lists.
    if args.case == 'preflight':
        print('TESSERA_AGENT_REMOTE_PREFLIGHT_OK', flush=True)
        return
    allowed = base64.b64decode(Path('allowed.pub').read_text().split()[1])
    denied = base64.b64decode(Path('denied.pub').read_text().split()[1])
    mode = args.case
    if mode == 'list':
        listed([allowed])
        output = run(['ssh-add', '-l'])
        lines = output.strip().splitlines()
        assert len(lines) == 1 and lines[0].split()[1] == args.fingerprint, output
    elif mode in ('sign', 'decline', 'pending', 'held'):
        Path('payload').write_text('Tessera live agent signing\n')
        Path('payload.sig').unlink(missing_ok=True)
        output = run(['ssh-keygen', '-Y', 'sign', '-n', 'file', '-f', 'allowed.pub', 'payload'],
                     succeeds=mode == 'sign', timeout=55 if mode == 'held' else 25)
        if mode == 'sign':
            Path('allowed_signers').write_text('tessera-live ' + Path('allowed.pub').read_text())
            with Path('payload').open() as payload:
                verified = subprocess.run(['ssh-keygen', '-Y', 'verify', '-n', 'file', '-I', 'tessera-live',
                    '-f', 'allowed_signers', '-s', 'payload.sig'], stdin=payload,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=25, text=True)
            assert verified.returncode == 0, verified.stdout
        else:
            assert 'agent' in output.lower() and ('refused' in output.lower() or 'failed' in output.lower()), output
    elif mode in ('ssh', 'git'):
        if mode == 'git' and shutil.which('git') is None:
            print('TESSERA_AGENT_REMOTE_GIT_SKIP missing=git', flush=True)
            return
        if args.destination == 'run-sshd':
            with RunSSHD(root, args.user) as port:
                onward(args, root, port)
        else:
            onward(args, root, args.port)
    elif mode == 'not_allowed':
        listed([allowed])
        with connect() as sock:
            sock.sendall(frame(b'\x0d' + ssh_string(denied) + ssh_string(b'unrecognised') + struct.pack('>I', 0)))
            assert response(sock) == b'\x05'
    elif mode in ('off', 'revoked'):
        if mode == 'off':
            # A fresh non-forwarding shell must not inherit another socket.
            assert not os.environ.get('SSH_AUTH_SOCK') or not Path(os.environ['SSH_AUTH_SOCK']).exists()
            output = run(['ssh-add', '-l'], succeeds=False)
            assert 'agent' in output.lower(), output
        else:
            with connect() as sock:
                body = identities(sock)
                assert body == b'\x05' or blobs(body) == []
    elif mode == 'fifth':
        held = []
        try:
            for _ in range(4):
                sock = connect()
                held.append(sock)
                assert blobs(identities(sock)) == [allowed]
            with connect() as fifth:
                try:
                    fifth.sendall(frame(b'\x0b'))
                except (BrokenPipeError, ConnectionResetError):
                    pass
                closed(fifth, 3)
            for sock in held:
                assert blobs(identities(sock)) == [allowed]
        finally:
            for sock in held:
                sock.close()
        fresh([allowed])
    elif mode.startswith('hostile_'):
        with connect() as sock:
            if mode == 'hostile_split':
                for byte in frame(b'\x0b'):
                    sock.sendall(bytes([byte]))
                    time.sleep(.02)
                assert blobs(response(sock)) == [allowed]
            elif mode == 'hostile_incomplete':
                start = time.monotonic()
                sock.sendall(struct.pack('>I', 16) + b'\x0b')
                closed(sock, 38)
                elapsed = time.monotonic() - start
                assert 28 <= elapsed <= 38, elapsed
            else:
                payload = {'hostile_uint32': struct.pack('>I', 0xffffffff),
                           'hostile_over_cap': struct.pack('>I', CAP + 1),
                           'hostile_garbage': frame(b'\x0b') + b'\x00\x00\x00\x00'}[mode]
                sock.sendall(payload)
                closed(sock)
        fresh([allowed])
    else:
        raise AssertionError(mode)
    print('TESSERA_AGENT_REMOTE_' + mode.upper() + '_OK', flush=True)


if __name__ == '__main__':
    main()
