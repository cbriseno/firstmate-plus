#!/usr/bin/env bash
# tests/fm-watchd.test.sh - the resident watcher's stage-1 read-only shadow
# (bin/fm-watchd.py and its modules bin/fm_watchd_fs.py, fm_watchd_index.py,
# fm_watchd_sched.py, fm_watchd_shadow.py and fm_watchd_triggers.py).
#
# Covers:
# - the file-change adapter contract on all three paths: inotify and the
#   os.scandir scan run for real; kqueue runs against a stand-in for
#   select.kqueue that reproduces its vnode API, because Linux has no kqueue
#   (the physical Mac is not required by data/captain-shared.md);
# - inotify queue overflow obliging a rescan, and the watch-limit fallback to
#   the scan;
# - atomic mktemp + mv replacement and >> appends;
# - deadline seeding from marker mtimes;
# - a coverage counterexample for every producer of the trigger map, and that
#   a producer's own marker never triggers it again;
# - the real Bash watcher writing a needs-decision signal row with zero
#   coverage failures, and exactly one once the input is removed from the map;
# - a byte-for-byte and mtime read-only check of the home after a shadow run;
# - Python 3.9 syntax and a blacklist of 3.10+ standard-library APIs. This one
#   reads source on purpose (review M2): no Python 3.9 is installed here.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watchd)
FM_ROOT_OVERRIDE="$TMP_ROOT/inert-root"
export FM_ROOT_OVERRIDE
mkdir -p "$FM_ROOT_OVERRIDE"
WATCHD="$ROOT/bin/fm-watchd.py"

# Python unit groups share one preamble; each group is one test function.
watchd_py() {  # <group> <scratch-dir>
  python3 -B - "$ROOT/bin" "$2" "$1" <<'PY'
import ast
import copy
import ctypes
import errno
import importlib.util
import io
import json
import os
import select
import stat
import sys
import time

BIN, ROOT, GROUP = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, BIN)
import fm_watchd_fs as fs
import fm_watchd_index as idx
import fm_watchd_sched as sched
import fm_watchd_shadow as shadow
import fm_watchd_triggers as T


def write(path, text, mode="w"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode) as stream:
        stream.write(text)


class FakeKevent(object):
    def __init__(self, ident, filter=0, flags=0, fflags=0):
        self.ident, self.filter, self.flags, self.fflags = ident, filter, flags, fflags


class FakeKqueue(object):
    """select.kqueue stand-in: EVFILT_VNODE watches follow the open inode."""

    def __init__(self, module):
        self.module = module
        self.watch = {}
        self.read_fd, self.write_fd = os.pipe()

    def fileno(self):
        return self.read_fd

    def _ident(self, fd):
        # A real vnode watch reports every change; mtimes alone would miss two
        # changes inside one coarse kernel timestamp tick, so a directory's
        # entries (names and inodes) are part of its identity.
        info = os.fstat(fd)
        listing = ()
        if stat.S_ISDIR(info.st_mode):
            with os.scandir(fd) as entries:
                listing = tuple(sorted((e.name, e.inode()) for e in entries))
        return (info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns, listing)

    def control(self, changes, max_events, timeout=None):
        m = self.module
        if changes:
            for event in changes:
                assert event.filter == m.KQ_FILTER_VNODE and event.flags & m.KQ_EV_ADD
                self.watch[event.ident] = [self._ident(event.ident), event.fflags]
            return []
        out = []
        for fd, entry in list(self.watch.items()):
            try:
                now = self._ident(fd)
            except OSError:
                continue
            old, wanted = entry
            if now == old:
                continue
            entry[0] = now
            flags = 0
            if now[0] == 0:
                flags |= m.KQ_NOTE_DELETE
            elif now[1] != old[1]:
                flags |= m.KQ_NOTE_EXTEND | m.KQ_NOTE_WRITE
            elif now[2] != old[2]:
                flags |= m.KQ_NOTE_WRITE
            else:
                flags |= m.KQ_NOTE_ATTRIB
            if flags & wanted:
                out.append(FakeKevent(fd, m.KQ_FILTER_VNODE, 0, flags & wanted))
        return out[:max_events]

    def close(self):
        for fd in (self.read_fd, self.write_fd):
            os.close(fd)


class FakeSelect(object):
    KQ_FILTER_VNODE = -4
    KQ_EV_ADD = 0x1
    KQ_EV_CLEAR = 0x20
    KQ_NOTE_DELETE = 0x1
    KQ_NOTE_WRITE = 0x2
    KQ_NOTE_EXTEND = 0x4
    KQ_NOTE_ATTRIB = 0x8
    KQ_NOTE_RENAME = 0x20
    kevent = FakeKevent

    def kqueue(self):
        return FakeKqueue(self)


class Clock(object):
    def __init__(self, start=None):
        self.now = time.time() if start is None else start

    def __call__(self):
        return self.now


def plan(base):
    sub = fs.DirSpec(os.path.join(base, "sub"), lambda n: n.endswith(".result"))
    return [fs.DirSpec(base, lambda n: n.endswith(".status") or n == ".wake-queue",
                       hot=lambda n: n.endswith(".status") or n == ".wake-queue",
                       child=lambda n: sub if n == "sub" else None)]


def effective(adapter, index, drive):
    found = set()
    for dirpath, name, kind in drive(adapter):
        assert kind != "overflow", (adapter.name, dirpath, name)
        rel = os.path.relpath(os.path.join(dirpath, name), adapter.base)
        eff = index.update(os.path.join(dirpath, name), kind)
        if eff is not None:
            found.add((rel, eff))
    return found


