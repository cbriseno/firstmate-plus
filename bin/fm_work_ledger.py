"""Order work-owned events at commit and publish after the work lock is free."""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


BATCH_ENV = 'FM_WORK_LEDGER_BATCH'
COMMITTED = '.committed-'
SLICE_SIZE = 64
WRITER = Path(__file__).resolve().with_name('fm-fleet-ledger.sh')


def enabled(home):
    return (Path(os.environ.get('FM_CONFIG_OVERRIDE') or home / 'config') / 'fleet-ledger').exists()


def _writer_env(home, state, config):
    env = dict(os.environ, FM_HOME=home, FM_STATE_OVERRIDE=state, FM_CONFIG_OVERRIDE=config)
    env.pop('FM_WORK_OWNER_FD', None)
    env.pop(BATCH_ENV, None)
    return env


def _publish(event):
    home, state, config, kind, task, value = event
    subprocess.run(['bash', str(WRITER), 'entity', kind, task],
                   input=json.dumps(value, ensure_ascii=False), text=True, check=True,
                   env=_writer_env(home, state, config))


def _save(path, value):
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=False)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def fleet_event(home, kind, task, value, *, batch_path=None):
    if not enabled(home):
        return
    state = os.path.abspath(os.environ.get('FM_STATE_OVERRIDE') or home / 'state')
    config = os.path.abspath(os.environ.get('FM_CONFIG_OVERRIDE') or home / 'config')
    event = (str(home), state, config, kind, task, value)
    if not (path := batch_path or os.environ.get(BATCH_ENV)):
        _publish(event)
        return
    batch = Path(path)
    batch.mkdir(mode=0o700, exist_ok=True)
    if batch.is_symlink() or not batch.is_dir():
        raise ValueError('unsafe work ledger batch')
    # The transaction's work lock serializes producers, including its children.
    # Install a complete record so an interrupted writer leaves no partial event.
    index = len(list(batch.glob('*.json')))
    _save(batch / f'{index:020}.json', event)


class LedgerBatch:
    """One outer work transaction's ordered journal, shared with its children."""

    def __init__(self, data):
        self.queue = Path(data).resolve() / '.work-ledger'
        self.queue.mkdir(mode=0o700, exist_ok=True)
        if self.queue.is_symlink() or not self.queue.is_dir():
            raise ValueError('unsafe work ledger queue')
        # The drainer can remove any committed ticket while a new transaction
        # starts. Allocate from a counter it never modifies.
        counter = self.queue / 'sequence'
        try:
            fd = os.open(counter, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            number = 1
        else:
            with os.fdopen(fd, encoding='utf-8') as stream:
                number = json.load(stream) + 1
        _save(counter, number)
        self.path = self.queue / f'{number:020}'

    @contextlib.contextmanager
    def recording(self):
        os.environ[BATCH_ENV] = str(self.path)
        try:
            yield
        finally:
            os.environ.pop(BATCH_ENV)

    # The owner commits the journal after releasing its work lock. Only the
    # detached drainer may wait for fleet publication, even for a single event.
    def publish(self):
        # Avoid taking the drain lock for read-only or no-op transactions.
        if not self.path.exists():
            return
        marker = _marker(self.path)
        marker.touch()
        if not self.path.exists():
            marker.unlink(missing_ok=True)
            return  # A later transaction has already published this one.
        _spawn_drainer(self.queue)


def _marker(batch):
    # A dot name stays outside the batch pattern older drainers still use.
    return batch.with_name(COMMITTED + batch.name)


def _batches(queue):
    batches = sorted(entry for entry in queue.iterdir() if entry.name.isdigit())
    for batch in batches:
        if batch.is_symlink() or not batch.is_dir():
            raise ValueError('unsafe work ledger batch')
    return batches


def _try_lock(path):
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BaseException:
        os.close(fd)
        raise
    return fd


def _pending(queue):
    batches = _batches(queue)
    # A committed ticket also proves that earlier work locks were released.
    # Keep older unmarked batches in order, including those left by an upgrade.
    for index in range(len(batches) - 1, -1, -1):
        if _marker(batches[index]).exists():
            return batches[:index + 1]
    return []


def _slice(batches):
    """Select consecutive events for one writer address in commit order."""
    entries, values = [], []
    address = None
    for batch in batches:
        for entry in sorted(batch.glob('*.json')):
            fd = os.open(entry, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, encoding='utf-8') as stream:
                home, state, config, kind, task, value = json.load(stream)
            destination = (home, state, config)
            if address is not None and address != destination:
                return address, entries, values
            address = destination
            entries.append(entry)
            values.append((kind, task, value))
            if len(entries) == SLICE_SIZE:
                return address, entries, values
    return address, entries, values


def _drain_once(queue):
    try:
        fd = _try_lock(queue / '.publish.lock')
    except BlockingIOError:
        return 'busy'  # A drainer from before the upgrade may still own it.
    try:
        batches = _pending(queue)
        if not batches:
            # A legacy drainer removes the batch but does not always know
            # about its commit marker.
            for marker in queue.glob(COMMITTED + '*'):
                if not marker.with_name(marker.name[len(COMMITTED):]).exists():
                    marker.unlink(missing_ok=True)
            return 'done'
        address, entries, values = _slice(batches)
        if entries:
            result = subprocess.run(['bash', str(WRITER), 'entity-batch'],
                                    input=json.dumps(values, ensure_ascii=False), text=True,
                                    env=_writer_env(*address))
            if result.returncode == 75:
                return 'busy'
            result.check_returncode()
            for entry in entries:
                entry.unlink()
        for batch in batches:
            if any(batch.glob('*.json')):
                break
            for entry in batch.iterdir():
                entry.unlink()  # Discard incomplete staging files from a stopped writer.
            batch.rmdir()
            _marker(batch).unlink(missing_ok=True)
        return 'more'
    finally:
        os.close(fd)


def _spawn_drainer(queue):
    try:
        fd = _try_lock(queue / '.drainer.lock')
    except BlockingIOError:
        return
    env = {key: value for key, value in os.environ.items() if key not in ('FM_WORK_OWNER_FD', BATCH_ENV)}
    try:
        subprocess.Popen([sys.executable, str(Path(__file__).resolve()), 'drain', str(queue), str(fd)],
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True, pass_fds=(fd,), env=env)
    finally:
        os.close(fd)


def drain(queue, fd):
    """Release the publish lock between slices and while the fleet lock is busy."""
    while True:
        try:
            while (result := _drain_once(queue)) != 'done':
                if result == 'busy':
                    time.sleep(1)
        finally:
            os.close(fd)
        # A producer may have marked its commit just before we released the
        # drainer slot. Recheck after releasing it to close that handoff race.
        if not any(marker.with_name(marker.name[len(COMMITTED):]).is_dir()
                   for marker in queue.glob(COMMITTED + '*')):
            return
        try:
            fd = _try_lock(queue / '.drainer.lock')
        except BlockingIOError:
            return


if __name__ == '__main__':
    if len(sys.argv) != 4 or sys.argv[1] != 'drain':
        sys.exit('usage: fm_work_ledger.py drain <work ledger queue> <drainer lock fd>')
    queue = Path(sys.argv[2])
    if queue.name != '.work-ledger' or queue.is_symlink() or not queue.is_dir():
        sys.exit('fm_work_ledger.py: unsafe work ledger queue')
    drain(queue, int(sys.argv[3]))
