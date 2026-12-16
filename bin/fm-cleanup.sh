#!/usr/bin/env bash
# Usage: fm-cleanup.sh --dry-run|--apply [TASK]
#        fm-cleanup.sh --inventory     measure disk use without selecting or retiring work
#        fm-cleanup.sh --materialize TASK DURABLE_FILE
#        fm-cleanup.sh --verify-recovery TASK
# A task's temporary root is retained whole. fm_task_scratch.py owns recovery
# checkpoints and the proof required to reclaim individual producer copies.
# Unregistered task work, caches, runtimes, profiles and home copies stay.
# With no TASK, also reclaim independently disposable temporary roots
# (/tmp and TMPDIR, or FM_CLEANUP_TEMP_ROOTS colon-separated), verified
# redundant clones, integrated backups and merged non-pool worktrees.
# The non-task temporary sweep uses fm-*, firstmate-* and configured globs,
# when unheld and older than FM_CLEANUP_STALE_HOURS (24 by default).
# A marked lab restricts the sweep to its own roots. No network access.
# FM_HOME and its data/state overrides select the owner.
# FM_CLEANUP_NOW (epoch seconds) is a test seam for the staleness clock.
set -eu
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
export FM_HOME="${FM_HOME:-${SCRIPT_DIR%/*}}"
export FM_DATA_OVERRIDE="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
export FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
TOOL="$SCRIPT_DIR/fm_task_scratch.py"

usage() { sed -n '2,/^set -eu$/{ /^#/s/^# //p; }' "$0"; }
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --inventory) [ "$#" = 1 ] || { usage >&2; exit 2; } ;;
  --dry-run|--apply) [ "$#" -le 2 ] ;;
  --verify-recovery) [ "$#" = 2 ] ;;
  --materialize) [ "$#" = 3 ] ;;
  *) usage >&2; exit 2 ;;
