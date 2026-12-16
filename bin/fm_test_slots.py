"""Live demand from the host test-slot owners, including runs waiting for a slot."""
import fcntl
from collections import Counter, defaultdict
from contextlib import ExitStack
import math
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time


def prefix():
    return f'firstmate-test-{os.getuid()}-'


def locked_text(path):
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, 'rb') as stream:
            info = os.fstat(descriptor)
            if info.st_uid != os.getuid() or not stat.S_ISREG(info.st_mode):
                return []
            try:
                fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return stream.read(16384).decode('ascii').split()
    except (OSError, UnicodeError):
        pass
    return []


# A waiter checks its runner's launcher on every poll; spawning ps for it made
# the runs waiting for a slot the host's largest source of new processes (on
# 11 Dec, 14 waiters started about 27 a second).  Linux answers from /proc;
# elsewhere ps answers, at most once per LAUNCHER_CHECK_SECONDS.
PROC_STAT = os.path.exists(f'/proc/{os.getpid()}/stat')
LAUNCHER_CHECK_SECONDS = 1.0
# A turn usually takes minutes, so a waiter starts at 0.1 s and doubles its
# pause up to one second. The same cadence bounds retries with older holders,
# which can free a slot without notifying the current waiter.
POLL_FIRST_SECONDS = 0.1
POLL_MAX_SECONDS = 1.0


def launcher_alive(runner, launcher):
    if PROC_STAT:
        try:
            with open(f'/proc/{runner}/stat', 'rb') as stream:
                return stream.read().rsplit(b')', 1)[1].split()[1] == str(launcher).encode()
        except (OSError, IndexError):
            return False
    result = subprocess.run(["ps", "-o", "ppid=", "-p", str(runner)],
                            capture_output=True, text=True)
    return result.stdout.strip() == str(launcher)


def runner_alive(runner):
    launcher = os.environ.get("FM_TEST_LAUNCHER")
    return not launcher or launcher_alive(runner, launcher)


def abandon(ready):
    try:
        Path(ready + '.abandoned').touch()
    except FileNotFoundError:
        # Runner cleanup can already have removed the scratch directory.
        pass
    return 130


def slot_records(directory):
    for path in directory.glob(prefix() + '[0-9]*.lock'):
        number = path.name[len(prefix()):-len('.lock')]
        if number.isdecimal() and (record := locked_text(path)):
            yield record


def contenders(directory, retry=None):
    for path in directory.glob(prefix() + 'run-*'):
        record = locked_text(path)
        if len(record) == 6 and record[1].isdecimal() and (
                record[4] == '0' or (record[4] == '2' and path == retry)):
            yield path, record


def turn_order(directory, retry=None):
    running, reserved = Counter(), Counter()
    waiting = list(contenders(directory, retry))
    locked = list(slot_records(directory))

    def checkout(pid):
        try:
            return (directory / f'firstmate-testrun-{os.getuid()}-{int(pid)}.root').read_bytes().rstrip(b'\n')
        except (OSError, ValueError):
            return b''

    # Older holders wrote only a PID. Relate that copy to a current owner if
    # possible while older runners finish on the same numbered locks.
    copies = defaultdict(set)
    if any(len(record) == 1 for record in locked):
        for _, record in waiting:
            copies[checkout(record[0])].add(record[5])
    for record in locked:
        if len(record) > 1:
            if len(record) == 3 and not Path(os.fsdecode(bytes.fromhex(record[2]))).exists():
                reserved[record[1]] += 1
            else:
                running[record[1]] += 1
        elif (root := checkout(record[0])) and len(copies[root]) == 1:
            running[next(iter(copies[root]))] += 1
    return sorted(waiting, key=lambda item: (
        item[1][3] != '1', running[item[1][5]], reserved[item[1][5]], item[1][2], item[0].name))


def priority_share_open(directory, owner, slots):
    """Publication priority covers all but one slot while other tasks may wait."""
    held = sum(1 for record in slot_records(directory) if len(record) > 1 and record[1] == owner)
    queued = sum(1 for _, record in contenders(directory) if record[3] == '1' and record[5] == owner)
    return held + queued < max(1, slots - 1)


