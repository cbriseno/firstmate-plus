"""File-change adapters for the resident watcher (bin/fm-watchd.py).

Every adapter observes the same declared directory plan and reports changes
as (directory, name, kind) tuples without starting any process. The adapter
is chosen by capability, never by operating-system name:

- inotify through ctypes on libc (Linux). libc is loaded with
  ctypes.CDLL(None) or "libc.so.6"; ctypes.util.find_library is never used
  because it starts subprocesses. IN_Q_OVERFLOW reports an "overflow"
  change, which obliges the consumer to rescan.
- select.kqueue with EVFILT_VNODE (macOS and the BSDs). A directory event
  only says that the directory changed, so the adapter diffs that one
  directory's declared entries. Hot files (the declared append targets) get
  their own vnode watch up to a descriptor budget; the soft RLIMIT_NOFILE is
  raised to the hard limit first and whatever does not fit is rescanned.
- os.scandir polling of the declared entries only, starting at 1 s and
  backing off to 8 s while nothing changes. FM_WATCHD_FS=scan forces it.
  Each cycle stats every non-literal directory and relists only those whose
  own identity moved (or moved too recently to trust a coarse timestamp),
  and lstats the hot files it already knows. A rolling full relist, a slice
  per cycle, covers every directory within SCAN_FULL seconds: it is what sees
  an in-place write to a file that is neither hot nor in a moved directory,
  and the literal data/<task>/ folders.

A directory plan is a list of DirSpec. Only names a spec declares as
interesting are reported, and only children the spec declares become
watched subdirectories, so the adapters never walk the whole state tree.
"""

import errno
import os
import select
import stat
import struct
import sys
import time

KINDS = ("create", "modify", "attrib", "delete", "overflow")

SCAN_MIN = 1.0
SCAN_MAX = 8.0
# Every directory is fully relisted at least this often by the scan.
SCAN_FULL = 120.0
# A directory whose mtime is this close to its last listing is relisted again:
# a second change inside one coarse timestamp tick leaves the mtime unchanged.
SCAN_RACY = 2.0
# Names whose filter result a directory remembers before starting over.
MEMO_MAX = 8192


class DirSpec(object):
    """One watched directory.

    interest(name) -> bool selects the entries whose changes are reported.
    hot(name) -> bool marks entries that are appended in place; the kqueue
    adapter needs a per-file watch for those. child(name) -> DirSpec or None
    declares a watched subdirectory. literals, when given, is the complete
    tuple of names the directory can declare (no globs, no children): such a
    directory is read with one lstat per name instead of being listed, which
    matters for the thousands of data/<task>/ folders. Set poll_literals
    for a small set of active controls that must be checked on every
    fallback scan instead of waiting for the full sweep.
    """

    def __init__(self, path, interest, hot=None, child=None, literals=None, poll_literals=False):
        self.path = os.path.abspath(path)
        self.interest = interest
        self.hot = hot or (lambda name: False)
        self.child = child or (lambda name: None)
        self.literals = tuple(literals) if literals is not None else None
        self.poll_literals = poll_literals
        self._relevant = {}

    def relevant(self, name):
        """Whether a listing keeps name: declared interest or a child folder.

        Names recur across listings, so the answer is remembered (bounded).
        """
        known = self._relevant.get(name)
        if known is None:
            if len(self._relevant) >= MEMO_MAX:
                self._relevant.clear()
            known = self._relevant[name] = bool(self.interest(name)) or \
                self.child(name) is not None
        return known


def identity(path):
    try:
        info = os.lstat(path)
    except OSError:
        return None
    return (info.st_ino, info.st_size, info.st_mtime_ns, stat.S_IFMT(info.st_mode))


def list_entries(spec):
    """Declared entries of one directory: {name: identity}. Missing is {}."""
    found = {}
    if spec.literals is not None:
        for name in spec.literals:
            ident = identity(os.path.join(spec.path, name))
            if ident is not None:
                found[name] = ident
        return found
    try:
        with os.scandir(spec.path) as entries:
            for entry in entries:
                if not spec.relevant(entry.name):
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                found[entry.name] = (info.st_ino, info.st_size, info.st_mtime_ns,
                                     stat.S_IFMT(info.st_mode))
    except OSError:
        return {}
    return found