esac
if [ "$#" -ge 2 ] && [[ ! "$2" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
  echo 'invalid task id' >&2
  exit 2
fi
if [ -e "$FM_HOME/.fm-lab-home" ] || [ -L "$FM_HOME/.fm-lab-home" ]; then
    # shellcheck source=bin/fm-gate-refuse-lib.sh
    . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
    STATE="$FM_STATE_OVERRIDE" DATA="$FM_DATA_OVERRIDE" fm_lab_maintenance_env "$FM_HOME" "${SCRIPT_DIR%/bin}" || exit 1
fi
if [ "$#" -gt 1 ]; then
  case "$1" in
    --dry-run|--verify-recovery)
      exec python3 "$TOOL" "$@" ;;
  esac
  [ -d "$FM_STATE_OVERRIDE" ] && [ ! -L "$FM_STATE_OVERRIDE" ] || {
    echo 'retain state-root-unverified' >&2
    exit 1
  }

  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"

  lock_task() (
    local id=$1 result=0
    shift
    scratch_control_lock="$FM_STATE_OVERRIDE/.control-$id.lock"
    scratch_meta_lock=$(fm_meta_lock_path "$FM_STATE_OVERRIDE/$id.meta") || exit 1
    fm_lock_try_acquire "$scratch_control_lock" || { printf 'retain lifecycle-busy %s\n' "$id"; exit 75; }
    trap 'fm_lock_release "$scratch_control_lock"' EXIT
    fm_lock_try_acquire "$scratch_meta_lock" || { printf 'retain metadata-busy %s\n' "$id"; exit 75; }
    # The Python subprocess needs both locks through its last filesystem operation.
    trap 'fm_lock_release "$scratch_meta_lock" || true; fm_lock_release "$scratch_control_lock"' EXIT
    python3 "$TOOL" "$@" || result=$?
    return "$result"
  )
  if [ "$1" = --materialize ]; then
    lock_task "$2" "$@"
    exit
  fi

  python3 "$TOOL" --volume
  lock_task "$2" --apply-one "$2"
  exit
fi

python3 -B - "$1" "$SCRIPT_DIR" "$0" <<'PY'
import fcntl, fnmatch, json, os, pathlib, platform, re, shutil, stat, subprocess, sys, tarfile, tempfile, time
P = pathlib.Path
home, apply = P(os.environ['FM_HOME']).resolve(), sys.argv[1] == '--apply'
lab = (home / '.fm-lab-home').is_file()
data, state = (P(os.environ[key]).resolve() for key in ('FM_DATA_OVERRIDE', 'FM_STATE_OVERRIDE'))
config = P(os.environ.get('FM_CONFIG_OVERRIDE') or home / 'config')
scope = os.environ.get('FM_TEST_HOME_SCOPE')
bases = os.environ.get('FM_CLEANUP_TEMP_ROOTS')
if not bases:
    bases = str(P(scope) / 'tmp') if scope else ':'.join(['/tmp', os.environ.get('TMPDIR') or '/tmp'])
if scope and not lab:
    for base in bases.split(':'):
        if not base:
            continue
        resolved = P(base).resolve()
        if P(scope) not in resolved.parents and not any(
            (parent / '.fm-test-fixture').is_file() for parent in (resolved, *resolved.parents)
        ):
            sys.exit(f'test home isolation: refusing cleanup root {base}')
try:
    state.mkdir(parents=True, exist_ok=True)
    lock = open(state / '.cleanup.lock', 'a')
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print('busy another cleanup run holds the lock'); sys.exit(0)
except OSError:
    sys.exit('retain cleanup-lock-unavailable')
stale_hours = float(os.environ.get('FM_CLEANUP_STALE_HOURS') or 24)
cutoff = float(os.environ.get('FM_CLEANUP_NOW') or time.time()) - stale_hours * 3600
uid = os.getuid()
# POSIX units/flags shared by the GNU and BSD adapters; never parse human units.
df, du = {'Linux': (['df', '-Pk'], ['du', '-sk']),
          'Darwin': (['df', '-Pk'], ['du', '-sk'])}[platform.system()]
def run(args, env=None):
    return subprocess.check_output([str(a) for a in args], stderr=subprocess.DEVNULL, env=env)
def git(repo, *args):
    return run(['git', '-C', repo, *args]).decode().strip()

def task_history():
    script = '''
        . "$1/fm-tasks-axi-lib.sh" || exit
        . "$1/fm-backlog-transition-lib.sh" || exit
        fm_backlog_task_wait_states "$2" "$3"
    '''
    try:
        result = subprocess.run(
            ['bash', '-c', script, 'cleanup-history', sys.argv[2], str(data), str(config)],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=25,
            check=True)
    except (OSError, subprocess.SubprocessError):
        print('retain backlog-unavailable', str(data), flush=True)
        return {}
    states = {}
    for row in result.stdout.splitlines():
        task, _, rest = row.partition(b'\t')
        status = rest.split(b'\t', 1)[0]
        if status in (b'0', b'1', b'2', b'3'):
            states.setdefault(os.fsdecode(task), status)
    return states

def backlog_revision():
    try:
        info = (data / 'backlog.md').stat()
        return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns
    except FileNotFoundError:
        return None
    except OSError:
        return False

def has_receipt(task):
    try:
        record = json.loads((data / task / 'completion.json').read_text())
        return isinstance(record, dict) and record.get('valid') is True and record.get('id') == task
    except (OSError, ValueError):
        return False

def closed(task, historical=False):
    if not history_stable or backlog_revision() != history_revision:
        return False
    if any(os.path.lexists(state / (task + suffix)) for suffix in ('.meta', '.backlog-close')):
        return False
    status = history.get(task, history.get('*'))
    if status in (b'1', b'2'):
        return False
    if historical and status == b'0':
        return True
    return (status in (b'0', b'3') or history_revision is None) and has_receipt(task)

def measure(path):
    try:
        size = int(run(du + [path]).split()[0]); print('du_kib', size, str(path), flush=True)
        return size
    except (OSError, ValueError, subprocess.CalledProcessError):
        print('retain unreadable', str(path), flush=True); return 0

def remove(path, task, reason, source=None):
    if path.is_symlink() or not closed(task, historical=source is None):
        return
    size = measure(path)
    if apply and not closed(task, historical=source is None):
        return
    if apply and reason == 'clone-refs-in-source' and not isolated_repository(path):
        return
    print('apply' if apply else 'safe', reason, str(path), flush=True)
    if apply:
        if source:
            subprocess.check_call(['git', '-C', str(source), 'worktree', 'remove', str(path)])
        else:
            shutil.rmtree(path)
    totals[0] += size

roots = sorted(p for p in data.iterdir() if p.is_dir() and not p.is_symlink())
bases = sorted({os.path.realpath(b) for b in bases.split(':') if b and os.path.isdir(b)})
patterns = ['fm-*', 'firstmate-*']
try:
    for line in (config / 'cleanup-temp-patterns').read_text().splitlines():
        line = line.split('#', 1)[0].strip()
        if line and '/' not in line and line not in ('*', '.*'):
            patterns.append(line)
except OSError:
    pass
temps = []
for base in bases:
    try:
        names = sorted(os.listdir(base))
    except OSError:
        continue
    for name in names:
        path = P(base) / name
        if any(fnmatch.fnmatchcase(name, g) for g in patterns) and not path.is_symlink():
            try:
                if os.lstat(path).st_uid == uid:
                    temps.append(path)
            except OSError:
                pass

def snapshot(area, paths, detail=False):
    # One depth-limited summary charges a shared inode once, even if a
    # previous release shares it with hundreds of other task directories.
    # Only the original single-path check is used to estimate a removal.
    start = time.monotonic()
    try:
        options = ['du', '-k', '-x', '-d', '1'] if detail else ['du', '-k', '-x', '-s']
        expected = set(paths + (roots if detail else []))
        if any('\n' in str(p) or '\r' in str(p) for p in expected):
            raise ValueError
        rows = {}
        if paths:
            output = subprocess.check_output(options + paths, stderr=subprocess.DEVNULL,
                                             timeout=60, env=dict(os.environ, LC_ALL='C'))
            for line in output.splitlines():
                count, name = line.split(None, 1)
                path = P(os.fsdecode(name))
                if not count.isdigit() or path not in expected or path in rows:
                    raise ValueError
                rows[path] = int(count)
        if expected != rows.keys():
            raise ValueError
        size = sum(rows[path] for path in paths)
    except (OSError, ValueError, subprocess.SubprocessError):
        print('retain incomplete-inventory', area, flush=True)
        return False
    if sys.argv[1] != '--inventory':
        for path in (roots if detail else paths):
            print('du_kib', rows[path], str(path))
    count = len(roots if detail else paths)
    elapsed = int((time.monotonic() - start) * 1000)
    print('inventory_kib', area, size, count, elapsed, flush=True)
    if os.environ.get('FM_DIAGNOSTICS') != '0':
        try:
            sys.path.insert(0, sys.argv[2])
            from fm_durations import directory, emit, identity
            key = identity(directory(), 'inventory:' + str(data))
            emit('disk.inventory', item=key, area=area, size_kib=size, roots=count, ms=elapsed)
        except (ImportError, AttributeError, OSError, ValueError):
            pass
        finally:
            sys.path.pop(0)
    return True

print(run(df + [home]).decode(), end='', flush=True)
complete = snapshot('data', [data], detail=True)
pool = P.home() / '.treehouse'
if not lab and pool.is_dir() and not pool.is_symlink():
    complete = snapshot('worktrees', [pool]) and complete
if sys.argv[1] == '--inventory':
    store = home / '.git'
    if store.is_dir() and not store.is_symlink():
        complete = snapshot('repository', [store]) and complete
    complete = snapshot('temporary', temps) and complete
    sys.exit(0 if complete else 1)

def held_paths():
    """Paths processes hold as cwd, root or open file; None when unknowable."""
    held = set()
    if os.path.isdir('/proc/self/fd'):
        for pid in os.listdir('/proc'):
            if not pid.isdigit():
                continue
            links = ['/proc/%s/cwd' % pid, '/proc/%s/root' % pid]
            try:
                links += ['/proc/%s/fd/%s' % (pid, fd) for fd in os.listdir('/proc/%s/fd' % pid)]
            except OSError:
                pass
            for link in links:
                try:
                    held.add(os.readlink(link))
                except OSError:
                    pass
        return held
    try:
        out = subprocess.run(['lsof', '-n', '-w', '-F', 'n'], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=300).stdout.decode(errors='replace')
    except (OSError, subprocess.SubprocessError):
        return None
    return {line[1:] for line in out.splitlines() if line.startswith('n/')}

held = held_paths()
held_top, held_child = set(), set()
for h in held or ():
    for base in bases:
        if h.startswith(base + '/'):
            parts = h[len(base) + 1:].split('/')
            held_top.add(os.path.join(base, parts[0]))
            if len(parts) > 1:
                held_child.add(os.path.join(base, parts[0], parts[1]))

def is_held(path, top=True):
    return held is None or str(path) in (held_top if top else held_child)

def linked_outside(git_file, root):
    try:
        line = git_file.read_text().strip()
    except OSError:
        return True
    if not line.startswith('gitdir:'):
        return True
    target = os.path.realpath(os.path.join(os.path.dirname(str(git_file)), line[7:].strip()))
    return not (target + '/').startswith(os.path.realpath(str(root)) + '/')

def scan(root):
    """stale, fresh, mount, linked-worktree or unreadable for one temp path."""
    try:
        top = os.lstat(root)
    except OSError:
        return 'gone'
    stack = [str(root)]
    while stack:
        cur = stack.pop()
        try:
            st = os.lstat(cur)
        except OSError:
            continue
        if st.st_dev != top.st_dev:
            return 'mount'
        # A directory's change time shows entries made or removed in this
        # root, however old their content. A file's change time also moves
        # when another path links or unlinks it, and a shared file's content
        # time when that path freshens it, as the repository a `git clone
        # --local` copy came from does with its packs and loose objects; a
        # file counts by its content time, and only while unshared.
        if stat.S_ISDIR(st.st_mode):
            if max(st.st_mtime, st.st_ctime) > cutoff:
                return 'fresh'
        elif st.st_nlink < 2 and st.st_mtime > cutoff:
            return 'fresh'
        if stat.S_ISDIR(st.st_mode):
            try:
                with os.scandir(cur) as entries:
                    for entry in entries:
                        if entry.name == '.git' and entry.is_file(follow_symlinks=False) and linked_outside(P(entry.path), root):
                            return 'linked-worktree'
                        stack.append(entry.path)
            except OSError:
                return 'unreadable'
    return 'stale'

def drop(path, reason, root=None):
    if protected_task_temp(root or path):
        print('retain task-recovery-required', str(root or path)); return
    size = measure(path)
    if apply and protected_task_temp(root or path):
        print('retain task-recovery-required', str(root or path)); return
    print('apply' if apply else 'safe', reason, str(path), flush=True)
    if apply:
        if path.is_dir() and not path.is_symlink():
            try:
                shutil.rmtree(path)
            except OSError:
                print('retain removal-incomplete', str(path), flush=True)
                return
        else:
            try:
                path.unlink()
            except OSError:
                print('retain removal-incomplete', str(path), flush=True)
                return
        if os.path.lexists(path):
            print('retain removal-incomplete', str(path), flush=True)
            return
    totals[0] += size
repos = []
for repo in [home] + list((home / 'projects').glob('*')):
    if lab and (not (repo / '.git').is_dir() or (repo / '.git').is_symlink()
                or repo.is_symlink()):
        continue
    try:
        origin = git(repo, 'remote', 'get-url', 'origin')
        objects = set(line.split()[0] for line in git(repo, 'rev-list', '--objects', '--all').splitlines())
        repos.append((repo, origin, objects))
    except (OSError, subprocess.CalledProcessError):
        pass

def source_for(path, backup=False):
    origin = (path / 'repository').read_text().strip() if backup else git(path, 'remote', 'get-url', 'origin')
    return next((r for r in repos if origin in (r[1], str(r[0]))), None)

def gitfile_or_symlink(path):
    marker = path / '.git'
    return os.path.lexists(marker) and (marker.is_symlink() or not marker.is_dir())

def isolated_repository(path):
    if path.is_symlink() or gitfile_or_symlink(path):
        return False
    storage = path / '.git' if (path / '.git').is_dir() else path
    try:
        listing = run(['git', '-C', path, 'worktree', 'list', '--porcelain', '-z'])
        record, separator, rest = listing.partition(b'\0\0')
        fields = record.split(b'\0')
        if not separator or rest or fields[0] != b'worktree ' + os.fsencode(path.resolve()):
            return False
        if len(fields) < 2 or (fields[1] != b'bare' and not fields[1].startswith(b'HEAD ')):
            return False
        # Git can omit a damaged registration. Submodule refs also belong to
        # their own stores even when every populated checkout is clean.
        with os.scandir(storage) as entries:
            names = {entry.name for entry in entries}
        if names.intersection(('modules', 'commondir')):
            return False
        if 'worktrees' in names:
            registrations = storage / 'worktrees'
            if not stat.S_ISDIR(registrations.lstat().st_mode):
                return False
            with os.scandir(registrations) as entries:
                if next(entries, None) is not None:
                    return False
        return disposable_tree(path, own_git=True)
    except (OSError, ValueError, subprocess.CalledProcessError):
        return False

def redundant(path):
    if gitfile_or_symlink(path):
        return False
    src = source_for(path)
    if not src or (git(path, 'rev-parse', '--is-bare-repository') != 'true' and git(path, 'status', '--porcelain', '--untracked-files=all', '--ignored')):
        return False
    refs = set(git(path, 'for-each-ref', '--format=%(objectname)').splitlines())
    refs.add(git(path, 'rev-parse', 'HEAD'))
    return refs <= src[2] and isolated_repository(path)

def integrated_backup(path):
    src = source_for(path, True)
    if not src:
        return False
    repo = src[0]
    patch = path / 'changes.patch'
    with tempfile.TemporaryDirectory(prefix='fm-cleanup-') as tmp:
        env = dict(os.environ, GIT_INDEX_FILE=str(P(tmp) / 'index'))
        run(['git', '-C', repo, 'read-tree', 'main'], env)
        if patch.stat().st_size:
            run(['git', '-C', repo, 'apply', '--cached', '--reverse', '--check', patch], env)
    with tarfile.open(path / 'untracked.tar') as archive:
        for member in archive.getmembers():
            if member.isdir():
                continue
            if not member.isfile() or run(['git', '-C', repo, 'show', 'main:' + member.name]) != archive.extractfile(member).read():
                return False
    return True

def disposable_tree(path, own_git=False):
    # A disposable parent cannot certify custody of a repository or backup.
    if held is None or any(p == str(path) or p.startswith(str(path) + '/') for p in held):
        return False
    device = path.stat().st_dev

    def unreadable(error):
        raise error

    for current, dirs, files in os.walk(path, onerror=unreadable):
        directory = P(current)
        if any((directory / name).lstat().st_dev != device for name in dirs + files):
            return False
        if own_git and directory == path:
            if '.git' in dirs:
                dirs.remove('.git')
        elif '.git' in dirs or '.git' in files or ('HEAD' in files and 'objects' in dirs):
            return False
        if any(name.startswith('worktree-backup.') for name in dirs):
            return False
    return True

def protected_task_temp(path):
    if not path.name.startswith('fm-'):
        return False
    task = path.name[3:]
    # Live and historical task IDs share the temp directory across homes.
    # Go's native child and spawn's home-qualified launch path also identify
    # a task namespace even if this home's records do not know that task.
    return (task in history or os.path.lexists(data / task) or
            any(os.path.lexists(state / (task + suffix)) for suffix in ('.meta', '.parked', '.backlog-close')) or
            os.path.lexists(path / 'gotmp') or
            re.fullmatch(r'.+\+[0-9a-fA-F]{64}', task) is not None)


def collect_task_copies():
    # The targeted entry point uses the task lifecycle locks for apply.
    # Keep the full sweep lock across both paths and report one KiB total.
    mode = '--apply' if apply else '--dry-run'
    total = 0
    key = 'removed_kib' if apply else 'reclaimable_kib'
    for root in roots:
        if (not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]*', root.name) or
                not os.path.lexists(root / 'scratch-copies')):
            continue
        result = subprocess.run(['bash', sys.argv[3], mode, root.name],
                                stdout=subprocess.PIPE, text=True)
        for line in result.stdout.splitlines():
            if line.startswith(key + ' '):
                total += int(line.split()[1])
            elif line.startswith(('safe ', 'apply ', 'retain ')):
                print(line, flush=True)
    return total