def contract(adapter_factory, drive, label):
    base = os.path.join(ROOT, label)
    os.makedirs(base)
    write(os.path.join(base, ".wake-queue"), "")
    adapter = adapter_factory(plan(base))
    adapter.base = base
    index = idx.Index()
    for spec in adapter.tree.specs.values():
        for name in fs.list_entries(spec):
            index.seed(os.path.join(spec.path, name))

    def step(action, expected):
        action()
        got = effective(adapter, index, drive)
        assert got == expected, "%s: %s: expected %s, got %s" % (
            label, action.__doc__, sorted(expected), sorted(got))

    def create():
        "create x.status"
        write(os.path.join(base, "x.status"), "working: one\n")

    def append():
        "append to x.status"
        time.sleep(0.01)
        write(os.path.join(base, "x.status"), "needs-decision: two\n", "a")

    def replace():
        "mktemp + mv onto y.status"
        tmp = os.path.join(base, ".y.status.tmp123")
        write(tmp, "done: three\n")
        os.replace(tmp, os.path.join(base, "y.status"))

    def touch():
        "touch x.status"
        info = os.stat(os.path.join(base, "x.status"))
        os.utime(os.path.join(base, "x.status"), ns=(info.st_atime_ns, info.st_mtime_ns + 10**9))

    def ignored():
        "an undeclared name"
        write(os.path.join(base, "other.txt"), "noise\n")

    def subdir():
        "mkdir sub with a result"
        os.makedirs(os.path.join(base, "sub"))
        write(os.path.join(base, "sub", "a.1.result"), "r\n")

    def subfile():
        "a second result in sub"
        write(os.path.join(base, "sub", "a.2.result"), "r\n")

    def queue_ack():
        "queue rewritten through mv"
        tmp = os.path.join(base, ".wake-queue.tmp9")
        write(tmp, "1\t1\tcheck\tk\tp\n")
        os.replace(tmp, os.path.join(base, ".wake-queue"))

    def delete():
        "delete x.status"
        os.unlink(os.path.join(base, "x.status"))

    step(create, {("x.status", "create")})
    step(append, {("x.status", "modify")})
    step(replace, {("y.status", "create")})
    step(touch, {("x.status", "attrib")})
    step(ignored, set())
    step(subdir, {("sub/a.1.result", "create")})
    step(subfile, {("sub/a.2.result", "create")})
    step(queue_ack, {(".wake-queue", "create")})
    step(delete, {("x.status", "delete")})
    adapter.close()
    print("ok %s adapter contract" % label)


def group_adapters():
    contract(lambda roots: fs.InotifyAdapter(roots), lambda a: a.read(), "inotify")
    contract(lambda roots: fs.ScanAdapter(roots), lambda a: a.cycle(), "scan")
    contract(lambda roots: fs.KqueueAdapter(roots, kq_module=FakeSelect(), nofile=4096,
                                            platform="darwin"),
             lambda a: a.read(), "kqueue")
    # Beyond the descriptor budget the hot files fall back to the timed scan.
    clock = Clock(0.0)
    base = os.path.join(ROOT, "kq-budget")
    write(os.path.join(base, "x.status"), "a\n")
    adapter = fs.KqueueAdapter(plan(base), kq_module=FakeSelect(), clock=clock,
                               nofile=fs.KqueueAdapter.RESERVE + 1)
    assert (base, "x.status") in adapter.unwatched, adapter.unwatched
    assert adapter.timeout() is not None
    write(os.path.join(base, "x.status"), "b\n", "a")
    assert adapter.read() == [], "the timed scan must wait for its interval"
    clock.now += fs.SCAN_MIN
    assert adapter.read() == [(base, "x.status", "modify")]
    adapter.close()
    print("ok kqueue descriptor budget falls back to the timed scan")
    # The scan backs off from 1 s to 8 s while nothing changes.
    clock = Clock(0.0)
    scan = fs.ScanAdapter(plan(base), clock=clock)
    intervals = []
    for _ in range(5):
        clock.now = scan.next_at
        scan.read()
        intervals.append(scan.interval)
    assert intervals == [2.0, 4.0, 8.0, 8.0, 8.0], intervals
    write(os.path.join(base, "x.status"), "c\n", "a")
    clock.now = scan.next_at
    assert scan.read() and scan.interval == fs.SCAN_MIN
    print("ok scan backs off and resets on change")
    # The incremental cycle sees a hot append at once; an in-place append to
    # a file that is not hot, in a directory that did not move, waits for the
    # rolling full relist, which reaches it within SCAN_FULL.
    base = os.path.join(ROOT, "scan-roll")
    write(os.path.join(base, "x.status"), "a\n")
    write(os.path.join(base, "sub", "a.1.result"), "r\n")
    old_mtime = time.time() - 60
    for d in (base, os.path.join(base, "sub")):
        os.utime(d, (old_mtime, old_mtime))
    clock = Clock(0.0)
    scan = fs.ScanAdapter(plan(base), clock=clock)
    write(os.path.join(base, "x.status"), "b\n", "a")
    write(os.path.join(base, "sub", "a.1.result"), "s\n", "a")
    for d in (base, os.path.join(base, "sub")):
        os.utime(d, (old_mtime, old_mtime))
    seen, cycles = {}, 0
    while ("sub", "a.1.result") not in seen:
        assert clock.now <= fs.SCAN_FULL + fs.SCAN_MAX, "the rolling relist never came: %s" % seen
        clock.now = scan.next_at
        for dirpath, name, kind in scan.read():
            key = (os.path.relpath(dirpath, base), name)
            assert key not in seen, "reported twice: %s" % (key,)
            seen[key] = (kind, clock.now, cycles)
        cycles += 1
    assert seen[(".", "x.status")] == ("modify", seen[(".", "x.status")][1], 0), seen
    assert seen[("sub", "a.1.result")][0] == "modify", seen
    # At rest an unmoved directory is relisted once per rolling pass.
    relists, start, cycles = scan.relists, clock.now, 0
    while clock.now < start + fs.SCAN_FULL:
        clock.now = scan.next_at
        assert scan.read() == []
        cycles += 1
    dirs = len(scan.tree.specs)
    assert cycles > 2 * dirs and scan.relists - relists <= 2 * dirs, (
        "unmoved directories relisted %d times in %d cycles" % (scan.relists - relists, cycles))
    print("ok scan: hot append at once, other in-place writes by the rolling relist")
    # Forced adapter selection and the O_EVTONLY literal.
    adapter, reasons = fs.open_adapter(plan(base), forced="scan")
    assert adapter.name == "scan" and reasons == []
    assert fs._event_only_flag("darwin") == getattr(os, "O_EVTONLY", 0x8000)
    assert fs._event_only_flag("linux") == os.O_RDONLY
    print("ok forced scan and O_EVTONLY")


