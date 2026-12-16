"""One machine-wide resource governor for Firstmate's heavy work.

The budget is a formula, never a hand-set threshold: it derives from the
hardware (logical cores, Apple silicon performance and efficiency cores,
memory, swap) and from live measurements of everything outside Firstmate's
pool (the owner's applications, the system, Firstmate's own supervision).
One usage profile per machine states how much the owner keeps:

  dedicated     nothing; Firstmate and its workers may use the whole machine
  agents-first  mixed use that prefers the agents but keeps the machine
                usable for a browser, simulators, meetings and endpoint
                security agents
  occasional    an owner who interacts and opens a program now and then
  off           no governor; the legacy lane thresholds decide (way back)

FM_USAGE_PROFILE overrides the home's config/usage-profile, which overrides
${XDG_CONFIG_HOME:-~/.config}/firstmate/usage-profile; an unset profile is
agents-first.

Every heavy unit (test suite, lint, lab, task job, agent session) is one entry
in the pool under governor_dir(): units/<id>.json plus a lock its holder keeps
while the unit lives.  Heavy units queue in FIFO order and run at the
profile's low CPU and I/O priority. The installed controller owns control.lock
while heavy units are present. Holders can tick when no controller owns it.
A pass lowers running work further on high contention, stops the
newest pausable unit on sustained critical contention and continues the oldest
paused unit once contention clears or no other heavy work runs and memory is safe.
Only processes inside governed unit trees
are ever signalled or reniced; the owner's applications are never touched.

The installed home binds its governor to the shared pool at bootstrap.
The binding follows the installed file across upgrades. Its control lock
retains the legacy inode, while the legacy path refuses any new lock opens.
FM_GOVERNOR_DIR relocates the pool and uses the caller's code.
FM_GOVERNOR_FIXTURE names a JSON file
whose "hardware" and "sample" objects replace measured fields (tests and
what-if evaluation); FM_GOVERNOR_TIME_SCALE multiplies every controller delay.
"""
import ctypes
import ctypes.util
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import signal
import stat
import subprocess
import sys
import time

GIB = 1 << 30
PROFILES = {
    # headroom: CPU kept idle for the owner, as a share of logical cores and a
    # floor in cores.  keep_mem: memory kept available, as a share of RAM and
    # a floor in GiB.  tolerance: runnable tasks per core that mean high and
    # critical contention.  nice/io/darwin: priority of governed work.
    "dedicated": {"headroom": (0.0, 0.0), "keep_mem": (0.05, 0.5), "tolerance": (2.0, 4.0),
                  "nice": 10, "io": ("2", "7"), "darwin": None},
    "agents-first": {"headroom": (0.25, 1.0), "keep_mem": (0.25, 2.0), "tolerance": (1.0, 1.5),
                     "nice": 15, "io": ("2", "7"), "darwin": ("-c", "utility")},
    "occasional": {"headroom": (0.10, 0.5), "keep_mem": (0.15, 1.0), "tolerance": (1.25, 2.0),
                   "nice": 19, "io": ("3", None), "darwin": ("-b",)},
}
DEFAULT_PROFILE = "agents-first"
LOWERED_NICE = 19
# Expected CPU (cores) and peak memory (GiB) before a kind has learned costs.
PRIORS = {"test": (1.0, 0.4), "lint": (1.0, 1.0), "lab": (1.0, 1.0), "job": (1.0, 0.5),
          "session": (0.1, 0.5), "replacement": (0.0, 0.0)}
HEAVY = ("test", "lint", "lab", "job")
PAUSABLE = ("test", "lint", "job")
LEARN_WEIGHT = 0.3
# Once a unit has been watched for memory_settle seconds it is expected to
# grow to its own peak times this margin, not to its kind's learned peak.
SETTLED_MARGIN = 1.5
EXIT_RATIO = 0.8
RESERVATION_S = 180
# A running heavy unit whose process tree has used less than this many cores,
# without waiting to run, for the whole idle window (TIMING) is idle: it
# commits no CPU and does not hold back the progress rule or count toward a
# pause.
IDLE_CPU = 0.05
# Seconds, before FM_GOVERNOR_TIME_SCALE: controller cadence, how long
# critical contention lasts before a pause, how long calm lasts before a
# resume, the gap between two actions, the CPU peak-hold half life, how
# long a heavy unit must stay idle before it counts as idle, and how much
# later each running heavy unit of an owner makes that owner's queued work
# rank (see ordered()).
TIMING = {"tick": 3.0, "pause_after": 6.0, "resume_after": 15.0, "action_gap": 10.0,
          "hold": 30.0, "queue_poll": 1.5, "idle_after": 180.0,
          "stalled_head": 30.0, "lock_rescue": 5.0,
          "memory_settle": 600.0, "idle_fresh": 60.0,
          "owner_share": 120.0}

# Written into each pass's sample.  A holder keeps the governor code it
# started with, so passes by older versions interleave with this one's; an
# older pass's sample lacks this mark and is never reused in its place.
PASS_FORMAT = 2

IMPLEMENTATION = Path(__file__).resolve()


def file_version(path):
    info = path.stat()
    return f"{info.st_dev}:{info.st_ino}:{info.st_size}:{info.st_mtime_ns}:{info.st_ctime_ns}"


VERSION = file_version(IMPLEMENTATION)
_loaded = None


def timing(name):
    try:
        scale = float(os.environ.get("FM_GOVERNOR_TIME_SCALE", "1"))
    except ValueError:
        scale = 1.0
    return TIMING[name] * max(scale, 0.001)


def home_config():
    config = os.environ.get("FM_CONFIG_OVERRIDE")
    if config:
        return Path(config)
    home = os.environ.get("FM_HOME")
    if not home:
        home = (installed_binding() or {}).get("home")
    return Path(home) / "config" if home else None


def profile_source(*, isolated_home=None):
    """Return the profile and source. An isolated home has its own clean environment."""
    if isolated_home is None:
        candidates = [("FM_USAGE_PROFILE", os.environ.get("FM_USAGE_PROFILE"))]
        config = home_config()
        xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    else:
        candidates = []
        config = Path(isolated_home) / "config"
        xdg = Path(isolated_home) / ".config"
    if config is not None:
        candidates.append((str(config / "usage-profile"), None))
    candidates.append((os.path.join(xdg, "firstmate", "usage-profile"), None))
    for source, value in candidates:
        if value is None and source != "FM_USAGE_PROFILE":
            try:
                # The first word outside "#" comments; a comment line may
                # come first, as the shipped configuration examples do.
                value = next((line.split("#", 1)[0].strip()
                              for line in Path(source).read_text().splitlines()
                              if line.split("#", 1)[0].strip()), "")
            except OSError:
                continue
        value = (value or "").strip().lower()
        if not value:
            continue
        if value == "off":
            return None, source
        if value in PROFILES:
            return value, source
        raise ValueError(f"unknown usage profile {value!r} in {source}; "
                         f"use one of {', '.join(list(PROFILES) + ['off'])}")
    return DEFAULT_PROFILE, "default"


def governor_dir():
    explicit = os.environ.get("FM_GOVERNOR_DIR")
    if explicit:
        return Path(explicit)
    return Path(os.environ.get("FM_TEST_LOCK_DIR", "/tmp")) / f"firstmate-governor-{os.getuid()}"


def shared_pool(root):
    return not os.environ.get("FM_GOVERNOR_DIR") or root.resolve() == Path(
        f"/tmp/firstmate-governor-{os.getuid()}").resolve()


def check_pool_directory(root):
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError(f"unsafe shared pool directory: {root}")


def installed_binding(root=None):
    root = root or governor_dir()
    if not shared_pool(root):
        return None
    path = root / "installed.json"
    if not path.exists():
        return None
    check_pool_directory(root)
    binding = json.loads(path.read_text())
    if not isinstance(binding, dict) or any(
            not isinstance(binding.get(key), str) or not Path(binding[key]).is_absolute()
            for key in ("home", "cli")):
        raise ValueError(f"invalid installed governor binding: {path}")
    return binding


def installed_cli(home=None):
    binding = installed_binding()
    if binding is not None:
        return Path(binding["cli"])
    if shared_pool(governor_dir()):
        home = home or os.environ.get("FM_HOME")
        if home:
            entry = Path(home).resolve() / "bin" / "fm-governor.py"
            if entry.is_file():
                return entry
    return None


def installed_module(cli):
    """Return the current implementation's namespace when it differs from ours."""
    global _loaded
    path = cli.with_name(IMPLEMENTATION.name).resolve()
    version = file_version(path)
    if path == IMPLEMENTATION and version == VERSION:
        return globals()
    if _loaded is None or _loaded[:2] != (path, version):
        namespace = runpy.run_path(str(path))
        if namespace["VERSION"] != version:
            raise BlockingIOError(f"installed governor changed while loading: {path}")
        _loaded = (path, version, namespace)
    return _loaded[2]


def fixture():
    path = os.environ.get("FM_GOVERNOR_FIXTURE")
    if not path:
        return {}
    return json.loads(Path(path).read_text())


# ---------------------------------------------------------------- hardware

