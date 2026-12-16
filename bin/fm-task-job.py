#!/usr/bin/env python3
"""Run an explicit task job outside its worker conversation (Python 3.9+).

Submit: python3 fm-task-job.py STATE TASK NAME COMMAND [ARG...]
The current directory and PATH/HOME/temporary-directory settings are captured.
Other environment comes from the owning watcher, excluding the retiring
process scope and private session bus. Ordinary jobs keep their task as
FM_LOAD_ROOT_TASK, including through command wrappers and with the governor
off. Do not put credentials in arguments.
The owning watcher starts the command; NAME must be unique within this task.
STATE/TASK.jobs/NAME.json records pending/starting/running/stopping/stopped/done/failed,
PID and exit code. Parking keeps pending jobs queued and records the interruption
of running jobs as stopped with a stop_reason. Submit a new name to rerun a stopped job.
NAME.log holds redacted combined output. Poll the record before taking a safe
point, record it in the relay note, and wait for completion before task teardown.
After an ordinary job exits 0 with a log over 64 KiB, its runner copies the full
log, redacted again, to DATA/TASK/job-logs/*.log.gz (FM_DATA_OVERRIDE, else
STATE/../data). It does this only when DATA/TASK/brief.md shows the task's own
record and nothing else still writes the log. It verifies the copy, then
records log_archive {path, sha256, bytes} in NAME.json. NAME.log then becomes a
header naming the copy plus a redacted tail of at most 8 KiB (gzip -dc PATH
restores the stream). Each task can keep up to 200 archives or 32 MiB.
At either limit, or when the copy would not save space, keep the original.
Failed, stopped or unproven logs are left unchanged.
Automatic job-wait parking keeps ordinary jobs eligible to run and resumes
the worker when its observed jobs end. A deliberate park holds queued work.
Use --detach STATE TASK NAME to end that job's automatic wait without stopping it.
Jobs survive conversation relaunch, not machine restart or task teardown;
--dispatch removes TASK.jobs once TASK.meta is gone and no autodispatch
retry (the one job submitted before TASK.meta exists) is pending or running.
--observe STATE TASK reads an optional current wait from stdin and reports
up to eight worker jobs from the 32 most recently updated records, taking
[wait-job=NAME] first. A running record requires a live PID and matching scope when
recorded. Pending rows name the dispatch hold. A finishing runner still
owns the log filter. Only a successful exit confirms a pass. No command or
log is shown.
Temporary children should continue using the normal worker process scope.
Internal: --dispatch STATE (owning watcher), --run RECORD (outside worker scope),
--stop STATE TASK REASON (park controller with a pause marker or checkpoint),
--lifecycle STATE TASK NAME COMMAND [ARG...] (owning review adapter's park/resume),
--autodispatch STATE TASK HOME CONFIG (queued allocation retry).
Dispatchers share a nonblocking lock in STATE so a replacement watcher can
leave an in-flight pass to finish and try remaining pending jobs next poll.
With a desktop reserve, ordinary submissions from one task keep one place in
the governor queue. Other submissions stay pending until that place clears.
"""
from collections import deque
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
ACTIVE = ('starting', 'running', 'stopping')
SCOPE = 'FM_TASK_JOB_SCOPE'


def job_event(path, value, submitted=False):
    if os.getenv("FM_DIAGNOSTICS") == "0":
        return
    try:
        import fm_durations
        fm_durations.job(path, value, submitted)
    except Exception:
        # The job record remains authoritative even on a partial upgrade.
        pass


def write(path, value, event=True, pin=False):
    fd, name = tempfile.mkstemp(prefix=f'.{path.stem}-', suffix='.tmp', dir=path.parent)
    tmp = Path(name)
    lease = None
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream)
            if pin:
                # Publish the runner's ownership on the record inode itself.
                # Replacement or process exit ends it without a stale marker.
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                lease = os.dup(fd)
        tmp.replace(path)
        if event:
            job_event(path, value)
        return lease
    except BaseException:
        if lease is not None:
            os.close(lease)
        raise
    finally:
        tmp.unlink(missing_ok=True)