def waiting_runners(directory, candidates):
    """Direct runners with live demand and no running or reserved slot.

    The signed-in user's flock is the evidence. Ignore stale files, mixed
    parallel runs and any unrelated wrapper sharing the same task name.
    """
    registered = {str(pid) for pid in candidates
                  if (directory / f"firstmate-testrun-{os.getuid()}-{pid}.root").is_file()}
    if not registered:
        return set()
    waiting, occupied = set(), set()
    for path in directory.glob(prefix() + 'run-*'):
        row = locked_text(path)
        if not row or row[0] not in registered:
            continue
        if len(row) == 6 and row[1].isdecimal() and row[4] in ('0', '2'):
            waiting.add(row[0])
        else:
            occupied.add(row[0])
    if not waiting:
        return set()
    occupied.update(row[0] for row in slot_records(directory))
    return {int(pid) for pid in waiting - occupied}


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def slot_available(fd):
    # Probe the existing slot descriptors under admission. A shared probe is
    # invisible to locked_text(), which treats an exclusive lock as a record.
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    fcntl.flock(fd, fcntl.LOCK_UN)
    return True


def local_fallback_room(slots):
    """Predict a useful local retry without reserving or waiting for a slot."""
    cores = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count()
    if not cores or os.getloadavg()[0] >= cores:
        return False
    if slots <= 0:
        return os.environ.get('FM_TEST_SKIP_HOST_LOCK') == '1'
    directory = Path(os.environ.get('FM_TEST_LOCK_DIR', '/tmp'))

    def available(path, *, numbered=False):
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return numbered and directory.is_dir()
        try:
            info = os.fstat(fd)
            return info.st_uid == os.getuid() and stat.S_ISREG(info.st_mode) and slot_available(fd)
        finally:
            os.close(fd)

    inherited = os.environ.get('FM_TEST_SLOT_TOKEN')
    if inherited and available(inherited):
        return True
    if not any(available(directory / (prefix() + f'{i}.lock'), numbered=True)
               for i in range(1, slots + 1)):
        return False
    # A newly freed slot can already be owed to a queued run. The receiver
    # must not shift work back on the strength of that transient gap.
    return not any(contenders(directory))


def reserve_legacy_turn(pool, slot, slots, local):
    # Older senders take one exclusive lock per CPU. A new holder shares
    # the surplus locks with other new holders and covers its own number.
    # Leave each unused numbered slot available to an old sender.
    if not slot or not pool:
        return True
    required = [pool[slot - 1], *pool[slots:]]
    for number, fd in local:
        if number and number != slot and not slot_available(fd):
            # A current peer already covers this number with a shared
            # lock. An old local peer needs coverage until we release.
            other = pool[number - 1]
            try:
                fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                if not slot_available(other):
                    return False  # Two independent old holders on one number.
            else:
                fcntl.flock(other, fcntl.LOCK_UN)
                required.append(other)
    acquired = []
    for fd in required:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            for prior in acquired:
                fcntl.flock(prior, fcntl.LOCK_UN)
            return False
        acquired.append(fd)
    return True


def request_reservation(directory, slots, cleanup):
    """Let one waiting publisher request one CPU reservation. Never revoke a lock."""
    for slot in range(1, slots + 1):
        row = locked_text(directory / (prefix() + f'{slot}.lock'))
        if len(row) != 3 or not row[0].isdecimal():
            continue
        try:
            running = os.fsdecode(bytes.fromhex(row[2]))
            if not running.endswith('.running') or os.path.exists(running):
                continue
            if not Path(running.removesuffix('.running') + '.yieldable').is_file():
                continue
            path = directory / (prefix() + 'publication.lock')
            fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NONBLOCK | os.O_NOFOLLOW, 0o600)
            try:
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
                    raise ValueError("invalid handoff file")
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                os.ftruncate(fd, 0)
                os.write(fd, f'{row[0]} {row[2]}\n'.encode('ascii'))
            except BaseException:
                os.close(fd)
                raise
            cleanup.callback(os.close, fd)
            return fd
        except (ValueError, OSError):
            return None
    return None