def group_overflow():
    base = os.path.join(ROOT, "overflow")
    os.makedirs(base)
    adapter = fs.InotifyAdapter([fs.DirSpec(base, lambda n: n.endswith(".status"))])
    with open("/proc/sys/fs/inotify/max_queued_events") as stream:
        limit = int(stream.read())
    for n in range(limit // 2 + 64):
        os.close(os.open(os.path.join(base, "f%d.status" % n), os.O_CREAT | os.O_WRONLY, 0o600))
    changes = adapter.read()
    assert ("", "", "overflow") in changes, "no overflow after %d events" % limit
    adapter.close()
    print("ok inotify queue overflow is reported")
    # The shadow answers an overflow by triggering every producer.
    home = make_home("overflow-home")
    engine = shadow.Shadow(roots(home), log=None)
    engine.handle("", "", "overflow")
    fired = [name for name, s in engine.st.items() if s.hour.triggers]
    assert sorted(fired) == sorted(engine.map.by_name), fired
    assert engine.globals["overflow"] == 1
    print("ok overflow triggers every producer")
    # An exhausted watch limit (ENOSPC) switches the daemon to the scan.
    libc = fs.load_libc()

    class LimitedLibc(object):
        def __getattr__(self, name):
            return getattr(libc, name)

        def inotify_add_watch(self, fd, path, mask):
            if path.endswith(b"/sub"):
                ctypes.set_errno(errno.ENOSPC)
                return -1
            return libc.inotify_add_watch(fd, path, mask)

    os.makedirs(os.path.join(home, "state", "procevent-inbox"))
    specs = [fs.DirSpec(os.path.join(home, "state"), lambda n: True,
                        child=lambda n: fs.DirSpec(os.path.join(home, "state", "sub"),
                                                   lambda n: True) if n == "sub" else None)]
    os.makedirs(os.path.join(home, "state", "sub"))
    limited = fs.InotifyAdapter(specs, libc=LimitedLibc())
    assert limited.timeout() == 0.0
    spec = importlib.util.spec_from_file_location("fm_watchd_main", os.path.join(BIN, "fm-watchd.py"))
    main = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(main)
    records = []

    class Log(object):
        def write(self, record):
            records.append(record)

    engine = shadow.Shadow(roots(home), log=Log(), adapter_name="inotify")
    after = main.pump(limited, engine, specs)
    assert after.name == "scan" and engine.adapter_name == "scan", after.name
    assert any(r["e"] == "adapter-fallback" for r in records), records
    assert any(r["e"] == "overflow" for r in records), records
    print("ok watch-limit exhaustion falls back to the scan")


def make_home(name):
    home = os.path.join(ROOT, name)
    for sub in ("state", "config", "data", "lavish"):
        os.makedirs(os.path.join(home, sub), exist_ok=True)
    return home


def roots(home):
    return {"state": os.path.join(home, "state"), "config": os.path.join(home, "config"),
            "data": os.path.join(home, "data"), "home": home,
            "lavish": os.path.join(home, "lavish")}


def group_deadlines():
    clock = Clock(1000000.0)
    base = os.path.join(ROOT, "deadlines")
    os.makedirs(base)
    marker = os.path.join(base, ".last-check")
    write(marker, "")
    os.utime(marker, (clock.now - 100, clock.now - 100))
    s = sched.Scheduler(clock=clock)
    d = sched.Deadline("checks", marker, 300, "sweep")
    assert s.seed(d) == clock.now + 200, "a deadline is seeded from its marker mtime"
    missing = sched.Deadline("x", os.path.join(base, "absent"), 60, "m")
    assert s.seed(missing) == clock.now, "a missing marker is due at once"
    fixed = sched.Deadline("y", None, 15, "poll")
    assert s.seed(fixed) == clock.now + 15
    clock.now += 200
    os.utime(marker, (clock.now - 10, clock.now - 10))
    fired = [x.label for x in s.expired()]
    assert "sweep" not in fired, "a marker that moved reschedules instead of firing"
    assert s.due_at[("checks", "sweep")] == clock.now + 290
    clock.now += 290
    fired = [x.label for x in s.expired()]
    assert "sweep" in fired and s.due_at[("checks", "sweep")] == clock.now + 300
    print("ok deadlines seed from marker mtimes and follow a moved marker")
    # The shadow seeds every declared marker deadline from the home.
    home = make_home("deadline-home")
    st = os.path.join(home, "state")
    now = time.time()
    write(os.path.join(st, ".events-scanned"), "")
    os.utime(os.path.join(st, ".events-scanned"), (now - 10, now - 10))
    engine = shadow.Shadow(roots(home), log=None)
    due = engine.sched.due_at[("events", "scan")]
    assert abs(due - (now - 10 + 60)) < 1, due
    assert engine.sched.due_at[("inactive", "scan")] <= time.time() + 1, "absent marker: due now"
    print("ok shadow seeds marker deadlines from the home")


# A concrete row each producer writes; a producer added to the map without a
# sample here fails the counterexample group.
SAMPLES = {
    "signals": ("signal", "t1.status"),
    "pause-wakes": ("check", "ready-work:primary:pause:t1"),
    "relay-results": ("check", "t1.relay-result"),
    "budget-alarms": ("check", "budget:cpu"),
    "heartbeat": ("heartbeat", "heartbeat"),
    "test-run-stall": ("check", "test-run-stall:run1"),
    "owned-wait-pages": ("check", "firstmate-fault:resume:wait1"),
    "procevent-surface": ("check", "procevent:src1:4"),
    "info-summary": ("check", "informational-summary"),
    "worker-completion": ("check", "worker-idle:t1"),
    "ready": ("check", "ready-work:t1"),
    "inactive": ("check", "cleanup-disposition:t1"),
    "checks": ("check", "merged-t1"),
    "secondmates": ("check", "secondmate-mate1"),
    "primary": ("check", "primary-work:continue:t1"),
    "events": ("check", "procevent:lavish-watch:board1"),
    "obligations": ("check", "obligation:t1"),
    "dependencies": ("check", "dependency-delivery:t1"),
    "panes": ("check", "native-transition:t1"),
    "maintenance": ("check", "disk-low"),
    "codex-turn-backstop": ("check", "worker-turn-failure:t1"),
}
STEP = 45.0


def concrete(pattern):
    return pattern.replace("*", "x1")


def mechanism(p):
    """The single thing that explains p's run in the scenario."""
    fixed = [d for d in p.deadlines if d[0] is None]
    if fixed:
        return "deadlines", fixed
    if p.inputs:
        return "inputs", [p.inputs[0]]
    return "deadlines", [p.deadlines[0]]


def without(plist, name, field, items):
    out = []
    for p in plist:
        if p.name == name:
            p = copy.copy(p)
            setattr(p, field, [x for x in getattr(p, field) if x not in items])
            if field == "inputs":
                # A level pattern is the same input seen while it persists.
                p.level = [x for x in p.level if x not in [i[2] for i in items]]
        out.append(p)
    return out


def scenario(p, plist, label):
    """Two Bash runs of p; only the chosen mechanism happens in between."""
    home = make_home(label)
    st = os.path.join(home, "state")
    r = roots(home)
    clock = Clock()
    base = clock.now
    future = base + 10**6
    full_map = T.Map(T.producers({}))
    # Every declared marker exists and lies in the future: nothing else is due.
    for q in full_map.producers:
        for marker, _seconds, _label in q.deadlines:
            if marker and _seconds not in ("scan-due",) and not isinstance(_seconds, tuple):
                path = os.path.join(st, marker)
                write(path, "")
                os.utime(path, (future, future))
    write(os.path.join(st, ".last-watcher-beat"), "1:1\n")
    write(os.path.join(st, ".wake-queue"), "")
    records = []

    class Log(object):
        def write(self, record):
            records.append(record)

    engine = shadow.Shadow(r, plist=plist, env={}, log=Log(), clock=clock, tolerance=0.0)
    specs = T.dir_specs(r, T.Map(T.producers({})).input_patterns(), fs.DirSpec)
    adapter = fs.ScanAdapter(specs)
    for spec in adapter.tree.specs.values():
        for name in fs.list_entries(spec):
            engine.index.seed(os.path.join(spec.path, name))

    def settle():
        for change in adapter.scan_all():
            engine.handle(*change)
        engine.tick()

    seq = [0]

    def run(row):
        kind = p.launch[0]
        if kind == "stage":
            os.symlink("fixture", os.path.join(st, ".watch-stage-%s.lock" % p.launch[1]))
        elif kind == "round":
            os.utime(os.path.join(st, ".last-watcher-beat"), (clock.now, clock.now))
        else:
            path = os.path.join(st, p.launch[1])
            write(path, "", "a")
            os.utime(path, (clock.now, clock.now))
        settle()
        if row is not None:
            seq[0] += 1
            write(os.path.join(st, ".wake-queue"),
                  "%d\t%d\t%s\t%s\tpayload\n" % (clock.now, seq[0], row[0], row[1]), "a")
            settle()
        if kind == "stage":
            os.unlink(os.path.join(st, ".watch-stage-%s.lock" % p.launch[1]))
        elif kind == "round":
            write(os.path.join(st, ".last-watcher-beat"), "1:%d\n" % (seq[0] + 10 + int(clock.now)))
        settle()

    clock.now += STEP
    run(None)
    clock.now += STEP
    field, items = mechanism(full_map.by_name[p.name])
    if field == "inputs":
        _cls, iroot, pattern = items[0]
        write(os.path.join(r[iroot], concrete(pattern)), "change\n", "a")
    else:
        for marker, seconds, dlabel in items:
            if marker is None:
                continue  # the clock alone makes a fixed period due
            d = [x for x in engine.st[p.name].deadlines if x.label == dlabel]
            period = d[0].period() if d else 300
            path = os.path.join(st, marker)
            write(path, "", "a")
            os.utime(path, (clock.now - period - 1, clock.now - period - 1))
    settle()
    clock.now += STEP
    skipped = engine.st[p.name].hour.would_skip
    run(SAMPLES.get(p.name))
    adapter.close()
    failures = [x for x in records if x["e"] == "coverage-failure"]
    unmapped = [x for x in records if x["e"] == "unmapped"]
    return failures, unmapped, engine.st[p.name].hour.would_skip - skipped


def group_counterexamples():
    plist = T.producers({})
    names = [p.name for p in plist]
    assert len(names) == len(set(names)), "producer names are unique"
    m = T.Map(plist)
    for label in ("resume", "governor", "remote-test"):
        writers = m.writers("check", f"firstmate-fault:{label}:wait1")
        assert [p.name for p in writers] == ["owned-wait-pages"], writers
    for p in plist:
        if p.rows:
            assert p.name in SAMPLES, "no sample row for producer %s" % p.name
            m = T.Map(plist)
            kind, key = SAMPLES[p.name]
            assert p in m.writers(kind, key), (p.name, kind, key)
        field, items = mechanism(p)
        failures, unmapped, skip = scenario(p, plist, "cx-full-" + p.name)
        assert not failures and not unmapped and skip == 0, (p.name, failures, unmapped, skip)
        reduced = without(plist, p.name, field, items)
        failures, unmapped, skip = scenario(p, reduced, "cx-less-" + p.name)
        if p.rows:
            assert len(failures) == 1 and not unmapped, (
                "%s without %s: expected one coverage failure, got %s" % (p.name, items, failures))
            assert failures[0]["producers"] == [p.name], failures
        else:
            assert skip == 1, "%s without %s: expected one projected skip, got %s" % (
                p.name, items, skip)
        print("ok counterexample %s: %s %s" % (p.name, field, [i[2] if field == "inputs" else i[2] for i in items]))


def group_own_markers():
    plist = T.producers({})
    m = T.Map(plist)
    home = make_home("own")
    engine = shadow.Shadow(roots(home), log=None)
    for p in plist:
        for own in p.own:
            rel = concrete(own)
            assert p not in m.triggered("state", rel), (p.name, rel)
            before = engine.st[p.name].hour.triggers
            write(os.path.join(home, "state", rel), "stamp\n", "a")
            engine.handle(os.path.join(home, "state"), rel, "modify")
            assert engine.st[p.name].hour.triggers == before, (
                "%s's own marker %s triggered it" % (p.name, rel))
    print("ok no producer is triggered by its own markers")
    # Every own marker that seeds a deadline is declared, so the producer
    # reschedules from it instead of firing.
    for p in plist:
        for marker, _seconds, _label in p.deadlines:
            if marker and not isinstance(_seconds, tuple):
                assert any(T.match(o, marker) for o in p.own), (p.name, marker)
    print("ok deadline markers are own markers")


def level_case(plist, label):
    """A pause wake a round defers (its task lock is held) and the next writes."""
    home = make_home(label)
    st = os.path.join(home, "state")
    r = roots(home)
    clock = Clock()
    write(os.path.join(st, ".last-watcher-beat"), "1:1\n")
    write(os.path.join(st, ".wake-queue"), "")
    records = []

    class Log(object):
        def write(self, record):
            records.append(record)

    engine = shadow.Shadow(r, plist=plist, env={}, log=Log(), clock=clock, tolerance=0.0)
    adapter = fs.ScanAdapter(T.dir_specs(r, T.Map(T.producers({})).input_patterns(), fs.DirSpec))
    for spec in adapter.tree.specs.values():
        for name in fs.list_entries(spec):
            engine.index.seed(os.path.join(spec.path, name))

    def settle():
        for change in adapter.scan_all():
            engine.handle(*change)

    beat = [1]

    def round_(body=None):
        os.utime(os.path.join(st, ".last-watcher-beat"), (clock.now, clock.now))
        settle()
        if body:
            body()
            settle()
        beat[0] += 1
        write(os.path.join(st, ".last-watcher-beat"), "1:%d\n" % beat[0])
        settle()

    wake = os.path.join(st, ".watch-pause-wake-t1")

    def publish():
        write(os.path.join(st, ".wake-queue"),
              "%d\t1\tcheck\tready-work:primary:pause:t1\tpayload\n" % clock.now, "a")
        settle()
        os.unlink(wake)

    clock.now += STEP
    round_()
    clock.now += STEP
    write(wake, "fault\nreason\n")
    settle()
    clock.now += 0.5
    round_()  # the task's pause lock is still held: the wake waits
    clock.now += STEP
    round_(publish)
    adapter.close()
    return [x for x in records if x["e"] in ("coverage-failure", "unmapped")]


def group_level():
    plist = T.producers({})
    got = level_case(plist, "level-full")
    assert got == [], got
    print("ok a deferred pause wake still covers the round that writes it")
    reduced = []
    for p in plist:
        if p.name == "pause-wakes":
            p = copy.copy(p)
            p.level = []
        reduced.append(p)
    got = level_case(reduced, "level-none")
    assert len(got) == 1 and got[0]["e"] == "coverage-failure", got
    print("ok without the level input the deferred wake is a coverage failure")


def group_watchers():
    proc = os.path.join(ROOT, "proc")
    rows = {"100": ("/usr/bin/bash", "/h1/bin/fm-watch.sh", "1"),
            "101": ("/usr/bin/bash", "/h1/bin/fm-watch.sh", "100"),  # its subshell
            "102": ("/usr/bin/bash", "/h1/bin/fm-watch.sh", "101"),
            "200": ("/bin/bash", "/h2/bin/fm-watch.sh", "1"),
            "300": ("/usr/bin/bash", "/h1/bin/fm-other.sh", "1")}
    for pid, (shell, script, ppid) in rows.items():
        write(os.path.join(proc, pid, "cmdline"), "%s\0%s\0" % (shell, script))
        write(os.path.join(proc, pid, "stat"), "%s (fm watch) (x) S %s 1 1\n" % (pid, ppid))
    write(os.path.join(proc, "self", "cmdline"), "")
    assert shadow.count_watchers(proc) == 2, shadow.count_watchers(proc)
    print("ok two watchers with subshells count as two homes")


def group_report():
    def final(adapter="inotify", **producers):
        return {"e": "final", "seconds": 60.0, "cpu_seconds": 0.1, "adapter": adapter,
                "producers": dict((name, dict(fields, disposition="event"))
                                  for name, fields in producers.items())}

    busy = {"launches": 4, "fires": 9, "triggers": 9, "rows": 1, "failures": 0}
    quiet = {"launches": 4, "fires": 1, "triggers": 1, "rows": 1, "failures": 0}
    idle = {"launches": 0, "fires": 0, "triggers": 0, "rows": 0, "failures": 0}
    data = shadow.report([final(a=busy, b=quiet)])
    assert data["verdict"] == "PASS", data
    assert data["producers"]["a"]["verdict"] == "no-saving", data["producers"]
    print("ok a producer without projected saving does not fail coverage")
    data = shadow.report([final(a=quiet, b=idle)])
    assert data["verdict"] == "INCOMPLETE" and data["unmeasured"] == ["b"], data
    assert "extend the window" in shadow.format_report(data)
    print("ok an unmeasured class leaves the window incomplete")
    failed = dict(quiet, failures=1)
    data = shadow.report([final(a=failed), {"e": "coverage-failure", "producers": ["a"]}])
    assert data["verdict"] == "NOT PASSED", data
    data = shadow.report([final(a=quiet), {"e": "unmapped", "kind": "check", "key": "x"}])
    assert data["verdict"] == "NOT PASSED", data
    data = shadow.report([final(adapter="scan", a=quiet)])
    assert data["verdict"] == "NOT PASSED" and data["coarse_attribution"], data
    print("ok failures, unmapped rows and coarse attribution do not pass")


BLACKLIST_ATTRS = {
    "bit_count": "int.bit_count (3.10)", "pairwise": "itertools.pairwise (3.10)",
    "O_EVTONLY": "os.O_EVTONLY (3.10)", "TaskGroup": "asyncio.TaskGroup (3.11)",
    "chdir": "contextlib.chdir (3.11)", "UTC": "datetime.UTC (3.11)",
    "aiter": "aiter (3.10)", "anext": "anext (3.10)", "EncodingWarning": "3.10",
    "ExceptionGroup": "3.11", "batched": "itertools.batched (3.12)",
}
BLACKLIST_MODULES = {"tomllib": "3.11", "subprocess": "starts processes",
                     "ctypes.util": "find_library starts processes"}


def group_py39():
    files = [os.path.join(BIN, f) for f in sorted(os.listdir(BIN))
             if f == "fm-watchd.py" or (f.startswith("fm_watchd_") and f.endswith(".py"))]
    assert len(files) == 6, files
    for path in files:
        with open(path, encoding="utf-8") as stream:
            source = stream.read()
        tree = ast.parse(source, path, feature_version=(3, 9))
        for node in ast.walk(tree):
            if isinstance(node, ast.Attribute) and node.attr in BLACKLIST_ATTRS:
                raise AssertionError("%s:%d uses %s" % (path, node.lineno, BLACKLIST_ATTRS[node.attr]))
            if isinstance(node, ast.Name) and node.id in BLACKLIST_ATTRS:
                raise AssertionError("%s:%d uses %s" % (path, node.lineno, BLACKLIST_ATTRS[node.id]))
            if isinstance(node, (ast.Import, ast.ImportFrom)):
                names = [a.name for a in node.names]
                if isinstance(node, ast.ImportFrom) and node.module:
                    names = [node.module] + ["%s.%s" % (node.module, n) for n in names]
                for name in names:
                    if name in BLACKLIST_MODULES:
                        raise AssertionError("%s:%d imports %s (%s)" % (
                            path, node.lineno, name, BLACKLIST_MODULES[name]))
            if isinstance(node, ast.Call):
                func = node.func
                fname = func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", "")
                words = [k.arg for k in node.keywords]
                if fname == "zip" and "strict" in words:
                    raise AssertionError("%s:%d zip(strict=) is 3.10" % (path, node.lineno))
                if fname == "dataclass" and ("slots" in words or "kw_only" in words):
                    raise AssertionError("%s:%d dataclass(slots/kw_only) is 3.10" % (path, node.lineno))
                if fname.startswith("bisect") or fname.startswith("insort"):
                    if "key" in words:
                        raise AssertionError("%s:%d bisect key= is 3.10" % (path, node.lineno))
            if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
                for side in (node.left, node.right):
                    if isinstance(side, ast.Name) and side.id in ("int", "str", "float", "bytes",
                                                                    "list", "dict", "None"):
                        raise AssertionError("%s:%d PEP 604 union is 3.10" % (path, node.lineno))
    print("ok %d modules parse as Python 3.9 and avoid 3.10+ APIs" % len(files))


GROUPS = {"adapters": group_adapters, "overflow": group_overflow,
          "deadlines": group_deadlines, "counterexamples": group_counterexamples,
          "own": group_own_markers, "py39": group_py39, "level": group_level,
          "watchers": group_watchers, "report": group_report}
GROUPS[GROUP]()
PY
}