def runner_owns_result(path):
    """After the child exits distinguish a live publisher from a lost one."""
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False


def dispatch_lock(state):
    return (state / '.task-job-dispatch.lock').open('a')


def job_kind(item):
    if 'kind' in item:
        return item['kind']
    # Existing review records were ordinary jobs. These exact adapter entry
    # points are lifecycle operations, including across an installed upgrade.
    argv = item.get('argv', [])
    for script, verb in (('fm-procevent.sh', '_deliver-parked'),
                         ('fm-procevent-lavish.sh', '_park-owner')):
        if any(os.path.basename(arg) == script and next_arg == verb
               for arg, next_arg in zip(argv, argv[1:])):
            return 'lifecycle'
    return 'worker'


def observe(state, task, wait):
    directory = state / (task + '.jobs')
    wanted = set(re.findall(r'\[wait-job=([A-Za-z0-9_-][A-Za-z0-9._-]*)\]', wait))
    rows = []
    if directory.is_symlink():
        raise ValueError('invalid job directory')
    paths = {p for p in directory.glob('*.json') if re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9._-]*', p.stem)}
    paths.update(directory / (name + '.json') for name in wanted)
    candidates = []
    for path in paths:
        try:
            stamp = path.lstat().st_mtime_ns
        except OSError:
            stamp = 0
        candidates.append((path.stem not in wanted, -stamp, path))
    for other, newest, path in sorted(candidates)[:32]:
        item, status = {}, 'unknown'
        try:
            if not path.is_symlink() and path.is_file():
                info = path.stat()
                if info.st_size <= 262144:
                    item = json.loads(path.read_bytes())
                    if not isinstance(item, dict):
                        raise ValueError('invalid job')
                    if job_kind(item) != 'worker':
                        continue
                    status = item.get('state')
                    if status == 'done':
                        code = item.get('exit_code')
                        if type(code) is int:
                            status = 'passed' if code == 0 else 'failed'
                    elif status not in (*ACTIVE, 'pending', 'stopped', 'failed'):
                        status = 'unknown'
        except (OSError, ValueError, TypeError):
            status = 'unknown'
        rows.append((other, status not in ACTIVE, newest, path.stem, status, item))

    # Only inspect the selected PIDs. Never walk a machine-wide process tree
    # or copy the job's environment into the report.
    visible = []
    environment = live = None
    pending_reason = None
    for other, _, _, name, status, item in sorted(rows)[:8]:
        if status == 'running':
            pid, scope = item.get('pid'), item.get('scope')
            valid = type(pid) is int and 0 < pid < 2**31
            if valid and 'scope' in item:
                environment = environment or runpy.run_path(str(ROOT / 'fm-worker-processes.py'))['environment']
                # A zombie, an unreadable scope and a reused PID cannot attest this job.
                valid = isinstance(scope, str) and bool(scope) and os.fsencode(SCOPE + '=' + scope) in environment(pid)
            elif valid:
                live = live or runpy.run_path(str(ROOT / 'fm-pause-job.py'))['live']
                valid = live(pid)
            if not valid:
                try:
                    status = 'finishing' if runner_owns_result(directory / (name + '.json')) else 'unknown'
                except OSError:
                    status = 'unknown'
        row = dict(name=name, state=status, waited=not other)
        if status == 'pending':
            # All visible jobs belong to this worker. Probe its admission
            # and capacity once, independent of the number of pending jobs.
            if pending_reason is None:
                if not park_allows_dispatch(state / (task + '.parked')):
                    pending_reason = 'worker-parked'
                elif paused(directory / (name + '.json'), item):
                    pending_reason = 'operator-pause'
                elif task in (waiting_owners(state) or ()):
                    pending_reason = 'capacity'
                else:
                    pending_reason = 'awaiting-dispatch'
            row['pending_reason'] = pending_reason
        if status in ('passed', 'failed') and type(item.get('exit_code')) is int:
            row['exit_code'] = item['exit_code']
        visible.append(row)
    return dict(items=visible, omitted=max(0, len(candidates) - 32) + len(rows) - len(visible),
                observed_at=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()))


