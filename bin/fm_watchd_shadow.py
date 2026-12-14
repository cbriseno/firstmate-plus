"""Read-only shadow of the resident watcher (bin/fm-watchd.py --shadow).

The shadow computes when the resident would start each producer and
compares that with what the running Bash watcher actually does. It writes
nothing under state/, takes no lock, starts no process and never talks to
herdr or tmux. Its only output is a size-capped JSONL log.

What it observes of the Bash watcher, all from the file system:
- a stage run starts when state/.watch-stage-NAME.lock is created and ends
  when it is removed;
- a foreground round starts when state/.last-watcher-beat is touched at the
  top of the loop and ends when the round writes its pid:count line;
- a detached timer starts when the loop touches its marker;
- a wake-queue row is attributed to the producers whose row patterns match
  it, narrowed to the stage runs and round in progress when it appeared.

Two directions of difference are recorded (fm_watchd_triggers owns the map):
- coverage failure: a watcher producer wrote a row although the shadow saw
  no change of its inputs and no due deadline in its attribution window,
  which runs from the producer's previous Bash run (moved back by its grace)
  to the row;
- fire without row: the shadow fired a producer and no row followed.

A row whose key matches no producer and no external writer is "unmapped".
"""

import collections
import json
import os
import resource
import time

from fm_watchd_index import AppendReader, Index, QueueReader, read_text
from fm_watchd_sched import Deadline, Scheduler
import fm_watchd_triggers as triggers

HOUR = 3600
FAR = float("inf")
SAMPLES = 200


def iso(t):
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + ".%03dZ" % int((t % 1) * 1000)


class LogWriter(object):
    """Append-only JSONL with one rotation at max_bytes."""

    def __init__(self, path, max_bytes=5 * 1024 * 1024):
        self.path = path
        self.max_bytes = max_bytes
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)

    def write(self, record):
        line = (json.dumps(record, sort_keys=True, separators=(",", ":")) + "\n").encode()
        try:
            if os.path.getsize(self.path) + len(line) > self.max_bytes:
                os.replace(self.path, self.path + ".1")
        except OSError:
            pass
        fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, line)
        finally:
            os.close(fd)


class Counters(object):
    FIELDS = ("triggers", "fires", "coalesced", "launches", "would_skip", "rows",
              "covered", "failures", "productive")

    def __init__(self):
        for field in self.FIELDS:
            setattr(self, field, 0)
        self.causes = collections.Counter()

    def as_dict(self):
        out = dict((field, getattr(self, field)) for field in self.FIELDS)
        if self.causes:
            out["causes"] = dict(self.causes)
        return out


class ProducerState(object):
    def __init__(self, start):
        self.triggers = collections.deque(maxlen=512)
        self.triggers.append((start, "start"))
        self.launches = collections.deque(maxlen=64)
        self.last_fire = None
        self.fire_productive = True
        self.deadlines = []
        self.hour = Counters()


def scan_due(path):
    """Earliest positive due epoch in a .watch-scan-<scope> record."""
    def due():
        best = None
        try:
            with open(path, encoding="ascii") as stream:
                for line in stream:
                    fields = line.rstrip("\n").split("\t")
                    if len(fields) == 7 and fields[3].isdigit() and int(fields[3]) > 0:
                        value = int(fields[3])
                        best = value if best is None or value < best else best
        except (OSError, UnicodeError):
            return None
        return best
    return due


def aged_due(folder, suffix, skip_suffix, age):
    """Earliest time an entry with suffix and no skip_suffix sibling is age old."""
    def due():
        best = None
        try:
            with os.scandir(folder) as entries:
                names = [(e.name, e) for e in entries]
        except OSError:
            return None
        present = set(name for name, _e in names)
        for name, entry in names:
            if not name.endswith(suffix):
                continue
            if name[:-len(suffix)] + skip_suffix in present:
                continue
            try:
                value = entry.stat(follow_symlinks=False).st_mtime + age
            except OSError:
                continue
            best = value if best is None or value < best else best
        return best
    return due