def diff_entries(before, after):
    """Changes between two listings, as (name, kind)."""
    changes = []
    for name, ident in after.items():
        old = before.get(name)
        if old is None:
            changes.append((name, "create"))
        elif old[0] != ident[0]:
            changes.append((name, "create"))
        elif old[1] != ident[1]:
            changes.append((name, "modify"))
        elif old[2] != ident[2]:
            changes.append((name, "attrib"))
    for name in before:
        if name not in after:
            changes.append((name, "delete"))
    return changes


class _Tree(object):
    """The expanded directory plan shared by every adapter."""

    def __init__(self, roots):
        self.specs = {}
        # The listing taken when a directory joined the plan, so the owner can
        # seed its index without listing everything a second time.
        self.listings = {}
        self.listed_at = {}  # wall time each listing started
        for spec in roots:
            self.add(spec)

    def add(self, spec):
        if spec.path in self.specs:
            return []
        self.specs[spec.path] = spec
        added = [spec]
        self.listed_at[spec.path] = time.time()
        listing = list_entries(spec)
        self.listings[spec.path] = listing
        for name in listing:
            child = spec.child(name)
            if child is not None and os.path.isdir(os.path.join(spec.path, name)):
                added.extend(self.add(child))
        return added

    def remove_under(self, path):
        prefix = path.rstrip(os.sep) + os.sep
        gone = [p for p in self.specs if p == path or p.startswith(prefix)]
        for p in gone:
            del self.specs[p]
            self.listings.pop(p, None)
            self.listed_at.pop(p, None)
        return gone


# ---------------------------------------------------------------- scan