history_revision = backlog_revision()
history = task_history()
history_stable = history_revision is not False and backlog_revision() == history_revision
totals = [collect_task_copies()]
for root in roots:
    task = root.name
    if not closed(task, historical=True):
        if history.get(task, history.get('*')) == b'3' and not has_receipt(task):
            print('retain unknown-task', str(root))
        continue
    for current, dirs, files in os.walk(root, followlinks=False):
        path = P(current)
        dirs[:] = [d for d in dirs if not (path / d).is_symlink() and d != '.git']
        if path == root:
            continue
        reason = None
        try:
            if path.name.startswith('worktree-backup.'):
                reason = 'backup-in-main' if integrated_backup(path) else None
                dirs[:] = []
            elif gitfile_or_symlink(path):
                dirs[:] = []
            elif (path / '.git').exists() or ((path / 'HEAD').is_file() and (path / 'objects').is_dir()):
                reason = 'clone-refs-in-source' if redundant(path) else None
            elif path.parent == root:
                print('retain unregistered-task-data', str(path), flush=True)
        except (OSError, ValueError, subprocess.CalledProcessError, tarfile.TarError):
            reason = None
        if reason:
            remove(path, task, reason); dirs[:] = []

for path in temps:
    if protected_task_temp(path):
        print('retain task-recovery-required', str(path)); continue
    if is_held(path):
        print('retain in-use', str(path)); continue
    verdict = scan(path)
    if verdict == 'stale':
        drop(path, 'stale-scratch'); continue
    # Only a fresh plain directory is thinned; a repository stays whole.
    if verdict != 'fresh' or not path.is_dir() or path.is_symlink() or os.path.lexists(path / '.git'):
        continue
    try:
        children = sorted(path.iterdir())
    except OSError:
        continue
    for child in children:
        if child.is_symlink() or is_held(child, top=False):
            continue
        if scan(child) == 'stale':
            drop(child, 'stale-scratch-entry', root=path)
