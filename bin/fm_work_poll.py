"""Single-flight reuse of a successful automatic continuation projection."""

from contextvars import ContextVar
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import time

# Native dispatch readers capture inputs as the projection discovers them.
inputs = ContextVar('dispatch_inputs', default=None)
INTERVAL = 30


class DispatchInputs:
    def __init__(self, home):
        self.home = home
        self.sources = {}
        self.captured = {}
        self.dirs = {}
        self.unknown = False
        self.day = dt.date.today().isoformat()
        self.valid_until = float('inf')

    @staticmethod
    def stamp(path):
        info = path.lstat()
        identity = [info.st_dev, info.st_ino, info.st_mode, info.st_uid, info.st_gid]
        return identity + [info.st_mtime_ns, info.st_ctime_ns, info.st_size]

    def source_stamp(self, relative, dirs):
        # A registered plan may name an absolute file outside the home.
        absolute = relative.startswith('/')
        root = Path('/') if absolute else self.home
        relative = relative.lstrip('/') if absolute else relative
        if any(part in ('', '.', '..') for part in relative.split('/')):
            raise ValueError('invalid continuation input')
        path = root / relative
        parent = path.parent
        parent_key = (root, parent)
        if parent_key not in dirs:
            if parent == root:
                dirs[parent_key] = []
            else:
                key = str(parent) if absolute else str(parent.relative_to(root))
                ancestors = self.source_stamp(key, dirs)
                if ancestors is None or not stat.S_ISDIR(ancestors[-1][2]):
                    dirs[parent_key] = None
                else:
                    dirs[parent_key] = ancestors[:-1] + [ancestors[-1][:5]]
        ancestry = dirs[parent_key]
        if ancestry is None:
            return None
        try:
            return ancestry + [self.stamp(path)]
        except FileNotFoundError:
            return None

    def observe(self, path):
        key = str(path.relative_to(self.home)) if path.is_relative_to(self.home) else str(path)
        if key not in self.sources:
            self.sources[key] = self.source_stamp(key, self.dirs)

    def read(self, path, limit, read):
        key = path, limit
        if key not in self.captured:
            self.observe(path)
            try:
                value = read()
            except (OSError, ValueError) as exc:
                value = exc.with_traceback(None)
            self.captured[key] = value
        value = self.captured[key]
        if isinstance(value, Exception):
            raise value.with_traceback(None)
        return value

    def observe_deadline(self, instant):
        self.valid_until = min(self.valid_until, instant)

    def matches(self, sources):
        if not isinstance(sources, dict) or '.tasks.toml' not in sources:
            return False
        dirs = {}
        return all(stamp == self.source_stamp(path, dirs) for path, stamp in sources.items())

    def current(self):
        return (self.day == dt.date.today().isoformat() and time.time() < self.valid_until
                and self.matches(self.sources))