run_group() {  # <group> <description>
  local dir out
  dir="$TMP_ROOT/$1"
  mkdir -p "$dir"
  if out=$(watchd_py "$1" "$dir" 2>&1); then
    printf '%s\n' "$out" | sed 's/^/  /'
    pass "$2"
  else
    fail "$2: $out"
  fi
}

test_adapters() { run_group adapters "the three file-change adapters keep one contract"; }
test_overflow() { run_group overflow "an event overflow obliges a rescan and a watch limit falls back to the scan"; }
test_deadlines() { run_group deadlines "deadlines are seeded from marker mtimes"; }
test_counterexamples() { run_group counterexamples "every producer has a coverage counterexample"; }
test_level_inputs() { run_group level "a deferred level input still covers the round that consumes it"; }
test_watcher_count() { run_group watchers "the shadow counts one watcher per home, not its subshells"; }
test_report_verdict() { run_group report "the report passes on coverage alone and marks unmeasured classes"; }
test_own_markers() { run_group own "a producer's own marker never triggers it"; }
test_py39() { run_group py39 "the resident's modules stay within Python 3.9"; }

# snapshot <dir>: every entry's type, mode, mtime and content (or link target).
snapshot() {  # <dir>
  python3 -B - "$1" <<'PY'
import hashlib, os, stat, sys
root = sys.argv[1]
for base, dirs, files in sorted(os.walk(root)):
    dirs.sort()
    for name in sorted(dirs + files):
        path = os.path.join(base, name)
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            body = "link:" + os.readlink(path)
        elif stat.S_ISREG(info.st_mode):
            with open(path, "rb") as stream:
                body = hashlib.sha256(stream.read()).hexdigest()
        else:
            body = "dir"
        print("%s %o %d %s" % (os.path.relpath(path, root), info.st_mode, info.st_mtime_ns, body))
PY
}