# Returned pool slots are shared infrastructure, never removed behind Treehouse.
for repo, _, _ in ([] if lab else repos):
    for block in git(repo, 'worktree', 'list', '--porcelain').split('\n\n'):
        fields = dict(line.split(' ', 1) for line in block.splitlines() if ' ' in line)
        path, branch = P(fields.get('worktree', '/')), fields.get('branch', '')
        task = branch[len('refs/heads/fm/'):]
        if not branch.startswith('refs/heads/fm/') or not closed(task):
            continue
        try:
            if (P.home() / '.treehouse') in path.resolve().parents or path.resolve() == repo.resolve():
                print('retain managed-worktree', str(path)); continue
            if not git(path, 'status', '--porcelain', '--untracked-files=all', '--ignored'):
                run(['git', '-C', repo, 'merge-base', '--is-ancestor', git(path, 'rev-parse', 'HEAD'), 'main'])
                remove(path, task, 'closed-merged-worktree', repo)
        except (OSError, subprocess.CalledProcessError):
            print('retain unmerged-or-dirty-worktree', str(path))
# A closed task's primary-action folder keeps only settlement receipts once its
# last action is settled. They stop a settled key from reopening while the task
# lives; once it is closed nothing reads them, yet every watcher round visits the
# folder. Unlink only the receipts seen, so an action opened meanwhile keeps the
# folder (rmdir refuses a non-empty one).
actions_root = state / 'primary-actions'
if actions_root.is_dir() and not actions_root.is_symlink():
    for folder in sorted(actions_root.iterdir()):
        if folder.is_symlink() or not folder.is_dir() or not re.fullmatch(r'[A-Za-z0-9._-]+', folder.name):
            continue
        try:
            entries = list(folder.iterdir())
        except OSError:
            continue
        if any(not entry.name.startswith('.') or not entry.is_file() or entry.is_symlink() for entry in entries):
            continue
        if not closed(folder.name, historical=True):
            continue
        print('apply' if apply else 'safe', 'closed-task-primary-actions', str(folder), flush=True)
        if apply:
            try:
                for entry in entries:
                    entry.unlink()
                folder.rmdir()
            except OSError:
                print('retain primary-actions-changed', str(folder), flush=True)
print('reclaimable_kib' if not apply else 'removed_kib', totals[0])
print('Outside Firstmate: report remaining disk use to the user; no external paths are deleted.')
PY
