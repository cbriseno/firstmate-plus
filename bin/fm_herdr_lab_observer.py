"""One test's read-only comparison with the caller's Herdr identity.

The runner starts the observer before installing the disposable test profile.
Its sole operation is a fresh session list on the caller's account. No lab
command or environment from the suite is executed in the caller's profile.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid

LAB = re.compile(r'fm-lab-[A-Za-z0-9][A-Za-z0-9_-]{0,63}')
FLEET = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]*')
TIMEOUT = 6
LIMIT = 4096


def require(condition, message):
    if not condition:
        raise ValueError(message)


def identity(path):
    require(isinstance(path, str) and os.path.isabs(path), 'missing absolute socket path')
    return hashlib.sha256(os.fsencode(os.path.realpath(path))).hexdigest()


def sessions(document):
    rows = document.get('sessions') if isinstance(document, dict) else None
    require(isinstance(rows, list) and all(
        isinstance(row, dict) and isinstance(row.get('name'), str)
        and type(row.get('default')) is bool and type(row.get('running')) is bool
        and row['default'] == (row['name'] == 'default') for row in rows),
        'invalid Herdr session list')
    names = {row['name']: row for row in rows}
    require(len(names) == len(rows), 'ambiguous Herdr session list')
    return names


def snapshot(document, fleet, lab):
    rows = sessions(document)
    require(lab not in rows, 'lab name already exists in caller profile')
    require(fleet in rows and rows[fleet]['running'], 'expected a running fleet')
    fingerprint = identity(rows[fleet].get('socket_path'))
    for name, row in rows.items():
        if name != fleet and row.get('socket_path'):
            require(identity(row['socket_path']) != fingerprint, 'shared fleet socket')
    default = rows.get('default', {})
    return dict(name=fleet, default=fleet == 'default', running=True, socket_sha256=fingerprint,
                default_running=default.get('running', 'absent'))


def exchange(peer):
    with peer.makefile('rb') as reader:
        line = reader.readline(LIMIT)
    require(line.endswith(b'\n') and len(line) < LIMIT, 'short or oversized observation')
    return json.loads(line)


def send(peer, document):
    peer.sendall(json.dumps(document, separators=(',', ':')).encode() + b'\n')


class Observer:
    def __init__(self, fleet, executable):
        require(FLEET.fullmatch(fleet) and not LAB.fullmatch(fleet), 'invalid protected session')
        self.fleet, self.executable = fleet, executable
        self.lab = None
        self.seen = set()

    def answer(self, request):
        require(isinstance(request, dict) and set(request) == {'id', 'lab', 'fleet'}, 'invalid request')
        key, lab = request['id'], request['lab']
        require(isinstance(key, str) and re.fullmatch('[a-f0-9]{32}', key) and key not in self.seen,
                'invalid or repeated observation')
        require(isinstance(lab, str) and LAB.fullmatch(lab) and self.lab in (None, lab)
                and request['fleet'] == self.fleet, 'unrelated observation')
        self.seen.add(key)
        self.lab = lab
        raw = subprocess.check_output([self.executable, 'session', 'list', '--json', '--session', lab],
                                      env=dict(os.environ, HERDR_SESSION=lab), stdin=subprocess.DEVNULL,
                                      stderr=subprocess.DEVNULL, timeout=TIMEOUT - 1)
        state = snapshot(json.loads(raw), self.fleet, lab)
        return dict(request=request, observed_ns=time.monotonic_ns(), state=state)

    def serve(self, listener):
        while True:
            try:
                client, _ = listener.accept()
            except OSError:
                return
            with client:
                client.settimeout(TIMEOUT)
                try:
                    send(client, self.answer(exchange(client)))
                except (ValueError, OSError, subprocess.SubprocessError):
                    # A failed read supplies no evidence, including after a
                    # previous success. Only the runner may select the host.
                    continue


def validate(reply, request, started, isolated):
    now = time.monotonic_ns()
    require(isinstance(reply, dict) and reply.get('request') == request
            and type(reply.get('observed_ns')) is int
            and started <= reply['observed_ns'] <= now <= started + TIMEOUT * 10**9,
            'missing, stale or unrelated observation')
    state = reply.get('state')
    fleet = request['fleet']
    require(isinstance(state, dict) and state.get('name') == fleet and state.get('running') is True
            and state.get('default') is (fleet == 'default')
            and (type(state.get('default_running')) is bool or state.get('default_running') == 'absent')
            and (fleet != 'default' or state['default_running'] is True)
            and isinstance(state.get('socket_sha256'), str)
            and re.fullmatch('[a-f0-9]{64}', state['socket_sha256']), 'invalid fleet identity')
    private = sessions(isolated)
    # Even if two profiles happen to share a runtime directory, refuse a
    # socket alias before provisioning and before any destructive operation.
    for row in private.values():
        if row['running'] or row.get('socket_path'):
            require(identity(row.get('socket_path')) != state['socket_sha256'], 'lab shares fleet socket')
    return state


def observe(lab, fleet, isolated):
    scope = Path(os.environ['FM_TEST_HOME_SCOPE']).resolve(strict=True)
    require(scope in Path.home().resolve(strict=True).parents, 'expected isolated test home')
    require(os.environ.get('FM_TEST_HERDR_FLEET') == fleet and LAB.fullmatch(lab),
            'unrelated lab or fleet')
    request = dict(id=uuid.uuid4().hex, lab=lab, fleet=fleet)
    started = time.monotonic_ns()
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(TIMEOUT)
        client.connect(os.environ['FM_TEST_HERDR_OBSERVER'])
        send(client, request)
        reply = exchange(client)
    return validate(reply, request, started, isolated)


def run(command):
    executable = shutil.which('herdr')
    require(executable and os.path.isabs(executable), 'Herdr unavailable')
    fleet = os.environ['FM_HERDR_LAB_LIVE_FLEET_SESSION']
    observer = Observer(fleet, executable)
    # Keep the Unix socket below the Darwin path limit regardless of TMPDIR.
    with tempfile.TemporaryDirectory(prefix='fml-', dir='/tmp') as folder, socket.socket(socket.AF_UNIX) as server:
        endpoint = str(Path(folder) / 'query')
        (Path(folder) / 'config').mkdir(mode=0o700)
        server.bind(endpoint)
        server.listen(4)
        threading.Thread(target=observer.serve, args=(server,), daemon=True).start()
        env = dict(os.environ, FM_TEST_HERDR_OBSERVER=endpoint, FM_TEST_HERDR_FLEET=fleet)
        with subprocess.Popen(command, env=env) as child:
            def stop(signum, frame):
                child.send_signal(signum)
            for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(signum, stop)
            result = child.wait()
            return result if result >= 0 else 128 - result


if __name__ == '__main__':
    try:
        if sys.argv[1:2] == ['protect'] and len(sys.argv) > 2:
            sys.exit(run(sys.argv[2:]))
        if sys.argv[1:2] != ['observe'] or len(sys.argv) != 4:
            sys.exit('expected protect COMMAND... or observe LAB FLEET')
        print(json.dumps(observe(sys.argv[2], sys.argv[3], json.load(sys.stdin)), separators=(',', ':')))
    except (KeyError, ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'Herdr fleet observation unavailable ({type(error).__name__})')