class ScanAdapter(object):
    name = "scan"

    def __init__(self, roots, clock=time.monotonic, wall=time.time):
        self.tree = _Tree(roots)
        self.clock = clock
        self.wall = wall
        self.snapshots = {}
        self.dirs = {}  # path -> (identity of the directory, wall time listed)
        self.hot = {}  # path -> hot names of its last listing
        for path, spec in self.tree.specs.items():
            # Reuse the plan's own listing; a change made while it was taken
            # has an mtime past its start, which the racy rule relists.
            self.snapshots[path] = self.tree.listings.get(path, {})
            self._hot_names(spec)
            ident = identity(path) if spec.literals is None else None
            self.dirs[path] = (ident, self.tree.listed_at.get(path, 0.0))
        self.interval = SCAN_MIN
        self.next_at = self.clock() + self.interval
        self.scans = 0
        self.relists = 0
        # Paths still due in the current rolling full pass. The plan was just
        # listed, so the first pass starts one period from now.
        self.roll = []
        self.roll_started = self.clock()

    def fileno(self):
        return None

    def timeout(self):
        return max(0.0, self.next_at - self.clock())

    def read(self):
        if self.clock() < self.next_at:
            return []
        changes = self.cycle()
        if changes:
            self.interval = SCAN_MIN
        else:
            self.interval = min(SCAN_MAX, self.interval * 2)
        self.next_at = self.clock() + self.interval
        return changes

    def scan_all(self):
        """Relist every directory now."""
        self.scans += 1
        changes = []
        for path in list(self.tree.specs):
            spec = self.tree.specs.get(path)
            if spec is not None:
                changes.extend(self._scan_dir(spec))
        return changes

    def cycle(self):
        """One incremental pass: moved directories, hot files, a rolling slice."""
        self.scans += 1
        now = self.clock()
        if not self.roll and now >= self.roll_started + SCAN_FULL:
            # A new pass starts once the previous one's period has ended.
            self.roll = list(self.tree.specs)
            self.roll_started = now
        rolling = set()
        if self.roll:
            # Spread what is left of the pass over the cycles left in it.
            left = (self.roll_started + SCAN_FULL - now) / max(self.interval, SCAN_MIN)
            take = max(1, int(len(self.roll) / max(1.0, left) + 0.999))
            rolling = set(self.roll[-take:])
            del self.roll[-take:]
        changes = []
        for path in list(self.tree.specs):
            spec = self.tree.specs.get(path)
            if spec is None:
                continue
            if path in rolling or self._dir_moved(spec):
                changes.extend(self._scan_dir(spec))
            elif spec.literals is None:
                changes.extend(self._hot_files(spec))
        return changes

    def _dir_moved(self, spec):
        if spec.literals is not None:
            return spec.poll_literals
        seen = self.dirs.get(spec.path)
        now = identity(spec.path)
        if seen is None or now != seen[0]:
            return True
        return now is not None and seen[1] - now[2] / 1e9 < SCAN_RACY

    def _hot_files(self, spec):
        snap = self.snapshots.get(spec.path, {})
        changes = []
        for name in self.hot.get(spec.path, ()):
            old = snap.get(name)
            if old is None:
                continue
            ident = identity(os.path.join(spec.path, name))
            if ident == old:
                continue
            if ident is None:
                del snap[name]
            else:
                snap[name] = ident
            for got, kind in diff_entries({name: old}, {name: ident} if ident else {}):
                if spec.interest(got):
                    changes.append((spec.path, got, kind))
        return changes

    def _hot_names(self, spec):
        if spec.literals is None:
            self.hot[spec.path] = [n for n in self.snapshots[spec.path] if spec.hot(n)]

    def _list(self, spec):
        listed_at = self.wall()
        ident = identity(spec.path) if spec.literals is None else None
        after = list_entries(spec)
        self.tree.listings[spec.path] = after
        self.snapshots[spec.path] = after
        self._hot_names(spec)
        self.dirs[spec.path] = (ident, listed_at)
        self.relists += 1
        return after

    def _scan_dir(self, spec):
        before = self.snapshots.get(spec.path, {})
        after = self._list(spec)
        changes = []
        for name, kind in diff_entries(before, after):
            child = spec.child(name)
            full = os.path.join(spec.path, name)
            if child is not None:
                if kind == "create" and os.path.isdir(full):
                    for added in self.tree.add(child):
                        # A new subdirectory's existing entries are changes.
                        listing = self._list(added)
                        for sub in listing:
                            if added.interest(sub):
                                changes.append((added.path, sub, "create"))
                elif kind == "delete":
                    for gone in self.tree.remove_under(full):
                        self.snapshots.pop(gone, None)
                        self.dirs.pop(gone, None)
                        self.hot.pop(gone, None)
            if spec.interest(name):
                changes.append((spec.path, name, kind))
        return changes

    def close(self):
        pass


# ---------------------------------------------------------------- inotify

IN_MODIFY = 0x00000002
IN_ATTRIB = 0x00000004
IN_CLOSE_WRITE = 0x00000008
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_Q_OVERFLOW = 0x00004000
IN_IGNORED = 0x00008000
IN_ONLYDIR = 0x01000000
IN_DONT_FOLLOW = 0x02000000
IN_ISDIR = 0x40000000

WATCH_MASK = (IN_MODIFY | IN_ATTRIB | IN_CLOSE_WRITE | IN_MOVED_FROM | IN_MOVED_TO
              | IN_CREATE | IN_DELETE | IN_DELETE_SELF | IN_MOVE_SELF
              | IN_ONLYDIR | IN_DONT_FOLLOW)

_EVENT = struct.Struct("iIII")


def load_libc():
    """libc with inotify, or None. Never starts a process."""
    try:
        import ctypes
    except ImportError:
        return None
    for name in (None, "libc.so.6"):
        try:
            libc = ctypes.CDLL(name, use_errno=True)
            libc.inotify_init1.argtypes = [ctypes.c_int]
            libc.inotify_init1.restype = ctypes.c_int
            libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
            libc.inotify_add_watch.restype = ctypes.c_int
            libc.inotify_rm_watch.argtypes = [ctypes.c_int, ctypes.c_int]
            libc.inotify_rm_watch.restype = ctypes.c_int
            return libc
        except (OSError, AttributeError):
            continue
    return None