def sysctl(name):
    """Return a macOS integer sysctl, or None."""
    if sys.platform != "darwin":
        return None
    libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
    value = ctypes.c_int64(0)
    size = ctypes.c_size_t(ctypes.sizeof(value))
    if libc.sysctlbyname(name.encode(), ctypes.byref(value), ctypes.byref(size), None, ctypes.c_size_t(0)):
        return None
    return value.value & ((1 << (8 * size.value)) - 1) if size.value < 8 else value.value


def meminfo():
    info = {}
    try:
        with open("/proc/meminfo") as handle:
            for line in handle:
                key, rest = line.split(":", 1)
                info[key] = int(rest.split()[0]) * 1024
    except (OSError, ValueError, IndexError):
        pass
    return info


def hardware():
    cores = os.cpu_count() or 1
    if hasattr(os, "sched_getaffinity"):
        cores = len(os.sched_getaffinity(0)) or cores
    quota = None
    try:
        limit, period = Path("/sys/fs/cgroup/cpu.max").read_text().split()
        if limit != "max":
            quota = int(limit) / int(period)
    except (OSError, ValueError):
        pass
    found = {"platform": sys.platform, "cores": float(min(cores, quota) if quota else cores)}
    if sys.platform == "darwin":
        found["performance_cores"] = sysctl("hw.perflevel0.logicalcpu")
        found["efficiency_cores"] = sysctl("hw.perflevel1.logicalcpu")
        found["memory"] = sysctl("hw.memsize") or 0
        try:
            swap = subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True,
                                  timeout=5).stdout.split()
            found["swap"] = int(float(swap[swap.index("total") + 2].rstrip("M")) * (1 << 20))
        except (OSError, ValueError, IndexError, subprocess.SubprocessError):
            found["swap"] = 0
    else:
        info = meminfo()
        found["memory"] = info.get("MemTotal", 0)
        found["swap"] = info.get("SwapTotal", 0)
    found.update(fixture().get("hardware", {}))
    return found


# ---------------------------------------------------------------- processes

def processes():
    """Return {pid: (ppid, state, cpu_seconds, rss_bytes, identity)}."""
    table = {}
    if sys.platform == "linux":
        tick = os.sysconf("SC_CLK_TCK")
        page = os.sysconf("SC_PAGE_SIZE")
        for entry in os.scandir("/proc"):
            if not entry.name.isdigit():
                continue
            try:
                with open(f"/proc/{entry.name}/stat", "rb") as handle:
                    text = handle.read().decode("utf-8", "replace")
            except OSError:
                continue
            rest = text[text.rfind(")") + 2:].split()
            try:
                table[int(entry.name)] = (int(rest[1]), rest[0], (int(rest[11]) + int(rest[12])) / tick,
                                          int(rest[21]) * page, rest[19])
            except (IndexError, ValueError):
                continue
        return table
    probe = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,stat=,time=,rss=,lstart="],
                           capture_output=True, text=True, timeout=10)
    for line in probe.stdout.splitlines():
        fields = line.split(None, 5)
        if len(fields) < 6:
            continue
        try:
            table[int(fields[0])] = (int(fields[1]), fields[2][:1], cpu_seconds(fields[3]),
                                     int(fields[4]) * 1024, fields[5].strip())
        except ValueError:
            continue
    return table


def cpu_seconds(text):
    days, _, clock = text.rpartition("-")
    total = 0.0
    for part in clock.split(":"):
        total = total * 60 + float(part)
    return total + (int(days) * 86400 if days else 0)


