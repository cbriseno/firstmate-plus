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
Jobs survive conversation relaunch, not machine restart or task teardown;
--dispatch removes TASK.jobs once TASK.meta is gone and no autodispatch
retry (the one job submitted before TASK.meta exists) is pending or running.
--observe STATE TASK reads an optional current wait from stdin and reports
up to eight worker jobs from the 32 most recently updated records, taking
[wait-job=NAME] first. A running record requires a live PID and matching scope when
recorded. Only a successful exit confirms a pass. No command or log is shown.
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
import fcntl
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


def write(path, value):
    fd, name = tempfile.mkstemp(prefix=f'.{path.stem}-', suffix='.tmp', dir=path.parent)
    tmp = Path(name)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream)
        tmp.replace(path)
        job_event(path, value)
    finally:
        tmp.unlink(missing_ok=True)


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
                status = 'unknown'
        visible.append(dict(name=name, state=status, waited=not other))
    return dict(items=visible, omitted=max(0, len(candidates) - 32) + len(rows) - len(visible),
                observed_at=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()))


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
    return kind != 'lifecycle' and (state / (task + '.parked')).is_file()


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
        try:
            if job_kind(item) != 'autodispatch':
                # A job runs outside its worker but at the same priority.
                runpy.run_path(str(ROOT / 'fm-worker-processes.py'))['enable_subreaper']()
                try:
                    os.nice(int(os.environ.get('FM_WORKER_NICE', '10')))
                except (OSError, ValueError):
                    pass
            with path.with_suffix('.log').open('w') as log:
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
            item.update(state='failed', error=str(error))
            write(path, item)
            return
        item.update(state='running', pid=child.pid)
        write(path, item)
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
    with dispatch_lock(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if json.loads(path.read_text()).get('state') == 'running':
            item.update(state='done' if rc == 0 else 'failed', exit_code=rc)
            write(path, item)


def main():
    if sys.argv[1] == '--observe':
        state, task = sys.argv[2:]
        if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
            raise ValueError('invalid task name')
        print(json.dumps(observe(Path(state), task, sys.stdin.read())))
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
    if not argv or not all(re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', s) for s in (task, name)):
        raise ValueError('task, unique job name and command required')
    record = dict(line.split('=', 1) for line in (Path(state) / (task + '.meta')).read_text().splitlines() if '=' in line)
    if record.get('kind') not in ('ship', 'scout', 'host'):
        raise ValueError('job requires a worker task')
    scope = os.environ.get('FM_WORKER_PROCESS_SCOPE')
    if scope and scope != record.get('process_scope'):
        raise ValueError('job scope differs from task metadata')
    directory = Path(state) / (task + '.jobs')
    directory.mkdir(exist_ok=True)
    path = directory / (name + '.json')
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