class Shadow(object):
    def __init__(self, roots, plist=None, env=None, log=None, clock=time.time,
                 tolerance=30.0, adapter_name="unknown"):
        self.roots = dict((k, os.path.abspath(v)) for k, v in roots.items() if v)
        self.state = self.roots["state"]
        self.env = os.environ if env is None else env
        self.map = triggers.Map(plist if plist is not None else triggers.producers(self.env))
        self.clock = clock
        self.log = log
        self.tolerance = tolerance
        self.adapter_name = adapter_name
        self.index = Index()
        self.sched = Scheduler(clock=clock, mtime=self._cached_mtime, fresh_mtime=self._fresh_mtime)
        self.start = clock()
        self.hour_start = self.start
        self.st = dict((p.name, ProducerState(self.start)) for p in self.map.producers)
        self.locks = set()
        self.in_round = False
        self.queue = QueueReader(os.path.join(self.state, ".wake-queue"))
        self.deliveries = AppendReader(os.path.join(self.state, ".watch-deliveries.log"))
        self.recent_rows = collections.OrderedDict()
        self.totals = Counters()
        self.globals = collections.Counter()
        self.detect_latency = []
        self.bash_latency = []
        self.delivery_latency = []
        self.cpu0 = self._cpu()
        self.ordered_roots = sorted(self.roots.items(), key=lambda kv: -len(kv[1]))
        self.beat_content = read_text(os.path.join(self.state, ".last-watcher-beat"))
        self._seed()

    # ------------------------------------------------------------ setup

    def _cpu(self):
        own = resource.getrusage(resource.RUSAGE_SELF)
        kids = resource.getrusage(resource.RUSAGE_CHILDREN)
        return own.ru_utime + own.ru_stime, kids.ru_utime + kids.ru_stime

    def _cached_mtime(self, path):
        return self.index.mtime(path)

    def _fresh_mtime(self, path):
        ident = self.index.seed(path)
        return None if ident is None else ident[2] / 1e9

    def _heartbeat_period(self):
        base = triggers.env_int(self.env, "FM_HEARTBEAT", 600, 1)
        cap = triggers.env_int(self.env, "FM_HEARTBEAT_MAX", 7200, 1)
        try:
            with open(os.path.join(self.state, ".heartbeat-streak")) as stream:
                streak = int(stream.read().strip() or 0)
        except (OSError, ValueError):
            streak = 0
        return min(base * (1 << min(max(streak, 0), 12)), cap)

    def _seed(self):
        for p in self.map.producers:
            for marker, seconds, label in p.deadlines:
                path = os.path.join(self.state, marker) if marker else None
                if seconds == "heartbeat":
                    d = Deadline(p.name, path, self._heartbeat_period, label)
                elif seconds == "scan-due":
                    d = Deadline(p.name, None, 0, label, due_fn=scan_due(path))
                elif isinstance(seconds, tuple) and seconds[0] == "aged":
                    _aged, suffix, skip, age = seconds
                    d = Deadline(p.name, None, age, label,
                                 due_fn=aged_due(path, suffix, skip, age))
                else:
                    if not seconds:
                        continue
                    d = Deadline(p.name, path, seconds, label)
                self.st[p.name].deadlines.append(d)
                self.sched.seed(d)
        try:
            for name in os.listdir(self.state):
                if name.startswith(".watch-stage-") and name.endswith(".lock"):
                    self.locks.add(name[len(".watch-stage-"):-len(".lock")])
        except OSError:
            pass
        self.emit("start", adapter=self.adapter_name, roots=self.roots,
                  producers=[p.name for p in self.map.producers], tolerance=self.tolerance)

    # ------------------------------------------------------------ output

    def emit(self, event, **fields):
        if self.log is None:
            return
        record = {"t": iso(self.clock()), "e": event}
        record.update(fields)
        self.log.write(record)

    # ------------------------------------------------------------ events

    def locate(self, dirpath, name):
        full = os.path.join(dirpath, name)
        for root, path in self.ordered_roots:
            if full == path or full.startswith(path + os.sep):
                return root, full[len(path) + 1:], full
        return None, None, full

    def handle(self, dirpath, name, kind):
        now = self.clock()
        if kind == "overflow":
            self.overflow("adapter overflow")
            return
        root, rel, full = self.locate(dirpath, name)
        if root is None:
            return
        effective = self.index.update(full, kind)
        if effective is None:
            return
        if root == "state":
            self._state_event(rel, effective, now)
        for owner in self.map.owners(root, rel):
            for d in self.st[owner.name].deadlines:
                if d.marker == full or d.due_fn is not None:
                    self.sched.seed(d)
        for p in self.map.triggered(root, rel):
            for d in self.st[p.name].deadlines:
                if d.due_fn is not None:
                    self.sched.seed(d)
            cause = "%s:%s/%s" % (effective, root, rel.split("/", 1)[0])
            self.trigger(p, cause, now)
            if effective in ("create", "modify"):
                mtime = self.index.mtime(full)
                if mtime is not None and len(self.detect_latency) < SAMPLES:
                    self.detect_latency.append(round(max(0.0, now - mtime), 3))

    def _state_event(self, rel, kind, now):
        if rel.startswith(".watch-stage-") and rel.endswith(".lock"):
            stage = rel[len(".watch-stage-"):-len(".lock")]
            if kind == "create":
                self.locks.add(stage)
                for p in self.map.stage_launch.get(stage, ()):
                    self.bash_launch(p, now)
            elif kind == "delete":
                self.locks.discard(stage)
            return
        if rel == ".last-watcher-beat":
            self._beat(kind, now)
            return
        if rel == ".wake-queue":
            if kind != "delete":
                for row in self.queue.new_rows():
                    self.row(row, now)
            return
        if rel == ".watch-deliveries.log":
            for line in self.deliveries.new_lines():
                self.delivery(line, now)
            return
        for p in self.map.marker_launch.get(rel, ()):
            if kind in ("create", "attrib", "modify"):
                self.bash_launch(p, now)

    def _beat(self, kind, now):
        """A round starts with a touch of the beat and ends with its pid:count.

        A touch and a rewrite of the same length give the same identity, so
        the content tells them apart: unchanged content is the touch at the
        top of a round; new content is the line written at its end. When
        both landed before this event was read, the whole round passed.
        """
        if kind == "delete":
            self.in_round = False
            return
        content = read_text(os.path.join(self.state, ".last-watcher-beat"))
        if content == self.beat_content:
            if not self.in_round:
                self.in_round = True
                for p in self.map.round:
                    self.bash_launch(p, now)
            return
        if not self.in_round:
            for p in self.map.round:
                self.bash_launch(p, now)
        self.in_round = False
        self.beat_content = content

    def overflow(self, why):
        now = self.clock()
        self.globals["overflow"] += 1
        self.emit("overflow", why=why)
        for p in self.map.producers:
            self.trigger(p, "overflow", now)
        for row in self.queue.new_rows():
            self.row(row, now)

    # ------------------------------------------------------------ model

    def trigger(self, p, cause, now):
        s = self.st[p.name]
        s.triggers.append((now, cause))
        s.hour.triggers += 1
        debounce = max(p.grace, 1)
        if s.last_fire is not None and now - s.last_fire < debounce:
            s.hour.coalesced += 1
            return
        self.fire(p, cause, now)

    def fire(self, p, cause, now):
        s = self.st[p.name]
        s.last_fire = now
        s.fire_productive = False
        s.hour.fires += 1
        s.hour.causes[cause.split(":", 1)[0] if not cause.startswith("deadline") else cause] += 1
        self.emit("fire", p=p.name, cause=cause)

    def deadline_due(self, p, tolerance, scheduled=False):
        """Labels of the producer's deadlines that are due within tolerance.

        scheduled=True judges by the schedule as it stood before the current
        event, for a launch observed through the touch of its own marker:
        that touch restamps the marker the deadline reads.
        """
        if scheduled:
            now = self.clock()
            return [d.label for d in self.st[p.name].deadlines
                    if self.sched.due_at.get((d.producer, d.label), FAR) <= now + tolerance]
        return [d.label for d in self.st[p.name].deadlines
                if self.sched.is_due(d, tolerance)]

    def window_start(self, p, launch_time):
        """Attribution window start for a Bash run at launch_time.

        The previous run of the same producer had already seen every input
        older than its own start minus the grace, so only later inputs can
        explain this run.
        """
        earlier = [t for t, _armed in self.st[p.name].launches if t < launch_time]
        return (earlier[-1] if earlier else self.start) - p.grace

    def bash_launch(self, p, now):
        s = self.st[p.name]
        window = self.window_start(p, now + 0.001)
        armed = (bool(s.triggers) and s.triggers[-1][0] >= window) \
            or self.level_pending(p) is not None
        due = [] if armed else self.deadline_due(p, self.tolerance,
                                                 scheduled=p.launch[0] == "marker")
        s.launches.append((now, armed or bool(due)))
        s.hour.launches += 1
        if not (armed or due):
            s.hour.would_skip += 1

    def tick(self):
        now = self.clock()
        for d in self.sched.expired():
            p = self.map.by_name.get(d.producer)
            if p is not None:
                self.st[p.name].triggers.append((now, "deadline:" + d.label))
                self.st[p.name].hour.triggers += 1
                self.fire(p, "deadline:" + d.label, now)
        if now - self.hour_start >= HOUR:
            self.summary(now)

    def timeout(self):
        due = self.sched.timeout()
        left = max(0.0, self.hour_start + HOUR - self.clock())
        return left if due is None else min(due, left)

    def covered(self, p, row_time):
        s = self.st[p.name]
        launches = [t for t, _armed in s.launches if t <= row_time + 0.001]
        producing = launches[-1] if launches else row_time
        window = self.window_start(p, producing)
        for t, cause in reversed(s.triggers):
            if t > row_time + 0.001:
                continue
            if t >= window:
                return True, cause, window, producing
            break
        if self.deadline_due(p, self.tolerance):
            return True, "deadline", window, producing
        pending = self.level_pending(p)
        if pending:
            return True, "level:" + pending, window, producing
        for t, armed in reversed(s.launches):
            if t == producing:
                if armed:
                    return True, "armed-launch", window, producing
                break
        return False, None, window, producing

    def level_pending(self, p):
        """A level input of p the index still holds, or None."""
        if not p.level:
            return None
        prefix = self.state + os.sep
        for path in self.index.entries:
            if path.startswith(prefix):
                rel = path[len(prefix):]
                if any(triggers.match(pattern, rel) for pattern in p.level):
                    return rel
        return None

    def row(self, row, now):
        self.globals["rows"] += 1
        self.recent_rows[row.payload] = row.epoch
        while len(self.recent_rows) > 512:
            self.recent_rows.popitem(last=False)
        writers = self.map.writers(row.kind, row.key)
        active = [p for p in writers
                  if (p.launch[0] == "stage" and p.launch[1] in self.locks)
                  or (p.launch[0] == "round" and self.in_round)]
        context = "run" if active else "detached"
        if not active:
            if triggers.external_writer(row.kind, row.key):
                self.globals["external"] += 1
                self.emit("row", kind=row.kind, key=row.key, attribution="external")
                return
            active = writers
        if not active:
            self.globals["unmapped"] += 1
            self.emit("unmapped", kind=row.kind, key=row.key,
                      locks=sorted(self.locks), in_round=self.in_round)
            return
        verdicts = []
        for p in active:
            ok, cause, window, producing = self.covered(p, now)
            verdicts.append((p, ok, cause, window, producing))
            self.st[p.name].hour.rows += 1
        good = [v for v in verdicts if v[1]]
        if good:
            for p, _ok, cause, _window, _producing in good:
                s = self.st[p.name]
                s.hour.covered += 1
                if not s.fire_productive:
                    s.fire_productive = True
                    s.hour.productive += 1
                for t, c in reversed(s.triggers):
                    if c == cause and t <= now and len(self.bash_latency) < SAMPLES:
                        self.bash_latency.append(round(max(0.0, row.epoch - t), 3))
                        break
            self.emit("row", kind=row.kind, key=row.key, attribution=context,
                      producers=[v[0].name for v in good], cause=good[0][2])
            return
        for p, _ok, _cause, window, producing in verdicts:
            self.st[p.name].hour.failures += 1
        last = dict((v[0].name, list(self.st[v[0].name].triggers)[-1]) for v in verdicts)
        self.emit("coverage-failure", kind=row.kind, key=row.key, context=context,
                  producers=[v[0].name for v in verdicts],
                  window=[iso(verdicts[0][3]), iso(verdicts[0][4])],
                  last_trigger=dict((k, [iso(t), c]) for k, (t, c) in last.items()),
                  locks=sorted(self.locks), in_round=self.in_round)

    def delivery(self, line, now):
        self.globals["deliveries"] += 1
        reason = line.split("\t", 2)[-1]
        epoch = self.recent_rows.get(reason)
        if epoch is not None and len(self.delivery_latency) < SAMPLES:
            self.delivery_latency.append(round(max(0.0, now - epoch), 3))

    # ------------------------------------------------------------ summary

    def summary(self, now, final=False):
        cpu, kids = self._cpu()
        cpu_used = cpu - self.cpu0[0]
        kids_used = kids - self.cpu0[1]
        self.cpu0 = (cpu, kids)
        elapsed = max(now - self.hour_start, 1e-6)
        producers = {}
        for p in self.map.producers:
            s = self.st[p.name]
            data = s.hour.as_dict()
            data["fires_without_row"] = max(0, s.hour.fires - s.hour.productive)
            data["disposition"] = p.disposition
            producers[p.name] = data
            s.hour = Counters()
        maxrss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        self.emit("hour" if not final else "final",
                  start=iso(self.hour_start), seconds=round(elapsed, 3),
                  adapter=self.adapter_name, producers=producers,
                  rows=self.globals["rows"], external=self.globals["external"],
                  unmapped=self.globals["unmapped"], deliveries=self.globals["deliveries"],
                  overflow=self.globals["overflow"],
                  cpu_seconds=round(cpu_used, 4), cores=round(cpu_used / elapsed, 6),
                  child_cpu_seconds=round(kids_used, 4), maxrss=maxrss,
                  detect_latency=self.detect_latency, bash_latency=self.bash_latency,
                  delivery_latency=self.delivery_latency, homes=count_watchers())
        self.globals = collections.Counter()
        self.detect_latency, self.bash_latency, self.delivery_latency = [], [], []
        self.hour_start = now