def park_allows_dispatch(receipt):
    if receipt.is_symlink() or (receipt.exists() and not receipt.is_file()):
        return False
    try:
        with receipt.open() as stream:
            keep = [line.strip() for line in stream if line.startswith('park_keep_jobs=')]
            return keep == ['park_keep_jobs=1']
    except FileNotFoundError:
        return True
    except (OSError, UnicodeError):
        return False


def paused(path, item):
    state = path.parent.parent
    task = path.parent.name[:-5]
    kind = job_kind(item)
    if kind == 'autodispatch':
        return False  # fm-autodispatch-retry.sh owns its admission
    if (state / '.pause-general').is_file():
        rc = subprocess.run(['bash', '-c', '. "$1"; fm_general_pause_admit "$2" "$3"',
                             '_', str(ROOT / 'fm-autodispatch-pause-lib.sh'), str(state), task],
                            stderr=subprocess.DEVNULL, check=False).returncode
        if rc == 75:
            return True
        if rc != 0:
            raise RuntimeError(f'cannot read pause admission for {task}')
    return kind != 'lifecycle' and not park_allows_dispatch(state / (task + '.parked'))


def waiting_owners(state):
    """Peek at real queue holders without sampling the machine or reaping jobs."""
    config = Path(os.environ.get('FM_CONFIG_OVERRIDE') or state.parent / 'config')
    if not (config / 'desktop-reserve').is_file():
        return None
    try:
        import fm_background
        import fm_governor
        if not fm_background.setting(config) or fm_governor.profile_source()[0] is None:
            return None
        return {ticket['owner'] for ticket in fm_governor.live_unit_records(fm_governor.governor_dir(), time.time())
                if ticket.get('kind') == 'job' and ticket.get('owner_state') == str(state)
                and ticket.get('state') == 'queued' and ticket.get('owner')}
    except (ImportError, AttributeError, OSError, TypeError, ValueError):
        # A partial upgrade still delegates final admission to the governor.
        return None


# An advisory index for the watcher, never a queue or launch receipt. A full
# read every five minutes also bounds reuse on filesystems with coarse clocks.
TERMINAL_LIMIT = 2048
TERMINAL_MAX_AGE = 300


def settled_keys(cache):
    try:
        st = cache.lstat()
        if (not stat.S_ISREG(st.st_mode) or st.st_size > TERMINAL_LIMIT * 32
                or st.st_size % 32 or not 0 <= time.time() - st.st_mtime < TERMINAL_MAX_AGE):
            return set()
        data = cache.read_bytes()
        return {data[i:i + 32] for i in range(0, len(data), 32)}
    except OSError:
        return set()


def save_settled(cache, keys):
    try:
        if cache.is_symlink():
            return
        fd, name = tempfile.mkstemp(dir=cache.parent, prefix='.settled-')
        tmp = Path(name)
        try:
            with os.fdopen(fd, 'wb') as stream:
                stream.write(b''.join(sorted(keys)))
            tmp.replace(cache)
        finally:
            tmp.unlink(missing_ok=True)
    except OSError:
        pass  # A read-only or full cache never blocks dispatch.


def dispatch_rows(state):
    """Skip only unchanged, previously terminal files under the dispatch lock."""
    cache = state / '.task-job-terminal-v1'
    previous = settled_keys(cache)
    current = set()
    for path in state.glob('*.jobs/*.json'):
        try:
            st = path.lstat()
        except FileNotFoundError:
            continue
        key = None
        if stat.S_ISREG(st.st_mode):
            fields = (path.parent.name, path.name, st.st_dev, st.st_ino, st.st_mode,
                      st.st_size, st.st_mtime_ns, st.st_ctime_ns)
            key = hashlib.sha256(os.fsencode(repr(fields))).digest()
            if key in previous:
                if len(current) < TERMINAL_LIMIT:
                    current.add(key)
                continue
        try:
            item = json.loads(path.read_text())
        except FileNotFoundError:
            continue
        if item['state'] in ('done', 'failed', 'stopped'):
            if key and len(current) < TERMINAL_LIMIT:
                current.add(key)
            continue
        yield path, item
    if current != previous:
        save_settled(cache, current)