test_shadow_is_read_only() {
  local dir home before after log
  dir="$TMP_ROOT/read-only"; home="$dir/home"
  mkdir -p "$home/state/procevent-inbox" "$home/state/t1.jobs" "$home/config" "$home/data/t1" \
    "$home/.lavish" "$dir/diag" "$dir/lavish"
  printf 'needs-decision [key=k]: pick\n' > "$home/state/t1.status"
  printf '1\t1\tsignal\tt1.status\tp\n' > "$home/state/.wake-queue"
  printf '1:1\n' > "$home/state/.last-watcher-beat"
  ln -s fixture "$home/state/.watch-stage-ready.lock"
  printf 'x\n' > "$home/state/procevent-inbox/s.1.result"
  printf 'brief\n' > "$home/data/t1/brief.md"
  printf 'shadow\n' > "$home/config/watchd"
  before=$(snapshot "$home")
  env FM_DIAGNOSTICS_HOME="$dir/diag" LAVISH_AXI_STATE_DIR="$dir/lavish" \
    python3 "$WATCHD" shadow --home "$home" --until "$(( $(date +%s) + 2 ))" --nice 0 ||
    fail "the shadow run failed"
  after=$(snapshot "$home")
  [ "$before" = "$after" ] || fail "the shadow changed the home: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
  log=$(env FM_DIAGNOSTICS_HOME="$dir/diag" python3 "$WATCHD" log-path --home "$home")
  case "$log" in "$dir/diag/firstmate/watchd-shadow."*.jsonl) ;; *) fail "unexpected log path $log" ;; esac
  grep -q '"e":"final"' "$log" || fail "the shadow wrote no final summary: $(cat "$log")"
  grep -q '"e":"stop".*"why":"until"' "$log" || fail "the shadow did not stop at --until"
  pass "a shadow run leaves the home byte-for-byte and mtime identical"
}