class ContinuationPoll(DispatchInputs):
    def __init__(self, home, code):
        super().__init__(home)
        self.state = home / 'state'
        self.code = code
        self.path = 'state/.work-continuations'

    def lock(self):
        if self.state.is_symlink() or not self.state.is_dir():
            return None
        lock = self.state / '.work-continuations.lock'
        fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                    or info.st_uid != os.geteuid() or info.st_mode & 0o077):
                raise ValueError('unsafe continuation poll lock')
            # The watcher and Stop share one cold projection. This cache lock
            # is acquired before any work-owner lock.
            fcntl.flock(fd, fcntl.LOCK_EX)
            return fd
        except BaseException:
            os.close(fd)
            raise

    def environment(self):
        # Include the canonical reader's installed code and interpreter, even
        # if they changed in-place without an update to Firstmate's checkout.
        cli, node = (shutil.which(command) for command in ('tasks-axi', 'node'))
        if not cli or not node:
            raise ValueError('canonical reader missing')
        cli = Path(cli).resolve(strict=True)
        package = cli.parent.parent
        files = [cli, Path(node).resolve(strict=True), Path(sys.executable).resolve(strict=True),
                 *(self.code / name for name in ('fm_work.py', 'fm_work_poll.py', 'fm_delivery.py',
                                                'fm_progress.py', 'fm_work_aliases.py',
                                                'fm_work_alignment.py'))]
        source = package / 'src'
        files.extend(sorted(source.rglob('*.js')))
        if (package / 'package.json').is_file():
            files.append(package / 'package.json')
        values = [(str(path), self.stamp(path)) for path in files]
        catalog = self.code.parent / 'locales/es.json'
        values.append((str(catalog), self.stamp(catalog) if catalog.is_file() else None))
        values.append(('config/language', self.source_stamp('config/language', {})))
        values.extend((name, os.environ.get(name)) for name in
                      ('TASKS_AXI_BACKEND', 'NODE_OPTIONS', 'NODE_PATH', 'TZ', 'FM_LANGUAGE'))
        return hashlib.sha256(json.dumps(values).encode()).hexdigest()

    def load(self, read, environment, valid_id):
        try:
            info = (self.home / self.path).lstat()
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_mode & 0o077 or info.st_nlink != 1):
                return None
            saved = json.loads(read(self.home, self.path))
            if saved['home'] != str(self.home) or saved['environment'] != environment:
                return None
            result = saved['result']
            if not isinstance(result, dict) or set(result) != {
                    'tasks', 'primary_tasks', 'dispatch_revision', 'alignment_review', 'implementation_wait',
                    'uncovered_implementation_wait'}:
                return None
            for name in ('tasks', 'primary_tasks'):
                rows = result[name]
                fields = {'id', 'state', 'kind'} if name == 'tasks' else {'id', 'state'}
                if not isinstance(rows, list) or any(
                        not isinstance(row, dict) or set(row) != fields or not valid_id(row['id'])
                        or row['state'] not in ('queued', 'in_flight')
                        or ('kind' in fields and not isinstance(row['kind'], str)) for row in rows):
                    return None
            if not re.fullmatch(r'[0-9a-f]{64}', result['dispatch_revision']):
                return None
            waiting = result['implementation_wait']
            if not isinstance(waiting, dict) or any(not valid_id(task) or not isinstance(reason, str)
                                                     for task, reason in waiting.items()):
                return None
            due = result['uncovered_implementation_wait']
            if (not isinstance(due, list) or any(not valid_id(task) or task not in waiting for task in due)
                    or len(set(due)) != len(due)):
                return None
            reviews = result['alignment_review']
            if not isinstance(reviews, dict) or any(
                    not valid_id(task) or not isinstance(hold, dict)
                    or hold.get('kind') != 'parked' or hold.get('from_') != 'plan'
                    or not isinstance(hold.get('reason'), str) or not isinstance(hold.get('review_due'), bool)
                    for task, hold in reviews.items()):
                return None
            holds = saved['worker_holds']
            if not isinstance(holds, dict) or any(not valid_id(i) or not isinstance(hold, str)
                                                  for i, hold in holds.items()):
                return None
            return saved
        except (OSError, KeyError, TypeError, ValueError):
            return None

    def hit_is_current(self, saved):
        try:
            return (self.matches(saved['sources']) and saved['day'] == dt.date.today().isoformat()
                    and 0 <= time.time() - saved['at'] < INTERVAL)
        except (OSError, KeyError, TypeError, ValueError):
            return False

    def save(self, result, worker_holds, environment):
        if self.unknown or self.day != dt.date.today().isoformat() or self.environment() != environment:
            return
        at = time.time()
        # An instant-based eligibility change can become due between polls
        # even when all the observed files and the calendar date still match.
        if self.valid_until <= at + INTERVAL:
            return
        fd, temp = tempfile.mkstemp(prefix='.work-continuations-', dir=self.state)
        try:
            with os.fdopen(fd, 'w') as stream:
                json.dump(dict(home=str(self.home), environment=environment, day=self.day, at=at,
                               sources=self.sources, result=result, worker_holds=worker_holds), stream)
            os.replace(temp, self.home / self.path)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