class InotifyAdapter(object):
    name = "inotify"

    def __init__(self, roots, libc=None):
        import ctypes
        self._ctypes = ctypes
        self.libc = libc or load_libc()
        if self.libc is None:
            raise OSError(errno.ENOSYS, "inotify is unavailable")
        fd = self.libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
        if fd < 0:
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err))
        self.fd = fd
        self.tree = _Tree([])
        self.wd_path = {}
        self.path_wd = {}
        self.pending = []
        for spec in roots:
            self._add_spec(spec)

    def _add_spec(self, spec):
        for added in self.tree.add(spec):
            self._watch(added.path)

    def _watch(self, path):
        wd = self.libc.inotify_add_watch(self.fd, os.fsencode(path), WATCH_MASK)
        if wd < 0:
            err = self._ctypes.get_errno()
            if err in (errno.ENOENT, errno.ENOTDIR):
                return False
            if err == errno.ENOSPC:
                # max_user_watches exhausted: report it as an overflow so the
                # owner rescans and can switch adapters.
                self.pending.append((path, "", "overflow"))
                return False
            raise OSError(err, os.strerror(err), path)
        self.wd_path[wd] = path
        self.path_wd[path] = wd
        return True

    def fileno(self):
        return self.fd

    def timeout(self):
        return 0.0 if self.pending else None

    def read(self):
        changes, self.pending = self.pending, []
        while True:
            try:
                data = os.read(self.fd, 65536)
            except BlockingIOError:
                break
            except InterruptedError:
                continue
            if not data:
                break
            changes.extend(self._parse(data))
        return changes

    def _parse(self, data):
        changes = []
        offset = 0
        while offset + _EVENT.size <= len(data):
            wd, mask, _cookie, length = _EVENT.unpack_from(data, offset)
            offset += _EVENT.size
            raw = data[offset:offset + length].split(b"\0", 1)[0]
            offset += length
            name = os.fsdecode(raw)
            if mask & IN_Q_OVERFLOW:
                changes.append(("", "", "overflow"))
                continue
            path = self.wd_path.get(wd)
            if mask & IN_IGNORED:
                if path is not None:
                    self.wd_path.pop(wd, None)
                    if self.path_wd.get(path) == wd:
                        self.path_wd.pop(path, None)
                continue
            if path is None:
                continue
            if mask & (IN_DELETE_SELF | IN_MOVE_SELF) and not name:
                continue
            spec = self.tree.specs.get(path)
            if spec is None or not name:
                continue
            child = spec.child(name)
            full = os.path.join(path, name)
            if child is not None and mask & IN_ISDIR:
                if mask & (IN_CREATE | IN_MOVED_TO):
                    before = set(self.tree.specs)
                    self._add_spec(child)
                    for added_path in set(self.tree.specs) - before:
                        added = self.tree.specs[added_path]
                        for sub in list_entries(added):
                            if added.interest(sub):
                                changes.append((added_path, sub, "create"))
                elif mask & (IN_DELETE | IN_MOVED_FROM):
                    for gone in self.tree.remove_under(full):
                        wd_gone = self.path_wd.pop(gone, None)
                        if wd_gone is not None:
                            self.wd_path.pop(wd_gone, None)
            if not spec.interest(name):
                continue
            if mask & (IN_CREATE | IN_MOVED_TO):
                kind = "create"
            elif mask & (IN_DELETE | IN_MOVED_FROM):
                kind = "delete"
            elif mask & (IN_MODIFY | IN_CLOSE_WRITE):
                kind = "modify"
            elif mask & IN_ATTRIB:
                kind = "attrib"
            else:
                continue
            changes.append((path, name, kind))
        return changes

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass


# ---------------------------------------------------------------- kqueue

# Darwin <sys/fcntl.h>: #define O_EVTONLY 0x00008000. os.O_EVTONLY exists
# only from Python 3.10, so the literal stands in on 3.9.
O_EVTONLY_DARWIN = 0x8000