test_mode_switch() {
  local dir out err
  dir="$TMP_ROOT/mode"; mkdir -p "$dir/home/config"
  out=$(python3 "$WATCHD" mode --home "$dir/home") || fail "mode failed"
  [ "$out" = off ] || fail "a missing config/watchd must be off, got $out"
  printf 'producers\n' > "$dir/home/config/watchd"
  out=$(python3 "$WATCHD" mode --home "$dir/home")
  [ "$out" = producers ] || fail "config/watchd producers was read as $out"
  printf 'turbo\n' > "$dir/home/config/watchd"
  out=$(python3 "$WATCHD" mode --home "$dir/home" 2>"$dir/err")
  err=$(cat "$dir/err")
  [ "$out" = off ] || fail "an unknown value must be off, got $out"
  case "$err" in *"unknown config/watchd value 'turbo'"*) ;; *) fail "no one-line warning: $err" ;; esac
  [ "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" = 1 ] || fail "the warning is not one line: $err"
  pass "config/watchd reads off by default and warns once on an unknown value"
}

# The real Bash watcher writes a needs-decision signal row while two shadows
# watch the same home: one with the full map, one without the signals
# producer's status input. The first must see no coverage failure and no
# unmapped row; the second exactly one coverage failure, for that row.
test_real_watcher_signal_row() {
  local dir home state fakebin out driver pid i result
  dir=$(make_case real-watcher)
  home="$dir/home"; state="$dir/state"
  mkdir -p "$home/config" "$home/data" "$dir/lavish" "$dir/diag"
  date +%s > "$state/.last-info-summary"
  fakebin="$dir/fakebin"
  driver="$dir/driver.out"
  python3 -B - "$ROOT/bin" "$home" "$state" "$dir" > "$driver" 2>&1 <<'PY' &
import copy, json, os, select, sys, time
BIN, HOME, STATE, DIR = sys.argv[1:5]
sys.path.insert(0, BIN)
import fm_watchd_fs as fs, fm_watchd_shadow as shadow, fm_watchd_triggers as T
roots = {"state": STATE, "config": os.path.join(HOME, "config"), "data": os.path.join(HOME, "data"),
         "home": HOME, "lavish": os.path.join(DIR, "lavish")}
env = {"FM_POLL": "1", "FM_SIGNAL_GRACE": "0", "FM_CHECK_INTERVAL": "999999", "FM_HEARTBEAT": "999999"}
full = T.producers(env)
reduced = []
for p in full:
    if p.name == "signals":
        p = copy.copy(p)
        p.inputs = [i for i in p.inputs if i[2] != "*.status"]
    reduced.append(p)
specs = T.dir_specs(roots, T.Map(full).input_patterns(), fs.DirSpec)
engines = []
for label, plist in (("full", full), ("reduced", reduced)):
    records = []
    class Log(object):
        def __init__(self, sink):
            self.sink = sink
        def write(self, record):
            self.sink.append(record)
    adapter = fs.InotifyAdapter(specs)
    engine = shadow.Shadow(roots, plist=plist, env=env, log=Log(records), tolerance=0.0,
                           adapter_name="inotify")
    for spec in adapter.tree.specs.values():
        for name in fs.list_entries(spec):
            engine.index.seed(os.path.join(spec.path, name))
    engines.append((label, adapter, engine, records))
open(os.path.join(DIR, "driver.ready"), "w").close()
stop = os.path.join(DIR, "driver.stop")
deadline = time.time() + 170
while not os.path.exists(stop) and time.time() < deadline:
    select.select([a.fileno() for _l, a, _e, _r in engines], [], [], 0.2)
    for _label, adapter, engine, _records in engines:
        for change in adapter.read():
            engine.handle(*change)
        engine.tick()
result = {}
for label, adapter, engine, records in engines:
    engine.summary(time.time(), final=True)
    adapter.close()
    result[label] = {
        "failures": [r for r in records if r["e"] == "coverage-failure"],
        "unmapped": [r for r in records if r["e"] == "unmapped"],
        "rows": [r for r in records if r["e"] == "row"],
        "launches": sum(v.get("launches", 0) for r in records if r["e"] == "final"
                        for v in r["producers"].values()),
    }
print(json.dumps(result))
PY
  for ((i = 0; i < 100; i++)); do [ -e "$dir/driver.ready" ] && break; sleep 0.1; done
  [ -e "$dir/driver.ready" ] || fail "the shadow driver did not start: $(cat "$driver")"
  out="$dir/watch.out"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_DIAGNOSTICS=0 \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    bash "$ROOT/bin/fm-watch.sh" > "$out" 2>&1 &
  pid=$!
  wait_poll_cycle "$state" "$pid" 600 || fail "the watcher completed no round: $(cat "$out")"
  wait_poll_cycle "$state" "$pid" 600 || fail "the watcher completed no second round: $(cat "$out")"
  printf 'working: started\nneeds-decision [key=api]: pick REST or RPC\n' > "$state/t1.status"
  wait_for_exit "$pid" 600 || true
  is_live_non_zombie "$pid" && fail "the watcher did not deliver the decision: $(cat "$out")"
  grep -q $'\tsignal\t' "$state/.wake-queue" || fail "the watcher wrote no signal row: $(cat "$state/.wake-queue" "$out")"
  sleep 0.5
  : > "$dir/driver.stop"
  wait || true
  result=$(tail -n 1 "$driver")
  python3 -B - "$result" <<'PY' || fail "shadow coverage over the real watcher: $result $(cat "$driver")"
import json, sys
data = json.loads(sys.argv[1])
full, reduced = data["full"], data["reduced"]
assert full["launches"] > 0, "the shadow saw no Bash run"
assert any(r["kind"] == "signal" and "signals" in r.get("producers", []) for r in full["rows"]), full["rows"]
assert not full["failures"], full["failures"]
assert not full["unmapped"], full["unmapped"]
signal_failures = [r for r in reduced["failures"] if r["kind"] == "signal"]
assert len(reduced["failures"]) == 1 and len(signal_failures) == 1, reduced["failures"]
assert signal_failures[0]["producers"] == ["signals"], signal_failures
PY
  pass "the real watcher's needs-decision row is covered, and uncovered without its input"
}

test_adapters
test_overflow
test_deadlines
test_counterexamples
test_level_inputs
test_watcher_count
test_report_verdict
test_own_markers
test_py39
test_mode_switch
test_shadow_is_read_only
test_real_watcher_signal_row