def count_watchers(proc="/proc"):
    """Running Bash watchers on this machine (one per home), Linux only.

    A watcher's subshells carry its command line too, so only a process whose
    parent is not itself a watcher counts.
    """
    if not os.path.isdir(proc):
        return None
    watchers = {}
    for entry in os.listdir(proc):
        if not entry.isdigit():
            continue
        try:
            with open(os.path.join(proc, entry, "cmdline"), "rb") as stream:
                argv = stream.read().split(b"\0")
            if not (len(argv) > 1 and argv[0].endswith(b"bash")
                    and argv[1].endswith(b"/fm-watch.sh")):
                continue
            with open(os.path.join(proc, entry, "stat"), "rb") as stream:
                # The command name may hold spaces and parentheses; the
                # fields after its closing parenthesis are fixed.
                fields = stream.read().rsplit(b")", 1)[1].split()
            watchers[entry] = fields[1].decode()
        except (OSError, IndexError):
            continue
    return sum(1 for parent in watchers.values() if parent not in watchers)


# ---------------------------------------------------------------- report

def percentile(values, fraction):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(fraction * len(ordered)))]


def read_records(path, since=None):
    records = []
    for candidate in (path + ".1", path):
        try:
            with open(candidate, encoding="utf-8", errors="replace") as stream:
                for line in stream:
                    try:
                        record = json.loads(line)
                    except ValueError:
                        continue
                    if since is not None and record.get("t", "") < since:
                        continue
                    records.append(record)
        except OSError:
            continue
    return records