def tree_cpu(pids, *, complete=False):
    """CPU seconds the processes PIDS have used, counting the children each
    has reaped, so a tree that works through short-lived children still shows
    its work; None when it cannot be read."""
    if not pids:
        return None
    total, found = 0.0, 0
    if sys.platform == "linux":
        tick = os.sysconf("SC_CLK_TCK")
        for pid in pids:
            try:
                with open(f"/proc/{pid}/stat", "rb") as handle:
                    text = handle.read().decode("utf-8", "replace")
            except OSError:
                continue
            # utime, stime, cutime, cstime
            fields = text[text.rfind(")") + 2:].split()[11:15]
            try:
                if len(fields) != 4:
                    return None
                total += sum(int(value) for value in fields) / tick
            except ValueError:
                return None
            found += 1
        return total if found and (not complete or found == len(pids)) else None
    # BSD and macOS ps -S sums every exited child's time into its parent.
    try:
        probe = subprocess.run(["ps", "-S", "-o", "pid=,time=", "-p", ",".join(str(pid) for pid in pids)],
                               capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    for line in probe.stdout.splitlines():
        fields = line.split()
        if len(fields) != 2:
            continue
        try:
            total += cpu_seconds(fields[1])
        except ValueError:
            return None
        found += 1
    return total if found and (not complete or found == len(pids)) else None


def descendants(root, table, children=None):
    if children is None:
        children = {}
        for pid, row in table.items():
            children.setdefault(row[0], []).append(pid)
    found, stack = [], [root]
    while stack:
        pid = stack.pop()
        if pid in table:
            found.append(pid)
        stack.extend(children.get(pid, ()))
    return found


# ---------------------------------------------------------------- live sample

def host_ticks():
    """Return cumulative (busy, total) CPU ticks for the whole host, or None."""
    if sys.platform == "linux":
        try:
            with open("/proc/stat") as handle:
                fields = [int(value) for value in handle.readline().split()[1:]]
        except (OSError, ValueError):
            return None
        idle = fields[3] + (fields[4] if len(fields) > 4 else 0)
        total = sum(fields[:8])
        return total - idle, total
    if sys.platform == "darwin":
        libc = ctypes.CDLL(ctypes.util.find_library("c"))
        libc.mach_host_self.restype = ctypes.c_uint32
        info = (ctypes.c_uint32 * 4)()
        count = ctypes.c_uint32(4)
        if libc.host_statistics(libc.mach_host_self(), 3, ctypes.byref(info), ctypes.byref(count)):
            return None
        user, system, idle, nice = info
        return user + system + nice, user + system + idle + nice
    return None


def linux_counters():
    found = {}
    try:
        with open("/proc/stat") as handle:
            for line in handle:
                if line.startswith("procs_running"):
                    found["running"] = int(line.split()[1])
        with open("/proc/vmstat") as handle:
            for line in handle:
                if line.startswith("pswpin "):
                    found["pswpin"] = int(line.split()[1])
    except (OSError, ValueError):
        pass
    try:
        for line in Path("/proc/pressure/memory").read_text().splitlines():
            kind, *values = line.split()
            found["psi_" + kind] = float(dict(value.split("=") for value in values)["avg10"])
    except (OSError, ValueError, KeyError):
        pass
    return found


def raw_sample(table=None, roots=()):
    if table is None:
        table = processes()
    raw = {"at": time.monotonic(), "ticks": host_ticks(), "load1": os.getloadavg()[0],
           "cpu": {str(pid): [row[2], row[4]] for pid, row in table.items()}}
    # A shell can start and reap a complete command between two samples.
    # Count each live process once, including any nested admission roots.
    owners = sorted(set(roots))
    if owners and all(pid in table for pid in owners):
        children = {}
        for pid, row in table.items():
            children.setdefault(row[0], []).append(pid)
        members = {pid for root in owners for pid in descendants(root, table, children)}
        total = tree_cpu(members, complete=True)
        if total is not None:
            raw["pool_owners"] = [[pid, table[pid][4]] for pid in owners]
            raw["pool_seconds"] = total
    if sys.platform == "linux":
        raw.update(linux_counters())
        info = meminfo()
        raw["available"] = info.get("MemAvailable", info.get("MemFree", 0))
        raw["swap_free"] = info.get("SwapFree", 0)
    else:
        raw["running"] = sum(1 for row in table.values() if row[1] == "R")
        level = sysctl("kern.memorystatus_level")
        raw["available"] = (hardware_cached()["memory"] * level // 100) if level is not None else 0
        raw["pressure_level"] = sysctl("kern.memorystatus_vm_pressure_level") or 1
    return raw


_HARDWARE = None


def hardware_cached():
    global _HARDWARE
    if _HARDWARE is None:
        _HARDWARE = hardware()
    return _HARDWARE


def pool_cpu(previous, current, table, roots):
    """Cores used by governed unit trees between two raw samples."""
    elapsed = current["at"] - previous["at"]
    if elapsed <= 0:
        return 0.0
    # A reaped child's time moves into its parent. Difference the entire
    # population, never add that transfer to a live child's earlier time.
    # Older samples, partial reads and turnover retain the per-PID estimate.
    owners = current.get("pool_owners")
    if (owners and owners == previous.get("pool_owners")
            and all(isinstance(s.get("pool_seconds"), (int, float)) for s in (current, previous))):
        delta = current["pool_seconds"] - previous["pool_seconds"]
        if 0 <= delta <= elapsed * hardware_cached()["cores"]:
            return delta / elapsed
    used = 0.0
    seen = set()
    for root in roots:
        for pid in descendants(root, table):
            if pid in seen:
                continue
            seen.add(pid)
            now = current["cpu"].get(str(pid))
            before = previous["cpu"].get(str(pid))
            if now is None:
                continue
            base = before[0] if before and before[1] == now[1] else min(now[0], elapsed)
            used += max(0.0, now[0] - base)
    return used / elapsed


def measure(roots=(), state=None):
    """Return the live sample: busy cores, owner (outside) cores, runnable per
    core, memory available and the pressure signals, smoothed through STATE."""
    hw = hardware_cached()
    cache = governor_dir() / "sample.json"
    previous = None
    try:
        previous = json.loads(cache.read_text())
        if not 0.3 <= time.monotonic() - previous["at"] <= 30:
            previous = None
    except (OSError, ValueError, KeyError):
        previous = None
    if previous is None:
        previous = raw_sample(roots=roots)
        time.sleep(0.5)
    table = processes()
    current = raw_sample(table, roots)
    write_json(cache, current)
    elapsed = max(current["at"] - previous["at"], 1e-3)
    busy = None
    if current["ticks"] and previous.get("ticks"):
        span = current["ticks"][1] - previous["ticks"][1]
        if span > 0:
            busy = (current["ticks"][0] - previous["ticks"][0]) / span * hw["cores"]
    if busy is None:
        busy = min(current["load1"], hw["cores"])
    pool = pool_cpu(previous, current, table, roots)
    swapin = 0.0
    if "pswpin" in current and "pswpin" in previous:
        swapin = max(0, current["pswpin"] - previous["pswpin"]) * os.sysconf("SC_PAGE_SIZE") / elapsed
    sample = {"busy": busy, "pool": pool, "outside_now": max(0.0, busy - pool),
              "runnable": current.get("running", current["load1"]), "load1": current["load1"],
              "available": current["available"], "swapin": swapin,
              "psi_some": current.get("psi_some"), "psi_full": current.get("psi_full"),
              "pressure_level": current.get("pressure_level", 1)}
    # The owner's use is held at its recent peak, decaying with a half life,
    # so a program opened for a moment is not instantly given back to work.
    held = dict(state or {})
    now = time.time()
    outside = sample["outside_now"]
    if "outside" in held and "outside_at" in held:
        decay = 0.5 ** (max(0.0, now - held["outside_at"]) / timing("hold"))
        outside = max(outside, held["outside"] * decay)
    runnable = sample["runnable"]
    if "runnable" in held:
        runnable = 0.3 * runnable + 0.7 * held["runnable"]
    sample["outside"], sample["runnable_smooth"] = outside, runnable
    forced = fixture().get("sample", {})
    sample.update(forced)
    if "runnable" in forced:
        sample["runnable_smooth"] = forced["runnable"]
    return sample


# ---------------------------------------------------------------- formula

def policy(profile, hw):
    spec = PROFILES[profile]
    cores, memory = float(hw["cores"]), float(hw["memory"])
    headroom = max(cores * spec["headroom"][0], spec["headroom"][1]) if spec["headroom"][0] else 0.0
    keep = max(memory * spec["keep_mem"][0], spec["keep_mem"][1] * GIB)
    # Background QoS confines work to Apple silicon's efficiency cores, so
    # they bound what it can use; the performance cores stay the owner's.
    work_cores = cores
    if spec["darwin"] == ("-b",) and hw.get("efficiency_cores"):
        work_cores = min(cores, float(hw["efficiency_cores"]))
    return {"profile": profile, "cores": cores, "work_cores": work_cores,
            "headroom_cores": min(headroom, cores), "keep_memory": min(keep, memory / 2),
            "tolerance": spec["tolerance"]}


def park_recheck_slots(profile, hw, sample):
    """Limit old receipt checks without queueing an emergency stop behind work."""
    if profile is None:
        return max(1, int(hw["cores"]))
    pol = policy(profile, hw)
    room = min(pol["work_cores"], pol["cores"] - pol["headroom_cores"])
    available = sample.get("available")
    if available is not None:
        room = min(room, (available - pol["keep_memory"]) / (PRIORS["job"][1] * GIB))
    # Even a saturated machine must be able to retire one stale holder.
    return max(1, int(room))


def scores(pol, hw, sample):
    """High and critical contention as ratios where 1.0 is the line."""
    per_core = sample.get("runnable_smooth", sample["runnable"]) / max(pol["cores"], 1.0)
    high_tol, critical_tol = pol["tolerance"]
    available = max(float(sample["available"]), 1.0)
    keep = pol["keep_memory"]
    memory = float(hw["memory"]) or GIB
    high = [per_core / high_tol, keep / available, sample["swapin"] / (memory * 0.001)]
    critical = [per_core / critical_tol] + memory_scores(pol, hw, sample)
    if sample.get("psi_some") is not None:
        high.append(sample["psi_some"] / 10.0)
    high.append(1.0 if sample.get("pressure_level", 1) >= 2 else 0.0)
    return max(high), max(critical)


def memory_scores(pol, hw, sample):
    """Critical memory contention ratios (1.0 is the line): available memory,
    swap-in rate, PSI full stall and macOS memory pressure."""
    available = max(float(sample["available"]), 1.0)
    memory = float(hw["memory"]) or GIB
    ratios = [pol["keep_memory"] / (2 * available), sample["swapin"] / (memory * 0.005)]
    if sample.get("psi_full") is not None:
        ratios.append(sample["psi_full"] / 10.0)
    ratios.append(1.0 if sample.get("pressure_level", 1) >= 4 else 0.0)
    return ratios


def classify(previous, high, critical):
    if critical >= 1.0 or (previous == "critical" and critical >= EXIT_RATIO):
        return "critical"
    if high >= 1.0 or (previous in ("high", "critical") and high >= EXIT_RATIO):
        return "high"
    return "ok"


# ---------------------------------------------------------------- pool

def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}")
    temporary.write_text(json.dumps(data, sort_keys=True))
    os.replace(temporary, path)


def read_json(path, default):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default


class Lock:
    def __init__(self, path, blocking=True):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.handle = open(path, "a+")
        try:
            if not blocking:
                fcntl.flock(self.handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            # A holder stopped while it holds a pool lock (its tree paused by
            # a pass, or stopped from outside) would block every waiter for
            # good; a waiter that keeps finding the lock held continues a
            # stopped owner so it can release it.
            since = time.monotonic()
            pause = 0.02
            while True:
                try:
                    fcntl.flock(self.handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return
                except BlockingIOError:
                    pass
                if time.monotonic() - since >= timing("lock_rescue"):
                    pid = stopped_holder(path)
                    if pid:
                        try:
                            os.kill(pid, signal.SIGCONT)
                        except OSError:
                            pass
                    since = time.monotonic()
                time.sleep(pause)
                pause = min(pause * 2, 0.2)
        except OSError:
            self.handle.close()
            raise

    def close(self):
        self.handle.close()


def bind_installed(cli, home):
    """Bind the installing home and retire the legacy control path in place."""
    root = governor_dir()
    if not shared_pool(root):
        return
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    check_pool_directory(root)
    binding_lock = Lock(root / "installed.lock")
    try:
        binding = installed_binding(root)
        requested = {"cli": str(cli.resolve()), "home": str(home.resolve())}
        if binding == requested:
            return
        if binding is not None and Path(binding["cli"]).is_file():
            # A remote secondmate can be this machine's only installation.
            # If a primary boots here later, it owns the shared pool.
            previous_is_secondmate = (Path(binding["home"]) / ".fm-secondmate-home").exists()
            if not previous_is_secondmate or (home / ".fm-secondmate-home").exists():
                return
        legacy = root / "control.lock"
        current = root / "installed-control.lock"
        if legacy.is_symlink() and os.readlink(legacy) == ".":
            if not current.is_file():
                raise ValueError(f"missing shared control lock: {current}")
        else:
            if not legacy.exists():
                legacy.touch(exist_ok=True)
            if not current.exists():
                os.link(legacy, current)
            if not legacy.samefile(current):
                raise ValueError(f"shared control lock changed during binding: {legacy}")
            # Preserve the inode seen by an in-flight controller. Further
            # legacy opens fail, while current ticks take the original flock.
            fence = root / f".control-fence.{os.getpid()}"
            try:
                fence.symlink_to(".", target_is_directory=True)
                fence.replace(legacy)
            finally:
                fence.unlink(missing_ok=True)
        write_json(root / "installed.json", requested)
    finally:
        binding_lock.close()


def held(path):
    """Probe an existing holder without recreating a concurrently retired file."""
    try:
        handle = open(path, "r+")
    except OSError:
        return False
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        handle.close()


def live_unit_records(root, now):
    """Read live admission records without creating locks, reaping or sampling."""
    for path in sorted((root / "units").glob("*.json")):
        unit = read_json(path, None)
        if not unit:
            continue
        expires = unit.get("expires")
        if expires is not None:
            if expires > now:
                yield unit
            continue
        try:
            with path.with_suffix(".lock").open("r+") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield unit
        except OSError:
            continue


def units(root=None):
    """Live units; stale ones (holder gone) are continued if paused and removed."""
    root = root or governor_dir()
    found = []
    for path in sorted((root / "units").glob("*.json")):
        unit = read_json(path, None)
        if not unit:
            continue
        if unit.get("expires") is not None:
            if unit["expires"] > time.time():
                found.append(unit)
            else:
                remove_unit(root, unit["id"])
            continue
        if held(path.with_suffix(".lock")):
            found.append(unit)
            continue
        if unit.get("paused"):
            signal_unit(unit, signal.SIGCONT, processes())
        remove_unit(root, unit["id"])
    return found


def remove_unit(root, unit_id):
    for suffix in (".json", ".lock"):
        try:
            (root / "units" / (unit_id + suffix)).unlink()
        except OSError:
            pass


def costs(root):
    table = read_json(root / "costs.json", {})
    # Older holders could subtract every tick after the first pause. Keep
    # independent memory evidence and the run count when CPU is impossible.
    cores = hardware_cached()["cores"]
    for kind, entry in table.items():
        if kind in PRIORS and not 0 <= entry.get("cpu", 0) <= cores:
            entry["cpu"] = min(cores, PRIORS[kind][0])
    return table


def expected(kind, learned):
    cpu, memory = PRIORS[kind]
    entry = learned.get(kind)
    if entry:
        cpu, memory = entry.get("cpu", cpu), entry.get("memory_gib", memory)
    return float(cpu), float(memory) * GIB


def learn(root, kind, cpu, memory_bytes):
    lock = Lock(root / "admission.lock")
    try:
        table = costs(root)
        entry = table.get(kind)
        memory = memory_bytes / GIB
        cores = hardware_cached()["cores"]
        if not 0 <= cpu <= cores:
            cpu = entry["cpu"] if entry else min(cores, PRIORS[kind][0])
        if entry is None:
            entry = {"cpu": cpu, "memory_gib": memory, "runs": 1}
        else:
            entry = {"cpu": entry["cpu"] + LEARN_WEIGHT * (cpu - entry["cpu"]),
                     # Memory is a peak: grow at once, shrink slowly.
                     "memory_gib": max(memory, entry["memory_gib"] + LEARN_WEIGHT * (memory - entry["memory_gib"])),
                     "runs": entry.get("runs", 0) + 1}
        table[kind] = entry
        write_json(root / "costs.json", table)
    finally:
        lock.close()


def ancestors(unit, by_id):
    found = []
    parent = unit.get("parent")
    while parent and parent in by_id and parent not in found:
        found.append(parent)
        parent = by_id[parent].get("parent")
    return found


def evaluate(profile, live, candidate, sample, learned, level, hw, table=None):
    """Decide whether CANDIDATE (a unit dict) may start now; return (bool, reason, numbers)."""
    pol = policy(profile, hw)
    by_id = {unit["id"]: unit for unit in live}
    excluded = set(ancestors(candidate, by_id))
    active = [unit for unit in live if unit.get("state") == "active" and unit["id"] != candidate["id"]]
    # A unit waiting on a nested unit (a job running a test suite) is idle:
    # it neither commits CPU nor blocks its own or another job's children.
    parents = {unit.get("parent") for unit in live if unit["id"] != candidate["id"]}
    # A long-lived unit measured idle (idle_units) commits no CPU either, and
    # no memory beyond what it holds, which the available figure already
    # counts: a soak run or a job waiting on the remote test host would
    # otherwise reserve its kind's learned peak for its whole life, and three
    # such jobs kept every agent session from starting on a 7.7 GB machine.
    idle = set(sample.get("idle_units") or ())
    # A unit watched long enough commits its own peak with a margin rather
    # than its kind's learned peak: a job waiting on the remote test host
    # holds 25 MB but its kind learned 2.7 GiB from local lint runs, and that
    # reservation kept every agent session from resuming for hours.  A unit
    # that later outgrows it is still paused by critical memory contention.
    settled = sample.get("settled_memory") or {}
    committed_cpu = 0.0
    committed_memory = 0.0
    for unit in active:
        if (unit["id"] in excluded or unit["id"] in parents or unit["id"] in idle
                or unit.get("waiting")):
            continue
        cpu, memory = expected(unit["kind"], learned)
        if unit["id"] in settled:
            memory = min(memory, float(settled[unit["id"]]) * SETTLED_MARGIN)
        committed_cpu += cpu
        rss = unit_rss(unit, table) if table is not None else 0
        committed_memory += max(0.0, memory - rss)
    want_cpu, want_memory = expected(candidate["kind"], learned)
    want_cpu = candidate.get("cpu", want_cpu)
    want_memory = candidate.get("memory", want_memory)
    budget = min(pol["work_cores"], pol["cores"] - pol["headroom_cores"] - sample["outside"])
    room = float(sample["available"]) - pol["keep_memory"] - committed_memory
    numbers = {"cpu_budget": round(budget, 2), "committed_cpu": round(committed_cpu, 2),
               "want_cpu": round(want_cpu, 2), "memory_room_gib": round(room / GIB, 2),
               "want_memory_gib": round(want_memory / GIB, 2), "level": level}
    if candidate["kind"] == "replacement":
        return level != "critical" or room > 0, "replacement of a live agent", numbers
    memory_critical = max(memory_scores(pol, hw, sample)) >= 1.0
    if candidate["kind"] == "session":
        # Sessions mostly wait on their models. Memory normally decides.
        # An opted-in desktop also protects the launch burst when the host
        # is already contended. Count outstanding reservations, excluding
        # nested remote waiters and sessions the controller measured idle.
        if memory_critical:
            return False, "critical memory contention", numbers
        if room < want_memory:
            return False, "memory kept for the owner", numbers
        limit = candidate.get("session_limit")
        if limit is not None and level in ("high", "critical"):
            busy = sum(unit["kind"] == "session" and unit["id"] not in idle
                       and not unit.get("waiting") for unit in active)
            # A running local validation competes for the same background
            # CPUs. Count each working leaf once under critical pressure.
            # A task must still be able to finish its own handoff.
            heavy = sum(unit["kind"] in HEAVY and unit["id"] not in parents
                        and unit["id"] not in idle and not unit.get("waiting") and not unit.get("paused")
                        and not (candidate.get("owner") and candidate["owner"] == unit.get("owner"))
                        for unit in active) if level == "critical" else 0
            numbers.update(session_limit=limit, busy_sessions=busy, busy_jobs=heavy)
            if busy + heavy >= limit:
                return False, "desktop CPU budget in use", numbers
        return True, "memory room for an agent session", numbers
    heavy_active = [unit for unit in active if unit["kind"] != "session"
                    and unit["id"] not in excluded and unit["id"] not in parents and unit["id"] not in idle]
    # A paused unit measured idle holds nothing back: pausing it freed nothing.
    paused = [unit for unit in live if unit.get("paused") and unit["id"] not in idle]
    # Progress: one heavy unit may start when no other heavy work runs, even
    # under critical CPU contention, because governed work runs at the lowest
    # priority and the owner's programs keep the CPU; only critical memory
    # contention, where one more process can push the machine into swap,
    # stops it.  Without this, a machine kept busy by anything else would
    # starve every test, lint and job indefinitely.  An idle long-lived unit
    # is no heavy work running, or it would starve them for its whole life.
    fits = committed_cpu + want_cpu <= budget + 1e-9 and room >= want_memory
    if fits and level == "ok" and not paused:
        return True, "within budget", numbers
    if not paused and not memory_critical and candidate["kind"] in HEAVY and not heavy_active:
        return True, "progress: no other heavy work running", numbers
    if level == "critical":
        return False, "critical memory contention" if memory_critical else "critical contention", numbers
    if paused:
        return False, f"{len(paused)} paused unit(s) still waiting", numbers
    if level != "ok":
        return False, f"{level} contention", numbers
    if room < want_memory:
        return False, "memory kept for the owner", numbers
    return False, "CPU budget in use", numbers


def wait_notification_action(cause):
    """Group admission verdicts that call for the same response to an overdue wait."""
    if cause in ("high contention", "critical contention", "CPU budget in use"):
        return "wait-for-capacity"
    if cause == "queued" or cause.startswith("queued behind "):
        return "wait-for-queue-turn"
    if re.fullmatch(r"[0-9]+ paused unit\(s\) still waiting", cause):
        return "wait-for-paused-work"
    return None


def unit_rss(unit, table):
    if not unit.get("pid"):
        return 0
    return sum(table[pid][3] for pid in descendants(unit["pid"], table))


def ordered(queue, live):
    """Admission order: priority, then queue time pushed back by the owner's share.

    Each running heavy unit of an owner ranks that owner's queued work as if
    it had queued owner_share seconds later, so an owner with nothing running
    goes first, but only within that bound: a long-lived unit that never ends
    cannot keep its owner's older work behind every newcomer forever.  Agent
    sessions do not count; every task owner has one and they hold no heavy
    budget.
    """
    active_by_owner = {}
    for unit in live:
        if unit.get("state") == "active" and unit.get("kind") in HEAVY:
            active_by_owner[unit.get("owner")] = active_by_owner.get(unit.get("owner"), 0) + 1
    share = timing("owner_share")
    return sorted(queue, key=lambda unit: (unit.get("priority", 1),
                                           unit["queued_at"] + share * active_by_owner.get(unit.get("owner"), 0)))


def priority_args(profile):
    """Command prefix that starts work at the profile's CPU and I/O priority."""
    spec = PROFILES[profile]
    prefix = []
    if sys.platform == "linux" and spec["io"]:
        ionice = "/usr/bin/ionice" if os.path.exists("/usr/bin/ionice") else None
        if ionice:
            prefix = [ionice, "-c", spec["io"][0]] + (["-n", spec["io"][1]] if spec["io"][1] else [])
    if sys.platform == "darwin" and spec["darwin"] and os.path.exists("/usr/sbin/taskpolicy"):
        prefix = ["/usr/sbin/taskpolicy"] + list(spec["darwin"])
    return prefix


def lower(unit, table):
    """Lower a running unit to the lowest CPU and I/O priority (one way)."""
    pids = descendants(unit["pid"], table)
    for pid in pids:
        try:
            if os.getpriority(os.PRIO_PROCESS, pid) < LOWERED_NICE:
                os.setpriority(os.PRIO_PROCESS, pid, LOWERED_NICE)
        except OSError:
            pass
    tool = None
    if sys.platform == "linux" and os.path.exists("/usr/bin/ionice"):
        tool = ["/usr/bin/ionice", "-c", "3", "-p"]
    elif sys.platform == "darwin" and os.path.exists("/usr/sbin/taskpolicy"):
        tool = ["/usr/sbin/taskpolicy", "-b", "-p"]
    if tool:
        for pid in pids:
            subprocess.run(tool + [str(pid)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def signal_unit(unit, sig, table, *, keep_paused=()):
    """Signal a unit's live tree, respecting independent pauses on resume."""
    if not unit.get("pid") or unit["pid"] not in table:
        return 0
    if table[unit["pid"]][4] != unit.get("identity"):
        return 0
    pids = descendants(unit["pid"], table)
    if sig == signal.SIGCONT:
        for other in keep_paused:
            pid = other.get("pid")
            if (pid in pids and pid != unit["pid"]
                    and table[pid][4] == other.get("identity")):
                protected = set(descendants(pid, table))
                pids = [p for p in pids if p not in protected]
        pids.reverse()
    sent = 0
    for pid in pids:
        try:
            os.kill(pid, sig)
            sent += 1
        except OSError:
            pass
    return sent


# ---------------------------------------------------------------- controller

# Missed passes after which a holder checks whether the controller is stopped.
STUCK_TICKS = 20


def stopped_holder(path):
    """Return the pid holding the flock on PATH when that process is stopped (Linux).

    A holder whose pass stopped its own tree (a governor from before the pass
    skipped such units), or one stopped inside a paused tree, keeps its lock
    forever; continuing it lets it finish and release the lock.  Other
    platforms report None."""
    if sys.platform != "linux":
        return None
    try:
        info = os.stat(path)
        with open("/proc/locks") as handle:
            lines = handle.read().splitlines()
    except OSError:
        return None
    for line in lines:
        fields = line.split()
        if len(fields) < 6 or fields[1] != "FLOCK":
            continue
        try:
            major, minor, inode = fields[5].split(":")
            if (int(major, 16), int(minor, 16), int(inode)) != \
                    (os.major(info.st_dev), os.minor(info.st_dev), info.st_ino):
                continue
            pid = int(fields[4])
            with open(f"/proc/{pid}/stat") as handle:
                status = handle.read().rsplit(")", 1)[1].split()[0]
        except (OSError, ValueError, IndexError):
            continue
        return pid if status == "T" else None
    return None


def tick(profile, root=None):
    """One controller pass; returns the new state.  Caller need not hold control.lock."""
    root = root or governor_dir()
    binding = installed_binding(root)
    if binding is not None:
        try:
            namespace = installed_module(Path(binding["cli"]))
            return namespace["_tick"](profile, root, root / "installed-control.lock", namespace["VERSION"])
        except (FileNotFoundError, BlockingIOError):
            # The installation can be between revisions. Keep the holder
            # alive and let its next pass retry the installed code.
            return read_json(root / "state.json", {})
    return _tick(profile, root, root / "control.lock", None)


def _tick(profile, root, lock_path, version):
    try:
        control = Lock(lock_path, blocking=False)
    except OSError:
        state = read_json(root / "state.json", {})
        if time.time() - state.get("at", 0) > STUCK_TICKS * timing("tick"):
            pid = stopped_holder(lock_path)
            if pid:
                try:
                    os.kill(pid, signal.SIGCONT)
                except OSError:
                    pass
        return state
    try:
        state = read_json(root / "state.json", {})
        if version is not None and file_version(IMPLEMENTATION) != version:
            return state
        # Keep the cadence only for a sample from this controller and format.
        if (state.get("profile") == profile
                and state.get("controller_version") == version
                and (state.get("sample") or {}).get("governor") == PASS_FORMAT
                and 0 <= time.time() - state.get("at", 0) < 0.8 * timing("tick")):
            return state
        return control_pass(profile, root, version)
    finally:
        control.close()


def diagnostic(name, *args):
    # Older runtime copies may have no diagnostics module. A failed write
    # never changes a queue decision, the cleanup path or a child's status.
    if os.getenv("FM_DIAGNOSTICS") == "0":
        return
    try:
        import fm_durations
        getattr(fm_durations, name)(*args)
    except Exception:
        pass


def slot_waiting_jobs(live, table, idle):
    """Do not charge a job waiting for the slot held by a queued CPU request."""
    if not any(u.get("state") == "queued" and u["kind"] in HEAVY for u in live):
        return []
    parents = {u.get("parent") for u in live}
    candidates = {}
    for unit in live:
        pid = unit.get("pid")
        if (unit["kind"] == "job" and unit.get("state") == "active" and not unit.get("paused")
                and unit["id"] not in idle and unit["id"] not in parents
                and pid in table and unit.get("identity") and table[pid][4] == unit["identity"]):
            candidates[pid] = unit["id"]
    if not candidates:
        return []
    try:
        from fm_test_slots import waiting_runners
        directory = Path(os.environ.get("FM_TEST_LOCK_DIR", "/tmp"))
        # A job may run a sequence of commands in a shell. Follow only
        # sleeping parents with one child. Never look through an existing
        # runner or claim a branching tree is waiting on one of its tests.
        children = {}
        for child, row in table.items():
            children.setdefault(row[0], []).append(child)
        runners = {}
        for pid, key in candidates.items():
            for _ in range(8):
                if (directory / f"firstmate-testrun-{os.getuid()}-{pid}.root").is_file():
                    runners[pid] = key
                    break
                group = children.get(pid, ())
                if table[pid][1] != "S" or len(group) != 1:
                    break
                pid = group[0]
        return sorted(runners[pid] for pid in waiting_runners(directory, runners))
    except (ImportError, OSError, ValueError):
        return []  # A partial upgrade retains ordinary idle accounting.


def control_pass(profile, root, version=None):
    hw = hardware_cached()
    state = read_json(root / "state.json", {})
    live = units(root)
    roots = [unit["pid"] for unit in live if unit.get("pid")]
    sample = measure(roots, state)
    pol = policy(profile, hw)
    high, critical = scores(pol, hw, sample)
    level = classify(state.get("level", "ok"), high, critical)
    now = time.time()
    if level != state.get("level"):
        state["level_since"] = now
    state.update({"level": level, "high": round(high, 3), "critical": round(critical, 3),
                  "outside": sample["outside"], "outside_at": now, "runnable": sample["runnable_smooth"],
                  "sample": sample, "profile": profile, "at": now})
    if version is not None:
        state["controller_version"] = version
    since = now - state.get("level_since", now)
    last = state.get("last_action_at", 0)
    table = processes()
    by_id = {unit["id"]: unit for unit in live}
    for unit in live:
        if unit.get("pause_pending"):
            # Undo only the interrupted stop. Other pause records still
            # own their subtrees, including ancestors stopped independently.
            if any(by_id[key].get("paused") for key in ancestors(unit, by_id)):
                continue
            signal_unit(unit, signal.SIGCONT, table,
                        keep_paused=[item for item in live if item.get("paused")])
            unit.pop("pause_pending")
            unit.pop("paused", None)
            save_unit(root, unit)
    running = [unit for unit in live if unit.get("state") == "active" and unit.get("pid") and not unit.get("paused")]
    if level in ("high", "critical"):
        for unit in running:
            if not unit.get("lowered") and unit["kind"] != "replacement":
                lower(unit, table)
                unit["lowered"] = True
                save_unit(root, unit)
    held = [unit for unit in live if unit.get("state") == "active" and unit.get("pid") and unit.get("paused")]
    idle = track_idle(state, running, table, now, held)
    # One census on the controlling host, never one per waiting caller.
    # A waiting wrapper keeps its original slot order; all admissions and
    # the critical memory veto remain in force for the next real command.
    sample["slot_waiting"] = slot_waiting_jobs(live, table, idle)
    idle = sorted(set(idle).union(sample["slot_waiting"]))
    sample["idle_units"] = idle
    sample["settled_memory"] = track_peaks(state, running, table, now, held)
    sample["governor"] = PASS_FORMAT
    # Share admission's definition of useful work. A job waiting for its
    # nested test or lint is not a second producer. A stopped ancestor also
    # stops its subtree, even if the child has no pause record of its own.
    parents = {unit.get("parent") for unit in live}
    stopped = {unit["id"] for unit in held}

    def under_pause(unit):
        return any(key in stopped for key in ancestors(unit, by_id))

    heavy_running = [unit for unit in running if unit["kind"] in HEAVY
                     and unit["id"] not in idle and unit["id"] not in parents
                     and not under_pause(unit)]
    # A holder nested inside another unit (a lab a test suite started) runs
    # this pass from within that unit's tree.  Stopping that tree would stop
    # the pass while it holds control.lock, so no pass would ever run again;
    # such a unit is left to a pass run from outside it.
    me = os.getpid()
    pausable = [unit for unit in heavy_running if unit["kind"] in PAUSABLE
                and me not in descendants(unit["pid"], table)]
    action = None
    if (level == "critical" and since >= timing("pause_after") and now - last >= timing("action_gap")
            and pausable and len(heavy_running) > 1):
        # Rotate pauses so a recently continued unit cannot be repeatedly
        # displaced by an older, intermittently active long-lived job.
        chosen = min(pausable, key=lambda unit: (unit.get("last_paused", 0), -unit.get("admitted_at", 0)))
        # Publish the intention before signalling, so a replacement can
        # continue the tree even if this pass exits partway through SIGSTOP.
        chosen.update(paused=now, pause_pending=True)
        save_unit(root, chosen)
        if signal_unit(chosen, signal.SIGSTOP, table):
            chosen["last_paused"] = now
            action = f"paused {chosen['kind']} {chosen['id']}"
        else:
            chosen.pop("paused", None)
        chosen.pop("pause_pending")
        save_unit(root, chosen)
    elif (now - last >= timing("action_gap")
          and max(memory_scores(pol, hw, sample)) < 1.0
          and ((level == "ok" and since >= timing("resume_after")) or not heavy_running)):
        # Old passes may have paused both a wrapper and one of its children.
        # Release the wrapper first without resuming that child twice.
        paused = [unit for unit in held if not under_pause(unit)]
        if paused:
            oldest = min(paused, key=lambda unit: unit["paused"])
            signal_unit(oldest, signal.SIGCONT, table, keep_paused=held)
            oldest.pop("paused", None)
            save_unit(root, oldest)
            action = f"continued {oldest['kind']} {oldest['id']}"
    if action:
        state["last_action_at"] = now
        state["last_action"] = action
    diagnostic("host", profile, hw, sample, live, state, now)
    write_json(root / "state.json", state)
    return state


def track_peaks(state, running, table, now, held=()):
    """Record in STATE each running heavy unit's peak tree memory and since
    when it has been watched; return {id: peak bytes} for the units watched
    for at least memory_settle seconds.  A unit first seen or whose process
    changed starts over, so it commits its kind's peak until it has shown its
    own.  A paused unit (HELD) cannot grow, so it keeps its window: pauses
    by older passes every few seconds otherwise kept a job that waits on the
    remote host committing its kind's peak for hours.  The windows live
    under their own key, which older passes carry through untouched."""
    previous = state.get("unit_memory") or {}
    children = {}
    for pid, row in table.items():
        children.setdefault(row[0], []).append(pid)
    current, settled = {}, {}
    for unit in held:
        record = previous.get(unit["id"])
        if (unit["kind"] in HEAVY and unit["pid"] in table and record
                and table[unit["pid"]][4] == unit.get("identity")):
            current[unit["id"]] = record
            if now - record[1] >= timing("memory_settle"):
                settled[unit["id"]] = record[0]
    for unit in running:
        pid = unit["pid"]
        if unit["kind"] not in HEAVY or pid not in table or table[pid][4] != unit.get("identity"):
            continue
        rss = sum(table[member][3] for member in descendants(pid, table, children))
        peak, since = previous.get(unit["id"]) or (0, now)
        current[unit["id"]] = [max(peak, rss), since]
        if now - since >= timing("memory_settle"):
            settled[unit["id"]] = max(peak, rss)
    state["unit_memory"] = current
    return settled


def pass_sample(state):
    """The last pass's sample.  When an older governor ran that pass (a holder
    keeps the code it started with), its idle units and settled memory peaks
    are completed from the windows this version keeps in STATE, which older
    passes carry through untouched, so one current pass suffices."""
    sample = state.get("sample") or measure()
    if sample.get("governor") == PASS_FORMAT:
        return sample
    now = time.time()
    # Idle units count only from a recent pass of this version.
    quiet = [unit_id for unit_id, record in (state.get("unit_quiet") or {}).items()
             if len(record) == 5 and record[2] is not None and 0 <= now - record[1] <= timing("idle_fresh")
             and record[1] - record[2] >= timing("idle_after")]
    settled = dict(sample.get("settled_memory") or {})
    for unit_id, record in (state.get("unit_memory") or {}).items():
        try:
            peak, since = float(record[0]), float(record[1])
        except (TypeError, ValueError, IndexError):
            continue
        if now - since >= timing("memory_settle"):
            settled[unit_id] = peak
    return dict(sample, idle_units=sorted(set(sample.get("idle_units") or ()) | set(quiet)),
                settled_memory=settled)


def track_idle(state, running, table, now, held=()):
    """Record in STATE each running heavy unit's tree CPU and since when it
    has stayed under IDLE_CPU without waiting to run; return the ids idle for
    the whole idle window.  A tree found runnable or in uninterruptible wait
    on more than half the passes since then wants the CPU contention denies
    it, so it is not idle however little it gets; one that wakes now and then
    is caught runnable on a few.  A unit first seen, unreadable or whose tree
    lost time (a child reaped outside it) starts over, so doubt never makes a
    unit idle.  A unit paused (HELD) keeps the window it had, unless it used
    CPU since its last pass: pausing an idle unit frees nothing, and a pass
    that paused it (an older governor counts every heavy unit as working)
    must not restart its window and so keep it counted as working.  The
    windows live under their own key: an older governor's pass rewrites
    unit_cpu without its paused units, which restarted every window."""
    previous = state.get("unit_quiet") or {}
    spare = state.get("unit_quiet_unused") or {}
    unused = {}
    max_spare = IDLE_CPU * timing("tick")
    children = {}
    for pid, row in table.items():
        children.setdefault(row[0], []).append(pid)
    current, idle = {}, []
    for unit in held:
        pid, before = unit["pid"], previous.get(unit["id"])
        if (unit["kind"] not in HEAVY or pid not in table or table[pid][4] != unit.get("identity")
                or not before or len(before) != 5 or now <= before[1]):
            continue
        used = tree_cpu(descendants(pid, table, children))
        if used is None or not 0 <= used - before[0] <= IDLE_CPU * (now - before[1]):
            continue
        current[unit["id"]] = [used, now, before[2], before[3], before[4]]
        if before[2] is not None and now - before[2] >= timing("idle_after"):
            idle.append(unit["id"])
    for unit in running:
        pid = unit["pid"]
        if unit["kind"] not in HEAVY or pid not in table or table[pid][4] != unit.get("identity"):
            continue
        pids = descendants(pid, table, children)
        used = tree_cpu(pids)
        if used is None:
            continue
        waiting = any(table[member][1] in ("R", "D", "U") for member in pids)
        quiet, passes, waits = None, 0, 0
        before = previous.get(unit["id"])
        if before and len(before) == 5 and now > before[1]:
            spent = used - before[0]
            budget = IDLE_CPU * (now - before[1])
            # After a full idle window a sleeping observer may spend unused
            # CPU from the immediately preceding sample. Never accumulate
            # more than one tick or extend this to a runnable process.
            extra = 0 if waiting else min(max_spare, spare.get(unit["id"], 0))
            if not 0 <= spent <= budget + extra:
                current[unit["id"]] = [used, now, None, 0, 0]
                continue
            passes, waits = before[3] + 1, before[4] + waiting
            if 2 * waits <= passes:
                quiet = before[1] if before[2] is None else before[2]
            else:
                passes, waits = 0, 0
        current[unit["id"]] = [used, now, quiet, passes, waits]
        if quiet is not None and now - quiet >= timing("idle_after"):
            idle.append(unit["id"])
            if not waiting and spent < budget:
                unused[unit["id"]] = min(max_spare, budget - spent)
    state["unit_quiet"] = current
    state["unit_quiet_unused"] = unused
    return sorted(idle)


def save_unit(root, unit):
    path = root / "units" / (unit["id"] + ".json")
    if path.exists():
        write_json(path, unit)


# ---------------------------------------------------------------- holders

def new_unit(kind, owner, root):
    unit_id = f"{kind}-{os.getpid()}-{time.time_ns()}"
    lock = Lock(root / "units" / (unit_id + ".lock"))
    unit = {"id": unit_id, "kind": kind, "owner": owner or "", "holder": os.getpid(),
            "parent": os.environ.get("FM_GOVERNOR_UNIT") or None,
            "priority": 0 if os.environ.get("FM_TEST_PUBLISH") == "1" else 1,
            "queued_at": time.time(), "state": "queued"}
    state = os.environ.get("FM_GOVERNOR_OWNER_STATE") or os.environ.get("FM_STATE_OVERRIDE")
    home = os.environ.get("FM_HOME")
    if state or home:
        unit["owner_state"] = str(Path(state or (Path(home) / "state")).resolve())
    write_json(root / "units" / (unit_id + ".json"), unit)
    return unit, lock


def process_stopped(pid):
    """Whether process PID is stopped by a signal; unknown or gone is not."""
    if not pid:
        return False
    if sys.platform == "linux":
        try:
            with open(f"/proc/{int(pid)}/stat", "rb") as handle:
                text = handle.read().decode("utf-8", "replace")
        except (OSError, ValueError):
            return False
        return text[text.rfind(")") + 2:][:1] == "T"
    try:
        probe = subprocess.run(["ps", "-o", "stat=", "-p", str(int(pid))], capture_output=True,
                               text=True, timeout=5, check=False)
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return False
    return probe.stdout.strip()[:1] == "T"


def runnable_queue(queue, mine, checked, admissible=None):
    """Drop from the front of QUEUE each unit whose holder cannot take its turn.

    A stopped holder (its tree stopped from outside, or a holder whose own
    pass stopped it) cannot take its turn, and every unit behind it would
    wait for good.  Each front holder is checked at most once per
    stalled_head interval; CHECKED keeps those results between polls.
    Neither does a holder that leaves its unit queued for a stalled_head
    interval while these rules (ADMISSIBLE) admit it: a holder keeps the
    governor code it started with, and on 12 Dec an older one refused a
    turn the current rules grant while five newer units waited behind it
    for hours."""
    now = time.monotonic()
    while queue and queue[0]["id"] != mine:
        head = queue[0]["id"]
        seen = checked.get(head)
        if seen is None or now - seen[0] >= timing("stalled_head"):
            seen = (now, process_stopped(queue[0].get("holder")))
            checked[head] = seen
        if not seen[1]:
            since = checked.get(("admissible", head))
            if admissible is None or not admissible(queue[0]):
                checked.pop(("admissible", head), None)
                break
            if since is None:
                checked[("admissible", head)] = now
                break
            if now - since < timing("stalled_head"):
                break
        queue = queue[1:]
    return queue


def wait_admission(profile, unit, root, quiet=False, give_up=None, *, once=False):
    """Return None when admitted. An event owner can defer after one pass with 75."""
    # Only queue holders write wait records. The controller can reload policy
    # from a different installation while running with an older import path.
    from fm_owned_wait import recorded

    announced = False
    checked = {}
    blocked_version = blocker = None
    review_at = 0.0
    while True:
        verdict = give_up() if give_up else None
        if verdict is not None:
            return verdict
        # Most holders in a long queue cannot run ahead of the same blocked
        # head. Each admission, release and priority change replaces a file
        # in units/. Skip only a repeated refusal, never grant from a stamp.
        # Revisit even a silent pool after two controller ticks for lost
        # holders, changes in machine pressure and legacy in-place writers.
        version = None
        if not once and not unit.get("parent"):
            try:
                version = file_version(root / "units")
            except OSError:
                pass
        if (version and version == blocked_version and time.monotonic() < review_at
                and blocker and held(blocker)):
            time.sleep(timing("queue_poll"))
            continue
        blocked_version = None
        lock = Lock(root / "admission.lock")
        try:
            live = units(root)
            state = read_json(root / "state.json", {})
            if time.time() - state.get("at", 0) > timing("tick"):
                lock.close()
                lock = None
                state = tick(profile, root)
                lock = Lock(root / "admission.lock")
                live = units(root)
            level = state.get("level", "ok")
            table = None
            sample = pass_sample(state)
            learned = costs(root)

            def decision_for(request):
                nonlocal table
                # Under contention the heavy-work decision uses the measured
                # machine pressure and active units. Per-process RSS cannot
                # change the outcome or its cause. Leave the full census to
                # the controller, which still owns all resource measurements.
                if table is None and (level == "ok" or request["kind"] not in HEAVY):
                    table = processes()
                return evaluate(profile, live, request, sample, learned, level, hardware_cached(), table)

            queue = runnable_queue(ordered([item for item in live if item.get("state") == "queued"], live),
                                   unit["id"], checked, lambda item: decision_for(item)[0])
            by_id = {item["id"]: item for item in live}
            me = by_id.get(unit["id"], unit)
            lineage = [by_id[key]["kind"] for key in ancestors(me, by_id)]
            head = queue and queue[0]["id"] == unit["id"]
            # A job wrapper can submit a whole sequence of tests. When a
            # previous queue holder can run, its next child must wait just
            # like a standalone suite. Work already nested under a lab,
            # test or lint can hold another host lock needed by the head.
            # Let that work finish, and keep progress for an unfit head.
            nested = bool(lineage)
            if not head and queue and "job" in lineage and set(lineage) <= {"session", "job"}:
                nested = not decision_for(queue[0])[0]
            if head or nested:
                ok, reason, _ = decision_for(me)
                if ok:
                    unit.update(state="active", admitted_at=time.time())
                    write_json(root / "units" / (unit["id"] + ".json"), unit)
                    return None
            else:
                reason = f"queued behind {queue[0]['id']}" if queue else "queued"
                if (version and queue and level in ("high", "critical")
                        and ("admissible", queue[0]["id"]) not in checked):
                    blocker = root / "units" / (queue[0]["id"] + ".lock")
                    blocked_version = version
                    review_at = time.monotonic() + 2 * timing("tick")
            wait = recorded(me.get("wait"), unit["id"], reason, time.time(), unit["queued_at"])
            if wait != me.get("wait"):
                first_wait = not unit.get("wait")
                unit["wait"] = wait
                save_unit(root, unit)
                if first_wait and unit["kind"] in HEAVY:
                    diagnostic("governed", unit, "step")
        finally:
            if lock is not None:
                lock.close()
        if once:
            return 75
        if not announced and not quiet:
            print(f"firstmate governor: {unit['kind']} waiting ({reason})", file=sys.stderr, flush=True)
            announced = True
        time.sleep(timing("queue_poll"))


# The admission call each Firstmate tool makes for its own local work: the
# test runner admits each local suite, the linter its local ShellCheck stage.
SELF_ADMISSION = {"fm-test-run.sh": b'fm-governor.py" run test --owner',
                  "fm-lint.sh": b'fm-governor.py" run lint'}


def governs_itself(command):
    """Identify a direct invocation of a Firstmate tool that admits its own local work."""
    prefix = list(command)
    if prefix and os.path.basename(prefix[0]) == "env":
        prefix.pop(0)
        while prefix and re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*=.*", prefix[0]):
            prefix.pop(0)
    if prefix and os.path.basename(prefix[0]) == "bash":
        prefix.pop(0)
        if prefix and prefix[0] == "--":
            prefix.pop(0)
    name = os.path.basename(prefix[0]) if prefix else ""
    gate = name == "fm-bash32-gate.sh"
    if gate:
        # Its run mode wraps this checkout's per-suite scheduler. A build,
        # an alternate checkout or a different command still owns a job.
        if prefix[1:2] != ["run"] or "FM_USAGE_PROFILE=off" in command:
            return False
        if any(not re.fullmatch(r"tests/[A-Za-z0-9._-]+[.]test[.]sh", item) for item in prefix[2:]):
            return False
    elif name not in SELF_ADMISSION:
        return False
    if name == "fm-test-run.sh" or gate:
        # Only the exact direct invocation is queried: shell commands and
        # wrappers can do arbitrary work before or after the runner and
        # remain governed.
        count = len(command) - len(prefix) + 1
        try:
            result = subprocess.run(list(command[:count]) + ["--governor-per-suite-capability"],
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    text=True, timeout=5, check=False)
        except (OSError, subprocess.TimeoutExpired):
            result = None
        if result is not None and result.returncode == 0 \
                and result.stdout == "firstmate-test-per-suite-governor-v1\n":
            return True
        if gate:
            return False
    # A tool without the query (the linter, or a test runner that predates
    # it) still admits its own local work when its source carries that
    # admission call.
    try:
        with open(prefix[0], "rb") as handle:
            return SELF_ADMISSION[name] in handle.read(1 << 20)
    except OSError:
        return False


def launch_priority(profile):
    """Apply the desktop policy only to this admitted command's launcher."""
    config = home_config()
    if config and (config / "desktop-reserve").is_file():
        try:
            import fm_background
            mode = fm_background.setting(config)
            if mode:
                return fm_background.apply(mode)
        except ImportError:
            pass
    return priority_args(profile)


def run(kind, command, owner=None):
    """Run COMMAND as one governed unit; return its exit status."""
    profile, _ = profile_source()
    parent = os.environ.get("FM_GOVERNOR_UNIT")
    root = governor_dir()
    if profile is None:
        os.execvp(command[0], command)
    if kind == "job" and governs_itself(command):
        # The tool performs only remote transport and light scheduling here;
        # its local suites, local lint and remote fallbacks acquire their own
        # units, so a job that waits for the remote test host holds no slot.
        env = dict(os.environ)
        if owner:
            env.setdefault("FM_LOAD_ROOT_TASK", owner)
        try:
            os.nice(max(0, PROFILES[profile]["nice"] - os.nice(0)))
        except OSError:
            pass
        argv = launch_priority(profile) + list(command)
        os.execvpe(argv[0], argv, env)
    if parent and kind in HEAVY:
        mine = next((unit for unit in units(root) if unit["id"] == parent), None)
        if mine and mine["kind"] == kind:
            os.execvp(command[0], command)
    owner = owner or os.environ.get("FM_LOAD_ROOT_TASK") or os.environ.get("FM_TASK_ID") or ""
    unit, lock = new_unit(kind, owner, root)
    started = usage = None
    peak = paused_for = 0
    result = 125
    child = None
    forwarded = []

    def forward(sig, _frame):
        forwarded.append(sig)
        if child is not None and child.poll() is None:
            table = processes()
            signal_unit(unit, signal.SIGCONT, table)
            try:
                child.send_signal(sig)
            except OSError:
                pass
        elif child is None:
            raise SystemExit(128 + sig)

    previous = {sig: signal.signal(sig, forward) for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        diagnostic("governed", unit, "begin")
        verdict = wait_admission(profile, unit, root, give_up=runner_gone if kind == "test" else None)
        if verdict is not None:
            result = verdict
            return verdict
        env = dict(os.environ, FM_GOVERNOR_UNIT=unit["id"])
        spec = PROFILES[profile]
        started = time.monotonic()
        diagnostic("governed", unit, "step", None, started)

        def lower_self():
            try:
                os.nice(max(0, spec["nice"] - os.nice(0)))
            except OSError:
                pass

        child = subprocess.Popen(launch_priority(profile) + list(command), env=env, preexec_fn=lower_self)
        table = processes()
        unit.update(pid=child.pid, identity=table.get(child.pid, (0, "", 0, 0, None))[4])
        write_json(root / "units" / (unit["id"] + ".json"), unit)
        sampled_at = started
        status = None
        while status is None:
            deadline = time.monotonic() + timing("tick")
            while time.monotonic() < deadline:
                try:
                    pid, raw, usage = os.wait4(child.pid, os.WNOHANG)
                except ChildProcessError:
                    status = 0
                    break
                except InterruptedError:
                    continue
                if pid:
                    status = os.waitstatus_to_exitcode(raw)
                    child.returncode = status
                    break
                time.sleep(0.2)
            if status is None:
                # The current record owns the pause. An absent timestamp
                # means the controller resumed this child. Charge only the
                # part of this measured interval spent under that pause.
                sampled = time.monotonic()
                current = read_json(root / "units" / (unit["id"] + ".json"), {})
                if current.get("paused"):
                    paused_for += min(sampled - sampled_at, max(0.0, time.time() - current["paused"]))
                sampled_at = sampled
                table = processes()
                peak = max(peak, unit_rss(unit, table))
                tick(profile, root)
        wall = max(time.monotonic() - started - paused_for, 1e-3)
        if usage is not None and kind != "replacement":
            maxrss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
            cpu = (usage.ru_utime + usage.ru_stime) / wall
            learn(root, kind, cpu, max(peak, maxrss))
        result = status if status >= 0 else 128 - status
        return result
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        if child is not None and child.poll() is None:
            signal_unit(unit, signal.SIGCONT, processes())
        remove_unit(root, unit["id"])
        lock.close()
        if forwarded and child is None:
            result = 128 + forwarded[-1]
        diagnostic("governed", unit, "end", result, started, paused_for, usage, peak)


def runner_gone():
    """A queued suite whose test runner exited gives up its slot (fm_test_slots)."""
    runner = os.environ.get("FM_TEST_RUNNER")
    if not runner or not os.environ.get("FM_TEST_READY"):
        return None
    from fm_test_slots import abandon, runner_alive
    if runner_alive(runner):
        if os.environ.get("FM_TEST_OFFER_RESERVATION") == "1":
            from fm_test_slots import yield_reservation
            if yield_reservation(runner, os.environ["FM_TEST_READY"]):
                return 75
        return None
    return abandon(os.environ["FM_TEST_READY"])


def nest():
    """Count the calling process's parent, a wrapper inside the enclosing unit
    (FM_GOVERNOR_UNIT) that only waits on the remote test host, as that
    unit's nested waiting child until the wrapper exits.  The enclosing unit
    then counts as waiting on a nested unit (it commits no CPU or memory and
    holds no heavy slot) while the host does the work.  The child commits
    nothing here; a governor older than this counts it as an agent session,
    which is no heavy work either.  Without a parent unit or a governor it
    does nothing.  Returns 0."""
    profile, _ = profile_source()
    parent, waiter = os.environ.get("FM_GOVERNOR_UNIT"), os.getppid()
    if profile is None or not parent or waiter <= 1:
        return 0
    root = governor_dir()
    owner = os.environ.get("FM_LOAD_ROOT_TASK") or os.environ.get("FM_TASK_ID") or ""
    unit, lock = new_unit("session", owner, root)
    try:
        unit.update(state="active", admitted_at=time.time(), pid=waiter, waiting=True,
                    identity=processes().get(waiter, (0, "", 0, 0, None))[4])
        write_json(root / "units" / (unit["id"] + ".json"), unit)
        # The wrapper is this process's parent until it exits.
        while os.getppid() == waiter:
            time.sleep(timing("queue_poll"))
    finally:
        remove_unit(root, unit["id"])
        lock.close()
    return 0


def register(kind, pid, owner=None):
    """Register an already running tree (an agent session) as an active unit.
    Returns (unit, lock); the caller keeps the lock for the unit's life."""
    root = governor_dir()
    owner = owner or ""
    unit, lock = new_unit(kind, owner, root)
    table = processes()
    unit.update(state="active", admitted_at=time.time(), pid=pid,
                identity=table.get(pid, (0, "", 0, 0, None))[4])
    write_json(root / "units" / (unit["id"] + ".json"), unit)
    for path in (root / "units").glob("reserve-*.json"):
        reservation = read_json(path, {})
        if reservation.get("owner") == owner and owner:
            remove_unit(root, reservation.get("id", path.stem))
    return unit, lock


def desktop_session_limit(profile, hw):
    """Leave one of the background CPUs for supervision, with room for progress."""
    config = home_config()
    if not config or not (config / "desktop-reserve").is_file():
        return None
    try:
        import fm_background
    except ImportError:
        return None
    mode = fm_background.setting(config)
    if not mode:
        return None
    cores = max(1, int(hw["cores"]))
    width = len(fm_background.background_cpus(range(cores), cores, mode))
    return max(1, min(width, int(policy(profile, hw)["work_cores"])) - 1)


def admit(kind, owner=None, footprint_gib=None, reserve=True):
    """One-shot admission for an agent session; returns (ok, reason, numbers)."""
    profile, _ = profile_source()
    if profile is None:
        return True, "governor off", {}
    root = governor_dir()
    lock = Lock(root / "admission.lock")
    try:
        state = read_json(root / "state.json", {})
        if time.time() - state.get("at", 0) > timing("tick"):
            lock.close()
            lock = None
            state = tick(profile, root)
            lock = Lock(root / "admission.lock")
        live = units(root)
        # A retried launch holds one place: its owner's earlier reservation is
        # neither counted against it nor kept beside the new one, so retries
        # under contention cannot stack reservations that crowd out others.
        own = [unit for unit in live if owner and unit.get("expires") is not None
               and unit.get("owner") == owner and unit["id"].startswith("reserve-")]
        live = [unit for unit in live if unit not in own]
        candidate = {"id": "candidate", "kind": kind, "owner": owner or ""}
        if footprint_gib is not None:
            candidate["memory"] = float(footprint_gib) * GIB
        sample = pass_sample(state)
        hw = hardware_cached()
        if kind == "session" and state.get("level") in ("high", "critical"):
            candidate["session_limit"] = desktop_session_limit(profile, hw)
        ok, reason, numbers = evaluate(profile, live, candidate, sample, costs(root),
                                       state.get("level", "ok"), hw, processes())
        if ok and reserve and kind != "replacement":
            for unit in own:
                remove_unit(root, unit["id"])
            unit_id = f"reserve-{owner or os.getpid()}-{time.time_ns()}"
            write_json(root / "units" / (unit_id + ".json"),
                       {"id": unit_id, "kind": kind, "owner": owner or "", "state": "active",
                        "admitted_at": time.time(), "queued_at": time.time(),
                        "expires": time.time() + RESERVATION_S})
        return ok, reason, numbers
    finally:
        if lock is not None:
            lock.close()


def status():
    profile, source = profile_source()
    report = {"profile": profile or "off", "source": source, "dir": str(governor_dir())}
    if profile is None:
        return report
    root = governor_dir()
    hw = hardware_cached()
    state = tick(profile, root)
    live = units(root)
    pol = policy(profile, hw)
    learned = costs(root)
    idle = set((state.get("sample") or {}).get("idle_units") or ())
    report.update({"hardware": hw, "policy": pol, "level": state.get("level"),
                   "sample": state.get("sample"), "last_action": state.get("last_action"),
                   "costs": learned,
                   "units": [dict({key: unit.get(key) for key in ("id", "kind", "owner", "state", "paused", "lowered",
                                                                   "pid")}, idle=unit["id"] in idle)
                             for unit in live]})
    probe = {"id": "probe", "kind": "test", "owner": ""}
    ok, reason, numbers = evaluate(profile, live, probe, pass_sample(state), learned,
                                   state.get("level", "ok"), hw, processes())
    report["next_test"] = {"scope": "local", "admit": ok, "reason": reason, **numbers}
    return report