def _event_only_flag(platform=None):
    platform = platform or sys.platform
    if platform == "darwin":
        return getattr(os, "O_EVTONLY", O_EVTONLY_DARWIN)
    return os.O_RDONLY


def raise_nofile_limit(resource_module=None):
    """Raise the soft descriptor limit to the hard one; return the soft limit."""
    try:
        resource = resource_module
        if resource is None:
            import resource
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        target = hard
        if target == resource.RLIM_INFINITY or target > 10240:
            # macOS refuses RLIM_INFINITY for NOFILE; OPEN_MAX is 10240.
            target = 10240
        if target > soft:
            try:
                resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
                soft = target
            except (ValueError, OSError):
                pass
        return soft
    except Exception:
        return 256


class KqueueAdapter(object):
    name = "kqueue"
    RESERVE = 64

    def __init__(self, roots, kq_module=None, clock=time.monotonic, nofile=None,
                 platform=None):
        self.sel = kq_module or select
        if not hasattr(self.sel, "kqueue"):
            raise OSError(errno.ENOSYS, "kqueue is unavailable")
        self.kq = self.sel.kqueue()
        self.clock = clock
        self.open_flag = _event_only_flag(platform) | getattr(os, "O_CLOEXEC", 0)
        limit = nofile if nofile is not None else raise_nofile_limit()
        self.budget = max(0, limit - self.RESERVE)
        self.tree = _Tree([])
        self.snapshots = {}
        self.fd_target = {}     # fd -> ("dir", path) | ("file", dirpath, name)
        self.target_fd = {}
        self.unwatched = set()  # (dirpath, name) hot files beyond the budget
        self.hot_snap = {}
        self.interval = SCAN_MIN
        self.next_at = self.clock() + self.interval
        for spec in roots:
            self._add_spec(spec)

    def _register(self, path, target):
        if len(self.fd_target) >= self.budget:
            return False
        try:
            fd = os.open(path, self.open_flag)
        except OSError:
            return False
        sel = self.sel
        flags = sel.KQ_NOTE_DELETE | sel.KQ_NOTE_WRITE | sel.KQ_NOTE_EXTEND \
            | sel.KQ_NOTE_ATTRIB | sel.KQ_NOTE_RENAME
        event = sel.kevent(fd, filter=sel.KQ_FILTER_VNODE,
                           flags=sel.KQ_EV_ADD | sel.KQ_EV_CLEAR, fflags=flags)
        try:
            self.kq.control([event], 0, 0)
        except OSError:
            os.close(fd)
            return False
        self.fd_target[fd] = target
        self.target_fd[target] = fd
        return True

    def _unregister(self, target):
        fd = self.target_fd.pop(target, None)
        if fd is None:
            return
        self.fd_target.pop(fd, None)
        try:
            os.close(fd)
        except OSError:
            pass

    def _add_spec(self, spec):
        for added in self.tree.add(spec):
            self.snapshots[added.path] = list_entries(added)
            if not self._register(added.path, ("dir", added.path)):
                self.unwatched.add((added.path, None))
            for name in self.snapshots[added.path]:
                self._watch_hot(added, name)

    def _watch_hot(self, spec, name):
        if not spec.hot(name):
            return
        target = ("file", spec.path, name)
        if target in self.target_fd:
            return
        if not self._register(os.path.join(spec.path, name), target):
            self.unwatched.add((spec.path, name))
            self.hot_snap[(spec.path, name)] = identity(os.path.join(spec.path, name))

    def fileno(self):
        return self.kq.fileno()

    def timeout(self):
        if not self.unwatched:
            return None
        return max(0.0, self.next_at - self.clock())

    def _rescan_dir(self, spec):
        after = list_entries(spec)
        before = self.snapshots.get(spec.path, {})
        self.snapshots[spec.path] = after
        changes = []
        for name, kind in diff_entries(before, after):
            full = os.path.join(spec.path, name)
            child = spec.child(name)
            if child is not None:
                if kind == "create" and os.path.isdir(full):
                    before_specs = set(self.tree.specs)
                    self._add_spec(child)
                    for added_path in set(self.tree.specs) - before_specs:
                        added = self.tree.specs[added_path]
                        for sub in self.snapshots.get(added_path, {}):
                            if added.interest(sub):
                                changes.append((added_path, sub, "create"))
                elif kind == "delete":
                    for gone in self.tree.remove_under(full):
                        self.snapshots.pop(gone, None)
                        self._unregister(("dir", gone))
            if kind == "delete":
                self._unregister(("file", spec.path, name))
                self.unwatched.discard((spec.path, name))
                self.hot_snap.pop((spec.path, name), None)
            elif kind == "create":
                self._unregister(("file", spec.path, name))
                self.unwatched.discard((spec.path, name))
                self._watch_hot(spec, name)
            if spec.interest(name):
                changes.append((spec.path, name, kind))
        return changes

    def read(self):
        changes = []
        try:
            events = self.kq.control(None, 256, 0)
        except InterruptedError:
            events = []
        dirty = set()
        for event in events:
            target = self.fd_target.get(event.ident)
            if target is None:
                continue
            if target[0] == "dir":
                dirty.add(target[1])
                continue
            _kind, dirpath, name = target
            if event.fflags & (self.sel.KQ_NOTE_DELETE | self.sel.KQ_NOTE_RENAME):
                dirty.add(dirpath)
                continue
            kind = "modify" if event.fflags & (self.sel.KQ_NOTE_WRITE | self.sel.KQ_NOTE_EXTEND) else "attrib"
            snap = self.snapshots.get(dirpath)
            if snap is not None:
                ident = identity(os.path.join(dirpath, name))
                if ident is not None:
                    snap[name] = ident
            spec = self.tree.specs.get(dirpath)
            if spec is not None and spec.interest(name):
                changes.append((dirpath, name, kind))
        for path in sorted(dirty):
            spec = self.tree.specs.get(path)
            if spec is not None:
                changes.extend(self._rescan_dir(spec))
        if self.unwatched and self.clock() >= self.next_at:
            found = self._scan_unwatched()
            changes.extend(found)
            self.interval = SCAN_MIN if found else min(SCAN_MAX, self.interval * 2)
            self.next_at = self.clock() + self.interval
        return changes

    def _scan_unwatched(self):
        changes = []
        for dirpath, name in sorted(self.unwatched, key=lambda item: (item[0], item[1] or "")):
            spec = self.tree.specs.get(dirpath)
            if spec is None:
                continue
            if name is None:
                changes.extend(self._rescan_dir(spec))
                continue
            ident = identity(os.path.join(dirpath, name))
            old = self.hot_snap.get((dirpath, name))
            if ident != old:
                self.hot_snap[(dirpath, name)] = ident
                if ident is None:
                    continue
                snap = self.snapshots.get(dirpath)
                if snap is not None:
                    snap[name] = ident
                if spec.interest(name):
                    kind = "modify" if old is None or old[1] != ident[1] else "attrib"
                    changes.append((dirpath, name, kind))
        return changes

    def close(self):
        for fd in list(self.fd_target):
            try:
                os.close(fd)
            except OSError:
                pass
        self.fd_target.clear()
        self.target_fd.clear()
        try:
            self.kq.close()
        except OSError:
            pass


def open_adapter(roots, forced=None, log=None):
    """The most capable adapter available; (adapter, fallback_reasons)."""
    forced = forced if forced is not None else os.environ.get("FM_WATCHD_FS", "")
    reasons = []
    order = [forced] if forced in ("inotify", "kqueue", "scan") else ["inotify", "kqueue", "scan"]
    for name in order:
        try:
            if name == "inotify":
                return InotifyAdapter(roots), reasons
            if name == "kqueue":
                return KqueueAdapter(roots), reasons
            return ScanAdapter(roots), reasons
        except (OSError, ImportError, AttributeError) as exc:
            reasons.append("%s: %s" % (name, exc))
    return ScanAdapter(roots), reasons