def dispatch(state):
    for directory in state.glob('*.jobs'):
        # Only a queued autodispatch retry runs before TASK.meta exists, so
        # without TASK.meta and without a live retry the task was torn down.
        if not (state / (directory.name[:-5] + '.meta')).exists() and not any(
                item.get('kind') == 'autodispatch' and item.get('state') in ('pending', 'starting', 'running')
                for item in (json.loads(path.read_text()) for path in directory.glob('*.json'))):
            shutil.rmtree(directory)
    pending = []
    launching = set()
    for path, item in dispatch_rows(state):
        if item['state'] == 'pending':
            try:
                pending.append((path.stat().st_mtime_ns, path, item))
            except FileNotFoundError:
                continue
        elif item['state'] == 'starting' and job_kind(item) not in ('autodispatch', 'lifecycle'):
            # A second dispatcher can win the lock before the new runner.
            # A lost pre-launch record must not pin the task indefinitely.
            try:
                if 0 <= time.time() - path.stat().st_mtime < 30:
                    launching.add(path.parent.name[:-len('.jobs')])
            except FileNotFoundError:
                continue
    if not pending:
        return
    waiting = waiting_owners(state)
    if waiting is not None:
        waiting.update(launching)
        pending.sort(key=lambda row: (row[0], row[1]))
    for _, path, item in pending:
        owner = path.parent.name[:-len('.jobs')]
        ordinary = job_kind(item) not in ('lifecycle', 'autodispatch')
        if ordinary and waiting is not None and owner in waiting:
            continue
        if paused(path, item):
            # Ordinary jobs use the same home grant and parking receipt.
            # Check an unchanged owner once this pass, then retry next pass.
            if ordinary and waiting is not None:
                waiting.add(owner)
            continue
        if os.environ.get('FM_WORKER_PROCESS_SCOPE'):
            raise RuntimeError('job dispatch must run outside a worker scope')
        item.update(state='starting', scope=secrets.token_hex(16))
        write(path, item)
        try:
            subprocess.Popen([sys.executable, __file__, '--run', str(path)],
                             start_new_session=True, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             env=dict(os.environ, **{SCOPE: item['scope']}))
            if ordinary and waiting is not None:
                waiting.add(owner)
        except OSError as error:
            item.update(state='failed', error=str(error))
            write(path, item)


def legacy_runner(path, processes):
    """Find a pre-upgrade wrapper by the exact --run record in its argv."""
    rows = processes['snapshot']()
    for pid, (_, stamp) in rows.items():
        try:
            _, args = processes['executable_and_args'](pid)
        except (OSError, ValueError, IndexError, struct.error):
            continue
        if (len(args) < 4 or os.path.basename(args[1]) != b'fm-task-job.py'
                or args[2] != b'--run' or Path(os.fsdecode(args[3])).resolve() != path):
            continue
        try:
            if os.getsid(pid) == pid:
                return pid, stamp
        except ProcessLookupError:
            continue
    return None, None


