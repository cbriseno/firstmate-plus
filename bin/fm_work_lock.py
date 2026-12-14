#!/usr/bin/env python3
"""Shared mutation lock for the work owner and its existing backlog wrapper."""
import argparse
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import random
import subprocess
import sys
import time

from fm_work_ledger import BATCH_ENV, LedgerBatch, enabled as ledger_enabled


def acquire(data, wait_seconds=5, *, read_only=False):
    path = Path(data) / '.work.lock'
    if Path(data).is_symlink() or path.is_symlink():
        raise ValueError('unsafe work lock path')
    inherited = os.environ.get('FM_WORK_OWNER_FD', '')
    if inherited.isdigit():
        fd = int(inherited)
        try:
            actual, expected = os.fstat(fd), path.stat()
            if (actual.st_dev, actual.st_ino) == (expected.st_dev, expected.st_ino):
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return os.dup(fd)
        except OSError:
            pass
        raise ValueError('invalid inherited work lock')
    access = os.O_RDONLY if read_only else os.O_WRONLY
    mode = fcntl.LOCK_SH if read_only else fcntl.LOCK_EX
    fd = os.open(path, os.O_CREAT | access | os.O_NOFOLLOW, 0o600)
    try:
        deadline = time.monotonic() + (0 if read_only else wait_seconds)
        while True:
            try:
                fcntl.flock(fd, mode | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise
                time.sleep(min(random.uniform(0.025, 0.075), remaining))
    except BaseException:
        os.close(fd)
        raise
    return fd


class WorkBusy(BlockingIOError):
    """The work lock is held by a conflicting transaction."""


class WorkLock:
    """Time a verb's lock acquisitions and emit after closing its descriptors."""

    def __init__(self, data, verb, *, read_only=False):
        self.data, self.verb, self.read_only = data, verb, read_only
        self.mode = ('inherited' if os.environ.get('FM_WORK_OWNER_FD')
                     else 'shared' if read_only else 'exclusive')
        self.started = time.monotonic()
        self.wait = self.hold = 0

    def __enter__(self):
        return self

    @contextmanager
    def held(self, *, ledger_home=None):
        start = time.monotonic()
        try:
            fd = acquire(self.data, read_only=self.read_only)
        except BlockingIOError as exc:
            raise WorkBusy(*exc.args) from exc
        finally:
            entered = time.monotonic()
            self.wait += entered - start
        batch = None
        try:
            if ledger_home is not None and self.mode == 'exclusive' and ledger_enabled(ledger_home):
                batch = LedgerBatch(self.data)
                with batch.recording():
                    yield fd
            else:
                yield fd
        finally:
            os.close(fd)
            self.hold += time.monotonic() - entered
            if batch is not None:
                batch.publish()

    def __exit__(self, kind, error, traceback):
        if os.environ.get('FM_DIAGNOSTICS') == '0':
            return
        result = 'ok' if kind is None else getattr(error, 'code', 'failed')
        if kind is WorkBusy:
            result = 'busy'
        try:
            subprocess.run(['bash', str(Path(__file__).with_name('fm-diag.sh')), 'emit', 'work.lock',
                            'verb=' + self.verb, 'mode=' + self.mode, 'result=' + result,
                            'ms=%d' % round((time.monotonic() - self.started) * 1000),
                            'wait_ms=%d' % round(self.wait * 1000), 'hold_ms=%d' % round(self.hold * 1000)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=2)
        except (OSError, subprocess.SubprocessError):
            pass


if __name__ == '__main__':
    try:
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument('--wait-seconds', type=float, default=5)
        parser.add_argument('--busy-exit', type=int, choices=(1, 78, 79), default=1)
        parser.add_argument('data')
        parser.add_argument('command', nargs=argparse.REMAINDER)
        args = parser.parse_args()
        if not 0 <= args.wait_seconds <= 5 or not args.command:
            raise ValueError('work lock requires a command and wait of 0..5 seconds')
        try:
            fd = acquire(args.data, args.wait_seconds)
        except BlockingIOError as exc:
            print('work mutation busy: ' + str(exc), file=sys.stderr)
            sys.exit(args.busy_exit)
        env = dict(os.environ, FM_WORK_OWNER_FD=str(fd))
        home = Path(args.data).absolute().parent
        if (os.environ.get('FM_WORK_OWNER_FD')
                or not any(ledger_enabled(path) for path in (home, Path(os.environ.get('FM_HOME') or home)))):
            os.set_inheritable(fd, True)
            os.execvpe(args.command[0], args.command, env)
        try:
            batch = LedgerBatch(args.data)
            result = subprocess.run(args.command, env=dict(env, **{BATCH_ENV: str(batch.path)}),
                                    stdout=subprocess.PIPE, pass_fds=(fd,))
        finally:
            os.close(fd)
        try:
            batch.publish()
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            print('fm-tasks-axi: owner publication failed: ' + str(exc), file=sys.stderr)
            sys.exit(2)
        sys.stdout.buffer.write(result.stdout)
        sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
    except (OSError, ValueError) as exc:
        print('work mutation unsafe: ' + str(exc), file=sys.stderr)
        sys.exit(1)