def report(records, minimum_events=1):
    """Aggregate hourly records into the stage-1 exit verdict."""
    totals = {}
    lat = {"detect_latency": [], "bash_latency": [], "delivery_latency": []}
    seconds = cpu = 0.0
    rows = external = unmapped = 0
    maxrss = 0
    homes = None
    adapters = set()
    failures = [r for r in records if r.get("e") == "coverage-failure"]
    unmapped_rows = [r for r in records if r.get("e") == "unmapped"]
    for r in records:
        if r.get("e") not in ("hour", "final"):
            continue
        seconds += r.get("seconds", 0)
        cpu += r.get("cpu_seconds", 0)
        rows += r.get("rows", 0)
        external += r.get("external", 0)
        unmapped += r.get("unmapped", 0)
        maxrss = max(maxrss, r.get("maxrss", 0))
        homes = r.get("homes", homes)
        adapters.add(r.get("adapter"))
        for key in lat:
            lat[key].extend(r.get(key, []))
        for name, data in r.get("producers", {}).items():
            agg = totals.setdefault(name, collections.Counter())
            for field, value in data.items():
                if isinstance(value, int):
                    agg[field] += value
            agg["disposition:" + data.get("disposition", "?")] = 1
    verdicts = {}
    for name, agg in totals.items():
        events = agg["launches"] + agg["triggers"] + agg["rows"]
        if events < minimum_events:
            verdicts[name] = "unmeasured"
        elif agg["failures"]:
            verdicts[name] = "coverage-failure"
        elif agg["launches"] and agg["fires"] >= agg["launches"]:
            verdicts[name] = "no-saving"
        else:
            verdicts[name] = "ok"
    # The scan adapter sees a stage lock or a round only if it outlives a
    # scan interval, so its attribution is coarse: it measures cost, and the
    # coverage verdict needs inotify or kqueue.
    coarse = "scan" in adapters
    # The stage-1 exit is coverage alone: no failure and no unmapped row.
    # no-saving only projects stage 2's work; an unmeasured class leaves the
    # window incomplete (extend it), never passed.
    # The event records count too: a shadow stopped before its next summary
    # still logged each failure and unmapped row as it happened.
    passed = (not failures and not unmapped and not unmapped_rows and seconds > 0 and not coarse
              and "coverage-failure" not in verdicts.values())
    unmeasured = sorted(name for name, v in verdicts.items() if v == "unmeasured")
    return {
        "seconds": round(seconds, 1), "cores": round(cpu / seconds, 6) if seconds else None,
        "maxrss": maxrss, "homes": homes, "adapters": sorted(a for a in adapters if a),
        "rows": rows, "external": external, "unmapped": unmapped,
        "coverage_failures": len(failures), "producers": dict(
            (name, dict(agg, verdict=verdicts[name])) for name, agg in sorted(totals.items())),
        "latency": dict((key, {"n": len(v), "p50": percentile(v, .5), "p95": percentile(v, .95)})
                        for key, v in lat.items()),
        "failures": failures[-20:], "unmapped_rows": unmapped_rows[-20:],
        "coarse_attribution": coarse, "passed": passed, "unmeasured": unmeasured,
        "verdict": ("PASS" if passed and not unmeasured
                    else "INCOMPLETE" if passed else "NOT PASSED"),
    }