def stop_jobs(state, task, reason):
    if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
        raise ValueError('invalid task name')
    if reason not in ('park', 'general-pause') or not (state / (task + '.parked')).is_file():
        raise ValueError('stopping task jobs requires a parking checkpoint')
    directory = state / (task + '.jobs')
    jobs = []
    with dispatch_lock(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for path in directory.glob('*.json'):
            item = json.loads(path.read_text())
            kind = job_kind(item)
            if (kind == 'autodispatch' or (kind == 'lifecycle' and reason != 'general-pause')
                    or item['state'] not in ACTIVE):
                continue
            item.update(state='stopping', stop_reason=reason)
            write(path, item)
            jobs.append((path, item))
    if not jobs:
        return
    processes = runpy.run_path(str(ROOT / 'fm-worker-processes.py'))
    for path, item in jobs:
        scope = item.get('scope')
        root, identity = (None, None) if scope else legacy_runner(path, processes)
        processes['cleanup'](scope, root, key=os.fsencode(SCOPE + '='),
                             stop_tests=True, root_identity=identity)
        # A legacy wrapper has no stop handshake. It may have written its
        # final result as it exited, so publish the pause after it is gone.
        with dispatch_lock(state) as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            item['state'] = 'stopped'
            write(path, item)


LOG_COMPACT_OVER = 65536
LOG_TAIL_BYTES = 8192
LOG_LINE_LIMIT = 1 << 20
LOG_ARCHIVE_BYTES = 32 << 20
LOG_ARCHIVE_COUNT = 200
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def file_identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def children_remain():
    """Reap exited orphans; report whether a descendant still runs (subreaper)."""
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return False
        if pid == 0:
            return True


def evidence_dir(state, task):
    """Open DATA/TASK/job-logs only beside the task's own brief, else None."""
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or state.parent / 'data')
    try:
        parent = os.open(data, DIRECTORY)
        try:
            top = os.open(task, DIRECTORY, dir_fd=parent)
        finally:
            os.close(parent)
    except OSError:
        return None
    try:
        if (os.fstat(top).st_uid != os.getuid()
                or not stat.S_ISREG(os.stat('brief.md', dir_fd=top, follow_symlinks=False).st_mode)):
            return None
        try:
            os.mkdir('job-logs', 0o700, dir_fd=top)
        except FileExistsError:
            pass
        fd = os.open('job-logs', DIRECTORY, dir_fd=top)
        if os.fstat(fd).st_uid != os.getuid():
            os.close(fd)
            return None
        return fd, Path(os.path.abspath(data / task / 'job-logs'))
    except OSError:
        return None
    finally:
        os.close(top)


def log_exclusively_held(path, source):
    """Darwin reparents descendants to launchd, beyond the child wait set.

    Accept only an affirmative listing of our one open descriptor for this
    specific log. An unavailable or inconclusive probe preserves the log.
    """
    if sys.platform == 'linux':
        return True  # run_job already checked its subreaper children
    if sys.platform != 'darwin':
        return False
    try:
        probe = subprocess.run(['/usr/sbin/lsof', '-nP', '-Fpf', '--', str(path)],
                               capture_output=True, timeout=4, check=False)
        return (probe.returncode == 0 and not probe.stderr and
                probe.stdout.splitlines() == [f'p{os.getpid()}'.encode(), f'f{source}'.encode()])
    except (OSError, subprocess.TimeoutExpired):
        return False