def yield_reservation(runner, ready):
    """Only a governor still waiting to launch can acknowledge this request."""
    if os.getenv('FM_TEST_PUBLISH') == '1' or not Path(ready + '.yieldable').is_file():
        return False
    directory = Path(os.environ.get('FM_TEST_LOCK_DIR', '/tmp'))
    request = locked_text(directory / (prefix() + 'publication.lock'))
    if request != [str(runner), os.fsencode(ready + '.running').hex()]:
        return False
    if os.path.lexists(ready + '.running') or not Path(ready).is_file():
        return False
    try:
        Path(ready + '.yielded').touch(exist_ok=False)
    except OSError:
        return False
    return True


def hold(slots, ready, notice, runner, owner_pid, cpu_wait, receiver=None):
    directory = Path(os.environ.get('FM_TEST_LOCK_DIR', '/tmp'))
    owner = os.fsencode(os.environ['FM_TEST_OWNER']).hex()
    priority = os.environ.get('FM_TEST_PUBLISH') == '1'
    marker = directory / (prefix() + f'prio-{os.getpid()}')
    inherited = os.environ.get('FM_TEST_SLOT_TOKEN')
    with ExitStack() as cleanup:
        def opened(path, create=False):
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW | (os.O_CREAT if create else 0), 0o600)
            cleanup.callback(os.close, fd)
            return fd

        demand, name = tempfile.mkstemp(prefix=prefix() + 'run-', dir=directory)
        demand_path = Path(name)
        cleanup.callback(demand_path.unlink, missing_ok=True)
        cleanup.callback(os.close, demand)
        admission = opened(directory / (prefix() + 'admission.lock'), create=True)
        fcntl.flock(demand, fcntl.LOCK_EX)
        fcntl.flock(admission, fcntl.LOCK_EX)
        try:
            # A publication task already holding its share queues as ordinary
            # work; on 9 Dec one publication run held both slots for hours.
            priority = priority and priority_share_open(directory, owner, slots)
            timestamp = time.time()
            head = f'{runner} {slots} {timestamp:.6f} {int(priority)} '.encode()
            os.write(demand, head + f'0 {owner}\n'.encode())
        finally:
            fcntl.flock(admission, fcntl.LOCK_UN)
        fds = [(i, opened(directory / (prefix() + f'{i}.lock'), create=True))
               for i in range(1, slots + 1)]
        # A remote suite has a private HOME. Its launcher supplies the
        # receiver directory explicitly. Fixtures keep both pools private.
        if receiver is None:
            root = directory if 'FM_TEST_LOCK_DIR' in os.environ else Path.home()
            receiver = root / 'fm-test-remote'
        pool = []
        if Path(receiver).is_dir():
            legacy = Path(receiver) / '.slots'
            legacy.mkdir(mode=0o700, exist_ok=True)
            pool = [opened(legacy / str(i), create=True)
                    for i in range(max(slots, os.cpu_count() or 1))]
        if inherited:
            fds.insert(0, (0, opened(inherited)))
        if priority:
            marker.touch()
            cleanup.callback(marker.unlink, missing_ok=True)
        held = None
        yielded = False
        request = None
        next_check = 0.0
        pause = POLL_FIRST_SECONDS
        while held is None:
            if not alive(owner_pid):
                return abandon(ready)
            if time.monotonic() >= next_check:
                if not runner_alive(runner):
                    return abandon(ready)
                next_check = time.monotonic() + LAUNCHER_CHECK_SECONDS
            fcntl.flock(admission, fcntl.LOCK_EX)
            try:
                # No turn can start while all of its slots are held. Only
                # rebuild the queue when at least one could admit this run.
                if any(slot_available(fd) for _, fd in fds):
                    old_priority_waiting = not priority and any(
                        path.name.removeprefix(prefix() + 'prio-').isdecimal()
                        and alive(int(path.name.removeprefix(prefix() + 'prio-')))
                        for path in directory.glob(prefix() + 'prio-*'))
                    waiting = [] if old_priority_waiting else turn_order(directory, demand_path)
                    for slot, fd in fds:
                        if slot and next((path for path, record in waiting if int(record[1]) >= slot), None) != demand_path:
                            continue
                        try:
                            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            continue
                        if not reserve_legacy_turn(pool, slot, slots, fds):
                            fcntl.flock(fd, fcntl.LOCK_UN)
                            # The old holder may need an inner local turn to
                            # finish. Yield even publication priority until
                            # this waiter can take both locks. State 2 keeps
                            # its age and is ranked only on its own retry.
                            if not yielded:
                                os.pwrite(demand, b'2', len(head))
                                marker.unlink(missing_ok=True)
                                yielded = True
                            continue
                        held = fd
                        break
                elif priority and not yielded and request is None:
                    request = request_reservation(directory, slots, cleanup)
                if held is not None:
                    if request is not None:
                        fcntl.flock(request, fcntl.LOCK_UN)
                    os.ftruncate(held, 0)
                    # Keep the same lock order as installed runners. Until CPU
                    # grants execution, this is a reservation for tie-breaking.
                    phase = ' ' + os.fsencode(ready + '.running').hex() if cpu_wait else ''
                    os.pwrite(held, f'{runner} {owner}{phase}\n'.encode(), 0)
                    os.pwrite(demand, b'1', len(head))
            finally:
                fcntl.flock(admission, fcntl.LOCK_UN)
            if held is None:
                try:
                    with open(notice, 'x'):
                        holders = [record[0] for record in slot_records(directory)]
                        print('fm-test-run.sh: waiting for host test slots held by PIDs ' +
                              ', '.join(holders) + '; skip: FM_TEST_SKIP_HOST_LOCK=1',
                              file=sys.stderr, flush=True)
                except FileExistsError:
                    pass
                except FileNotFoundError:
                    # The registered runner can retire its scratch between
                    # checking its owner and reporting this queued turn.
                    return abandon(ready)
                time.sleep(pause)
                pause = min(pause * 2, POLL_MAX_SECONDS)
        marker.unlink(missing_ok=True)
        try:
            Path(ready).touch()
        except FileNotFoundError:
            return abandon(ready)
        while alive(owner_pid):
            time.sleep(0.2)
    return 0