def format_report(data):
    lines = []
    lines.append("watchd shadow: %.1f h, adapters %s, cores %s, maxrss %s, homes %s" % (
        data["seconds"] / 3600.0, ",".join(data["adapters"]) or "-",
        data["cores"], data["maxrss"], data["homes"]))
    lines.append("rows %d (external %d), unmapped %d, coverage failures %d" % (
        data["rows"], data["external"], data["unmapped"], data["coverage_failures"]))
    lines.append("%-20s %8s %8s %8s %6s %6s %8s  %s" % (
        "producer", "bash", "fires", "skip", "rows", "fail", "no-row", "verdict"))
    for name, agg in data["producers"].items():
        lines.append("%-20s %8d %8d %8d %6d %6d %8d  %s" % (
            name, agg.get("launches", 0), agg.get("fires", 0), agg.get("would_skip", 0),
            agg.get("rows", 0), agg.get("failures", 0), agg.get("fires_without_row", 0),
            agg["verdict"]))
    for key, value in data["latency"].items():
        lines.append("%s: n=%d p50=%s p95=%s" % (key, value["n"], value["p50"], value["p95"]))
    for record in data["failures"]:
        lines.append("FAILURE %s %s/%s producers=%s window=%s" % (
            record.get("t"), record.get("kind"), record.get("key"),
            ",".join(record.get("producers", [])), record.get("window")))
    for record in data["unmapped_rows"]:
        lines.append("UNMAPPED %s %s/%s" % (record.get("t"), record.get("kind"), record.get("key")))
    if data.get("coarse_attribution"):
        lines.append("attribution: coarse (scan adapter); the coverage verdict needs inotify or kqueue")
    if data["unmeasured"]:
        lines.append("unmeasured (extend the window): %s" % ", ".join(data["unmeasured"]))
    lines.append("verdict: %s" % data["verdict"])
    return "\n".join(lines)