def compact_log(path, scope):
    """Move an oversized successful log's full stream to cold evidence.

    Any doubt keeps NAME.log unchanged. Only this call's own copies are ever
    removed, and a verified copy is kept whenever the original is gone.
    """
    log = path.with_suffix('.log')
    task = path.parent.name[:-len('.jobs')]
    try:
        source = os.open(log, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return
    with os.fdopen(source, 'rb') as stream:
        before = os.fstat(source)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid() or before.st_nlink != 1
                or before.st_size <= LOG_COMPACT_OVER or path.parent.is_symlink()):
            return
        opened = evidence_dir(path.parent.parent, task)
        if opened is None:
            return
        cold, cold_path = opened
        name = f'{path.stem}-{scope[:12]}-{secrets.token_hex(4)}.log.gz'
        partial, created, linked, committed, tail = '.' + name + '.partial', False, False, False, None
        try:
            # Only compact when the complete verified archive and the tail
            # fit the task's allowance and consume less than the original.
            # A competing completion may leave its original log in place.
            fcntl.flock(cold, fcntl.LOCK_EX | fcntl.LOCK_NB)
            room = LOG_ARCHIVE_BYTES
            with os.scandir(cold) as entries:
                for count, entry in enumerate(entries, 1):
                    if count >= LOG_ARCHIVE_COUNT or not entry.is_file(follow_symlinks=False):
                        return
                    room -= entry.stat(follow_symlinks=False).st_size
            if room <= 0:
                return
            credential = runpy.run_path(str(ROOT / 'fm-redact-log.py'))['CREDENTIAL']

            def redact(line):
                if credential.search(line.decode('utf-8', 'surrogateescape')):
                    return b'[REDACTED credential line]\n'
                return line

            digest, size, consumed, ring, held = hashlib.sha256(), 0, 0, deque(), 0
            fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=cold)
            created = True
            with os.fdopen(fd, 'wb') as raw:
                with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0, compresslevel=3) as packed:
                    while True:
                        line = stream.readline(LOG_LINE_LIMIT + 1)
                        if not line:
                            break
                        if len(line) > LOG_LINE_LIMIT:
                            raise ValueError('log line too long to redact')
                        consumed += len(line)
                        line = redact(line)
                        packed.write(line)
                        if raw.tell() > room:
                            raise ValueError('archive budget reached')
                        digest.update(line)
                        size += len(line)
                        ring.append(line)
                        held += len(line)
                        while len(ring) > 1 and held - len(ring[0]) >= LOG_TAIL_BYTES:
                            held -= len(ring.popleft())
                raw.flush()
                os.fsync(raw.fileno())
                stored = os.fstat(raw.fileno()).st_size
            if stored > room or stored + LOG_TAIL_BYTES + 2048 >= before.st_size:
                raise ValueError('archive does not fit or would not save space')
            # A writer that is still appending makes this copy incomplete.
            if consumed != before.st_size or file_identity(os.fstat(source)) != file_identity(before):
                raise ValueError('log changed while copying')
            check = hashlib.sha256()
            with os.fdopen(os.open(partial, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=cold), 'rb') as copy, \
                    gzip.GzipFile(fileobj=copy) as packed:
                for chunk in iter(lambda: packed.read(1 << 16), b''):
                    check.update(chunk)
            if check.digest() != digest.digest():
                raise ValueError('archive verification failed')
            # A hard link never replaces an existing name, unlike a rename.
            os.link(partial, name, src_dir_fd=cold, dst_dir_fd=cold)
            linked = True
            os.unlink(partial, dir_fd=cold)
            created = False
            os.fsync(cold)
            archive = cold_path / name

            joined = b''.join(ring)
            blob = joined[-LOG_TAIL_BYTES:]
            if len(blob) < len(joined):
                # Start on a whole line where possible; recheck every piece.
                cut = blob.find(b'\n')
                if 0 <= cut < len(blob) - 1:
                    blob = blob[cut + 1:]
            blob = b''.join(redact(piece) for piece in blob.splitlines(True))
            header = (f'[fm-task-job: last {len(blob)} of {size} redacted bytes; full log: '
                      f'gzip -dc {archive} (sha256 {digest.hexdigest()})]\n').encode()
            fd, tail = tempfile.mkstemp(prefix=f'.{path.stem}-', suffix='.tail', dir=path.parent)
            with os.fdopen(fd, 'wb') as out:
                out.write(header + blob)
                out.flush()
                os.fsync(out.fileno())
            if not log_exclusively_held(log, source):
                return
            with dispatch_lock(path.parent.parent) as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                item = json.loads(path.read_text())
                if (item.get('state') != 'done' or item.get('exit_code') != 0 or path.is_symlink()
                        or not os.path.samestat(os.fstat(cold), os.lstat(cold_path))
                        or item.get('scope') != scope or 'log_archive' in item
                        or file_identity(os.lstat(log)) != file_identity(before)):
                    raise ValueError('job record or log changed')
                item['log_archive'] = dict(path=str(archive), format='gzip', sha256=digest.hexdigest(),
                                           bytes=size, stored_bytes=stored, tail_bytes=len(blob))
                # The terminal result was already reported; this adds no event.
                write(path, item, event=False)
                committed = True
                os.replace(tail, log)
                tail = None
        except Exception:  # noqa: BLE001 - every failure keeps the original log
            pass
        finally:
            if tail:
                Path(tail).unlink(missing_ok=True)
            for leftover, own in ((partial, created), (name, linked and not committed)):
                if not own:
                    continue
                try:
                    if leftover == name and file_identity(os.lstat(log)) != file_identity(before):
                        continue  # the original is gone; this copy is the evidence
                    os.unlink(leftover, dir_fd=cold)
                except OSError:
                    pass
            os.close(cold)