def sample():
    directory = Path(os.environ.get('FM_TEST_LOCK_DIR', '/tmp'))
    running, capacities, priority = set(), {}, set()
    waiting_since = {}
    occupied = 0
    for owner in slot_records(directory):
        if owner[0].isdecimal():
            running.add(owner[0])
            occupied += 1
    for path in directory.glob(prefix() + 'run-*'):
        record = locked_text(path)
        if len(record) >= 4 and record[0].isdecimal() and record[1].isdecimal():
            runner, slots, started, published = record[:4]
            try:
                started = float(started)
            except ValueError:
                continue
            if not math.isfinite(started) or int(slots) < 1:
                continue
            capacities[runner] = int(slots)
            # Legacy records infer from host locks. New holders also report
            # borrowed nested slots and waiting turns from already active runs.
            waiting = record[4] in ('0', '2') if len(record) >= 5 else runner not in running
            if waiting:
                waiting_since[runner] = min(waiting_since.get(runner, started), started)
            if published == '1':
                priority.add(runner)
    if not capacities:
        return None
    now = time.time()
    waiting = {runner: max(0, int(now - started)) for runner, started in waiting_since.items()}
    return dict(runs=len(capacities.keys() | running), slots=max(capacities.values()),
                occupied=occupied, waiting_runs=len(waiting),
                oldest_wait_s=max(waiting.values(), default=None),
                priority_wait_s=max((waiting[runner] for runner in waiting.keys() & priority), default=None))


if __name__ == '__main__':
    if sys.argv[1:2] == ['--local-fallback-room']:
        try:
            room = local_fallback_room(int(sys.argv[2]))
        except (OSError, AttributeError, IndexError, ValueError):
            room = False
        print('yes' if room else 'no')
        sys.exit(0)
    if len(sys.argv) > 1:
        _, slots, ready, notice, runner, owner_pid, cpu_wait, *receiver = sys.argv
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
        sys.exit(hold(int(slots), ready, notice, int(runner), int(owner_pid), cpu_wait == '1', *receiver))
    if state := sample():
        print(state['slots'], state['occupied'], state['waiting_runs'])