def run_job(path):
    state = path.parent.parent
    with dispatch_lock(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        item = json.loads(path.read_text())
        if item['state'] != 'starting' or item.get('scope') != os.environ.get(SCOPE):
            return
        if paused(path, item):
            item['state'] = 'pending'
            write(path, item)
            return
        redact = None
        try:
            if job_kind(item) != 'autodispatch':
                # A job runs outside its worker but at the same priority.
                runpy.run_path(str(ROOT / 'fm-worker-processes.py'))['enable_subreaper']()
                try:
                    os.nice(int(os.environ.get('FM_WORKER_NICE', '10')))
                except (OSError, ValueError):
                    pass
            # An ordinary job name is unique. Never truncate an older
            # capture, even if a registration was reconstructed.
            mode = 'x' if job_kind(item) == 'worker' else 'w'
            with path.with_suffix('.log').open(mode) as log:
                redact = subprocess.Popen([sys.executable, str(ROOT / 'fm-redact-log.py')],
                                          stdin=subprocess.PIPE, stdout=log)
            argv = item['argv']
            env = dict(os.environ, **item['env'])
            env['FM_GOVERNOR_OWNER_STATE'] = str(path.parent.parent.resolve())
            ordinary = job_kind(item) not in ('autodispatch', 'lifecycle')
            if ordinary:
                # The watcher launches this job outside the worker's environment.
                # Nested checks still need the owner to verify the landing base.
                owner = path.parent.name[:-len('.jobs')]
                env['FM_LOAD_ROOT_TASK'] = owner
            if ordinary and env.get('FM_USAGE_PROFILE') != 'off':
                # An ordinary job is one unit of the machine's resource
                # governor: it queues for the shared pool and runs at the
                # usage profile's priority; off passes straight through.
                argv = [sys.executable, '-B', str(ROOT / 'fm-governor.py'), 'run', 'job',
                        '--owner', owner, '--'] + list(argv)
            try:
                child = subprocess.Popen(argv, cwd=item['cwd'], env=env,
                                         stdin=subprocess.DEVNULL, stdout=redact.stdin, stderr=subprocess.STDOUT)
            finally:
                redact.stdin.close()
        except OSError as error:
            if redact is not None:
                # A failed exec leaves the output filter as our only child.
                if not redact.stdin.closed:
                    redact.stdin.close()
                try:
                    redact.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    redact.kill()
                    redact.wait()
            item.update(state='failed', error=str(error))
            write(path, item)
            return
        item.update(state='running', pid=child.pid)
        lease = write(path, item, pin=True)
    # This runner is a subreaper: orphaned descendants of the job become its
    # children. Reap every child that exits until the job and its log filter
    # are both done; waiting on the job alone left the remote host with 139
    # defunct processes on 11 Dec.
    pending = {child.pid: None, redact.pid: None}
    while None in pending.values():
        try:
            pid, status = os.waitpid(-1, 0)
        except ChildProcessError:
            break
        if pid in pending:
            pending[pid] = os.waitstatus_to_exitcode(status)
    child.returncode = rc = 1 if pending[child.pid] is None else pending[child.pid]
    redact.returncode = 0 if pending[redact.pid] is None else pending[redact.pid]
    closed = False
    with dispatch_lock(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        current = json.loads(path.read_text())
        if (current.get('state') == 'running' and current.get('scope') == item.get('scope')
                and current.get('pid') == child.pid):
            item.update(state='done' if rc == 0 else 'failed', exit_code=rc)
            write(path, item)
            closed = rc == 0 and pending[redact.pid] == 0 and job_kind(item) == 'worker'
    os.close(lease)
    # Report the result first. Then move the log out of state only when the
    # filter flushed cleanly and no orphaned descendant could still write it.
    scope = item.get('scope')
    if closed and isinstance(scope, str) and re.fullmatch(r'[0-9a-f]{12,64}', scope) and not children_remain():
        compact_log(path, scope)


def job_path(state, task, name):
    if not all(re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', s) for s in (task, name)):
        raise ValueError('invalid task or job name')
    if (Path(state) / (task + '.jobs')).is_symlink() or (Path(state) / (task + '.meta')).is_symlink():
        raise ValueError('expected a local worker registration and job folder')
    record = dict(line.split('=', 1) for line in (Path(state) / (task + '.meta')).read_text().splitlines() if '=' in line)
    if record.get('kind') not in ('ship', 'scout', 'host'):
        raise ValueError('job requires a worker task')
    scope = os.environ.get('FM_WORKER_PROCESS_SCOPE')
    if scope and scope != record.get('process_scope'):
        raise ValueError('job scope differs from task metadata')
    return Path(state) / (task + '.jobs') / (name + '.json')


def main():
    if sys.argv[1] == '--observe':
        state, task = sys.argv[2:]
        if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
            raise ValueError('invalid task name')
        print(json.dumps(observe(Path(state), task, sys.stdin.read())))
        return
    if sys.argv[1] == '--detach':
        path = job_path(*sys.argv[2:])
        if path.is_symlink() or not path.is_file():
            raise FileNotFoundError(path)
        # Execution-state writes can race with detachment.
        marker = path.with_suffix('.no-wait')
        try:
            os.close(os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600))
        except FileExistsError:
            if marker.is_symlink() or not marker.is_file():
                raise ValueError('detachment marker is not a regular file')
        return
    if sys.argv[1] == '--autodispatch':
        _, _, state, task, home, config, *order = sys.argv
        if len(order) > 1 or order and order[0] and not re.fullmatch(r'[0-9a-f]{64}', order[0]):
            raise ValueError('invalid automatic dispatch order revision')
        if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
            raise ValueError('invalid task name')
        directory = Path(state) / (task + '.jobs')
        directory.mkdir(exist_ok=True)
        for path in directory.glob('autodispatch-*.json'):
            previous = json.loads(path.read_text())
            if previous.get('kind') == 'autodispatch' and previous.get('state') in ('pending', 'starting', 'running'):
                return
        env = {k: os.environ[k] for k in ('PATH', 'HOME', 'TMPDIR', 'GOTMPDIR', 'LANG') if k in os.environ}
        item = dict(kind='autodispatch', state='pending',
                    argv=['bash', str(ROOT / 'fm-autodispatch-retry.sh'), task, home, state, config, *order],
                    cwd=str(ROOT.parent), env=env)
        fd, stage = tempfile.mkstemp(prefix='.autodispatch-', suffix='.submit', dir=directory)
        path = directory / (Path(stage).name[1:-len('.submit')] + '.json')
        try:
            with os.fdopen(fd, 'w') as stream:
                json.dump(item, stream)
            os.link(stage, path)
            job_event(path, item, submitted=True)
        finally:
            os.unlink(stage)
        return
    if sys.argv[1] == '--dispatch':
        state = Path(sys.argv[2]).resolve()
        with dispatch_lock(state) as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return
            dispatch(state)
        return
    if sys.argv[1] == '--run':
        run_job(Path(sys.argv[2]))
        return
    if sys.argv[1] == '--stop':
        state, task, reason = sys.argv[2:]
        stop_jobs(Path(state).resolve(), task, reason)
        return
    lifecycle = sys.argv[1] == '--lifecycle'
    state, task, name, *argv = sys.argv[2 if lifecycle else 1:]
    if not argv:
        raise ValueError('task, unique job name and command required')
    path = job_path(state, task, name)
    directory = path.parent
    directory.mkdir(exist_ok=True)
    env = {k: os.environ[k] for k in ('PATH', 'HOME', 'TMPDIR', 'GOTMPDIR', 'LANG') if k in os.environ}
    stage = directory / (name + '.submit')
    fd = os.open(stage, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(fd, 'w') as stream:
            item = dict(state='pending', argv=argv, cwd=os.getcwd(), env=env)
            if lifecycle:
                item['kind'] = 'lifecycle'
            json.dump(item, stream)
        os.link(stage, path)
        job_event(path, item, submitted=True)
    finally:
        stage.unlink()
    print(path)


if __name__ == '__main__':
    main()
