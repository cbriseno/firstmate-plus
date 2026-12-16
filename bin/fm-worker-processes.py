#!/usr/bin/env python3
"""Own a worker's temporary processes, independently of its terminal backend.

Usage: python3 fm-worker-processes.py run SCOPE SHELL-COMMAND [HOME CONFIG]
       python3 fm-worker-processes.py cleanup-meta STATE/TASK.meta [--stop-tests]
       python3 fm-worker-processes.py sample STATE
       python3 fm-worker-processes.py footprint STATE
       python3 fm-worker-processes.py park-safe STATE/TASK.meta
       python3 fm-worker-processes.py park-gone STATE/TASK.meta
       python3 fm-worker-processes.py archive-gone STATE/TASK.meta
       python3 fm-worker-processes.py owns STATE/TASK.meta PID

Spawn records process_scope=STATE/TASK:spawn_gen and runs this wrapper with
FM_WORKER_PROCESS_SCOPE set to that value, after environment filtering.
Linux uses a child subreaper: even double-forked children that clear their
environment stay below the wrapper. Other platforms use inherited identity
plus live descendants; detached children that also strip identity can escape.
TERM, a two-second grace, then KILL precede verification. Zombies are reaped
by the wrapper as soon as they exit, not only at the end: as subreaper it
inherits every orphan of a long-lived worker, and unreaped ones accumulated by
the hundreds (472 under one test-running worker on 9 Nov 2026). No process-name, cwd, session-wide, or cross-home matching.
On Linux a worker launched without DBUS_SESSION_BUS_ADDRESS gets one private
session bus owned by its scope: otherwise every Secret Service lookup (gh
keeps its token in the keyring) autolaunched a new dbus-daemon and
gnome-keyring-daemon that never exited (63 pairs, ~517 MB, on 9 Nov 2026).
macOS needs no bus; its keychain has no per-call daemon.
Python 3 is required on the common worker launch and cleanup path.
The wrapper stages agent.liveness on child start and after scope cleanup,
bound to the process_scope in task metadata at launch; an idle turn is not exit.
The fleet ledger capture drains these observations without involving the terminal.
Spawn passes HOME and CONFIG explicitly, including when STATE is elsewhere;
standalone callers may omit them for the standard HOME/state layout.
sample appends one worker.procs diagnostic event (bin/fm-diag.sh) per live
scope under STATE: its processes, the zombies they have not reaped, and RSS.
footprint prints one "<task> <kb>" line per live scope under STATE whose
task metadata still records that exact process_scope: the memory of the
lane's whole process tree, read through the same per-platform ownership
adapter. On Linux each process counts its proportional set size, so pages a
browser or harness shares between its processes count once; elsewhere, and
for a process whose PSS is unreadable, its resident size.
bin/fm-capacity.sh owns how admission uses it.
park-safe returns 0 for a verified idle process tree, 1 for extra work, and
2 when the scope or platform cannot establish that fact. Processes orphaned by
commands that already ended are leftovers, not extra work.
archive-gone requires a complete Darwin process-identity snapshot before the
caller can release the task's worktree. An unreadable live identity returns 2
there because the platform has no child subreaper.
owns returns 0 when PID is inside the task's own process scope, 1 when it is
alive elsewhere (another copy's run), 2 when ownership cannot be established.
"""

import ctypes
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import time


KEY = b"FM_WORKER_PROCESS_SCOPE="


def darwin_process_args(pid):
    # KERN_PROCARGS2 gives the executable, argc delimited arguments, then env.
    mib = (ctypes.c_int * 3)(1, 49, pid)
    data = ctypes.create_string_buffer(1024 * 1024)
    size = ctypes.c_size_t(len(data))
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.sysctl(mib, 3, data, ctypes.byref(size), None, 0):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    raw = data.raw[:size.value]
    argc, = struct.unpack_from("i", raw)
    if argc < 1:
        raise ValueError("missing process arguments")
    start = struct.calcsize("i")
    end = raw.index(b"\0", start)
    executable = os.fsdecode(raw[start:end])
    offset = end + 1
    while offset < len(raw) and raw[offset] == 0:
        offset += 1
    fields = raw[offset:].split(b"\0", argc)
    if len(fields) != argc + 1:
        raise ValueError("incomplete process arguments")
    return executable, fields[:-1], fields[-1].split(b"\0")


def environment(pid, strict=False):
    try:
        if sys.platform == "linux":
            return Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        if sys.platform == "darwin":
            return darwin_process_args(pid)[2]
    except (OSError, ValueError, IndexError, struct.error):
        if strict and not process_gone(pid):
            raise RuntimeError(f"cannot establish worker scope for live process {pid}")
        return []
    raise RuntimeError(f"unsupported process ownership platform: {sys.platform}")


def executable_and_args(pid):
    if sys.platform == "darwin":
        executable, args, _ = darwin_process_args(pid)
        return Path(executable).name, args
    directory = Path("/proc") / str(pid)
    return ((directory / "comm").read_text().strip(),
            (directory / "cmdline").read_bytes().split(b"\0"))


def snapshot():
    probe = subprocess.Popen(["ps", "-axo", "pid=,ppid=,uid=,stat=,lstart="],
                             stdout=subprocess.PIPE, text=True)
    rows = probe.communicate()[0]
    if probe.returncode:
        raise RuntimeError("cannot snapshot worker processes")
    return {int(p): (int(parent), stamp) for p, parent, uid, state, stamp in
            (line.split(None, 4) for line in rows.splitlines())
            if int(uid) == os.getuid() and int(p) != probe.pid and not state.startswith("Z")}


def process_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def descendants(rows, roots):
    selected = set(roots)
    while True:
        expanded = selected | {pid for pid, (parent, _) in rows.items() if parent in selected}
        if expanded == selected:
            return selected
        selected = expanded


def owned(scope, root=None, rows=None, strict=False, key=KEY):
    if rows is None:
        rows = snapshot()
    # A process-event runner (bin/fm-procevent.sh isolate_process) leads its own
    # group and is owned by its registration, which outlives the worker that
    # armed it: a board listener must survive its owner's exit, park or relaunch.
    exempt_roots = set()
    selected = set()
    marker = key + os.fsencode(scope) if scope is not None else None
    for pid in rows:
        fields = environment(pid, strict=True) if strict else environment(pid)
        if f"FM_PROCEVENT_RUNNER_GROUP={pid}".encode() in fields:
            exempt_roots.add(pid)
        if marker in fields:
            selected.add(pid)
    exempt = descendants(rows, exempt_roots)
    if root is not None:
        selected.add(root)
    rows = {pid: row for pid, row in rows.items() if pid not in exempt}
    selected = descendants(rows, selected - exempt)
    return {pid: rows[pid][1] for pid in selected if pid in rows and pid != os.getpid()}


def live_scopes():
    """Return the scopes that a live process of this user still carries.

    One snapshot answers every scope; a process-event runner's group is exempt
    as in owned(), so a scope absent here is one park-gone would call gone.
    """
    rows = snapshot()
    exempt_roots, carried = set(), {}
    for pid in rows:
        fields = environment(pid)
        if f"FM_PROCEVENT_RUNNER_GROUP={pid}".encode() in fields:
            exempt_roots.add(pid)
        for field in fields:
            if field.startswith(KEY):
                carried[pid] = os.fsdecode(field[len(KEY):])
    exempt = descendants(rows, exempt_roots)
    return {scope for pid, scope in carried.items() if pid not in exempt}


def signal_members(members, sig, rows):
    for pid, stamp in members.items():
        if pid in rows and rows[pid][1] == stamp:
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass


def stop_test_runners(members, rows):
    """Give owned test runners time to close their suites and remote attachments."""
    runners = set()
    for pid, stamp in members.items():
        if pid not in rows or rows[pid][1] != stamp:
            continue
        try:
            executable, args = executable_and_args(pid)
        except (OSError, ValueError, IndexError, struct.error):
            continue
        if executable not in ("bash", "fm-test-run.sh"):
            continue
        for arg in args[1:]:
            if arg == b"-c":
                break
            if not arg.startswith(b"-"):
                if os.path.basename(arg) == b"fm-test-run.sh":
                    runners.add(pid)
                break
    # Forked bash workers have the same argv. The outer runner owns cleanup.
    targets = {pid: members[pid] for pid in runners
               if not any(pid in descendants(rows, {other}) for other in runners - {pid})}
    if not targets:
        return
    signal_members(targets, signal.SIGTERM, snapshot())
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        current = snapshot()
        if not any(pid in current and current[pid][1] == stamp for pid, stamp in targets.items()):
            return
        time.sleep(0.2)


def cleanup(scope, root=None, *, key=KEY, stop_tests=False, root_identity=None):
    # Keep descendants captured before TERM even if a parent exits first.
    current = snapshot()
    _, root_stamp = current.get(root, (None, None))
    if root_identity is not None and root_stamp != root_identity:
        root = None
        root_stamp = None
    tracked = owned(scope, root, current, key=key)
    if stop_tests:
        stop_test_runners(tracked, current)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + (2 if sig == signal.SIGTERM else 1)
        signalled = set()
        while True:
            current = snapshot()
            tracked = {p: s for p, s in tracked.items() if p in current and current[p][1] == s}
            live_root = root if current.get(root, (None, None))[1] == root_stamp else None
            tracked.update(owned(scope, live_root, current, key=key))
            if not tracked:
                return
            targets = {p: s for p, s in tracked.items() if (p, s) not in signalled}
            signal_members(targets, sig, current)
            signalled.update(targets.items())
            if time.monotonic() >= deadline:
                break
            time.sleep(0.1)
    raise RuntimeError(f"owned processes still alive: {sorted(tracked)}")


def enable_subreaper():
    if sys.platform == "linux":
        if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0):
            raise OSError(ctypes.get_errno(), "cannot enable child subreaper")
    elif sys.platform != "darwin":
        raise RuntimeError(f"unsupported process ownership platform: {sys.platform}")


def liveness_enabled(scope, home, config):
    path, _ = scope.rsplit(":", 1)
    home = Path(home) if home else Path(path).parent.parent
    config = Path(config) if config else home / "config"
    if not (config / "fleet-ledger").exists():
        return False
    try:
        meta = dict(line.split("=", 1) for line in Path(path + ".meta").read_text().splitlines() if "=" in line)
    except OSError:
        return False
    return meta.get("process_scope") == scope


def record_liveness(scope, state, started):
    from fm_fleet_liveness import stage as stage_liveness

    try:
        stage_liveness(scope, state, started)
    except (OSError, ValueError):
        # The agent owns this terminal. Capture recovers staged records
        # without writing in its composer or waiting here on the ledger.
        pass


def govern_session(scope, pid, home=None):
    """Count the agent session in the machine's resource governor pool
    (bin/fm_governor.py) so heavy work is admitted against it; never pause it.
    Returns the unit's lock, held for the session's life, or None."""
    if os.environ.get("FM_USAGE_PROFILE") == "off":
        return None
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    try:
        import fm_governor

        cli = fm_governor.installed_cli(home)
        governor = fm_governor.installed_module(cli) if cli is not None else vars(fm_governor)
        if governor["profile_source"]()[0] is None:
            return None
        _unit, lock = governor["register"]("session", pid, owner=Path(scope.rsplit(":", 1)[0]).name)
        return lock
    except (OSError, ValueError, ImportError) as error:
        print(f"firstmate governor: session not counted: {error}", file=sys.stderr)
        return None


def run(scope, command, home=None, config=None):
    enable_subreaper()
    if sys.platform == "linux":
        if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
            try:
                bus = subprocess.run(["dbus-daemon", "--session", "--fork", "--print-address=1"],
                                     capture_output=True, text=True, timeout=10)
                if bus.returncode == 0 and bus.stdout.strip():
                    os.environ["DBUS_SESSION_BUS_ADDRESS"] = bus.stdout.strip()
            except (OSError, subprocess.TimeoutExpired):
                pass
    # Terminal SIGINT belongs to the interactive harness; HUP/TERM close scope.
    signal.signal(signal.SIGINT, lambda *_: None)
    def stop(sig, _frame):
        raise SystemExit(128 + sig)
    signal.signal(signal.SIGHUP, stop)
    signal.signal(signal.SIGTERM, stop)
    # Workers yield the CPU to the captain's interactive use of the machine
    # (9 Nov 2026: tests and backfills made the desktop sluggish for days).
    # FM_WORKER_NICE=0 keeps normal priority; children inherit it.
    try:
        os.nice(int(os.environ.get("FM_WORKER_NICE", "10")))
    except (OSError, ValueError):
        pass
    started = None
    governed = None
    try:
        prefix = []
        # Terminal servers can start a new worker outside the watcher's
        # process tree. Apply this home's reserve inside the owned wrapper.
        if config and (Path(config) / "desktop-reserve").is_file():
            try:
                import fm_background
                prefix = fm_background.apply(fm_background.setting(config), adjust_priority=False)
            except ImportError:
                pass
        child = subprocess.Popen(prefix + ["/bin/sh", "-c", command])
        governed = govern_session(scope, child.pid, home)
        if liveness_enabled(scope, home, config):
            started = time.time_ns()
            record_liveness(scope, "alive", started)
        # Reap every child that exits, including orphans reparented to this
        # subreaper, until the worker's own shell returns.
        while True:
            pid, status = os.waitpid(-1, 0)
            if pid == child.pid:
                child.returncode = os.waitstatus_to_exitcode(status)
                return child.returncode
    finally:
        # Do not interrupt cleanup a second time while terminal teardown runs.
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        cleanup(scope, os.getpid())
        if governed is not None:
            governed.close()
        if started is not None:
            record_liveness(scope, "dead", started)
        if sys.platform == "linux":
            try:
                while os.waitpid(-1, os.WNOHANG)[0]:
                    pass
            except ChildProcessError:
                pass


def proportional_kb(pid, rss_kb):
    """Linux PSS of one process, else its resident size."""
    try:
        with open(f"/proc/{pid}/smaps_rollup") as handle:
            for line in handle:
                if line.startswith("Pss:"):
                    return int(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    return rss_kb


def usage(state):
    """Yield (scope, task, meta, procs, zombies, rss_kb, {pid: rss_kb}) for each live scope under STATE."""
    probe = subprocess.run(["ps", "-axo", "pid=,ppid=,uid=,stat=,rss="], capture_output=True, text=True, check=True)
    rows = {}
    for line in probe.stdout.splitlines():
        pid, parent, uid, stat, rss = line.split()[:5]
        if int(uid) == os.getuid():
            rows[int(pid)] = (int(parent), stat, int(rss))
    prefix = os.fsencode(str(Path(state).resolve())) + b"/"
    scopes = {}
    for pid, (_, stat, _) in rows.items():
        if stat.startswith("Z"):
            continue
        for item in environment(pid):
            if item.startswith(KEY + prefix):
                scopes.setdefault(item[len(KEY):].decode(errors="replace"), set()).add(pid)
    for scope, members in sorted(scopes.items()):
        while True:  # children that cleared their environment still belong
            grown = members | {pid for pid, (parent, stat, _) in rows.items() if parent in members and not stat.startswith("Z")}
            if grown == members:
                break
            members = grown
        task = scope.rsplit(":", 1)[0].rsplit("/", 1)[-1]
        path = Path(state) / f"{task}.meta"
        meta = {}
        if path.is_file():
            meta = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
        zombies = sum(1 for parent, stat, _ in rows.values() if stat.startswith("Z") and parent in members)
        yield scope, task, meta, len(members), zombies, sum(rows[pid][2] for pid in members), {pid: rows[pid][2] for pid in members}


def sample(state):
    for _, task, meta, procs, zombies, rss_kb, _ in usage(state):
        subprocess.run(["bash", str(Path(__file__).resolve().parent / "fm-diag.sh"), "emit", "worker.procs", f"task={task}",
                        f"harness={meta.get('harness', '')}", f"procs={procs}", f"zombies={zombies}", f"rss_mb={rss_kb // 1024}"],
                       stdin=subprocess.DEVNULL, timeout=10)
    return 0


def footprint(state):
    for scope, task, meta, _, _, _, members in usage(state):
        if meta.get("process_scope") == scope:
            print(task, sum(proportional_kb(pid, rss) for pid, rss in members.items()))
    return 0


def private_codex_tree(state, task, meta, launcher, members, rows, processes):
    """Prove the server and TUI belong to one task's private activity adapter."""
    arguments = processes[launcher][1]
    script = os.fsencode(Path(__file__).resolve().with_name('fm-codex-activity.py'))
    gen = meta['busy_gen']
    anchor = [script, b'launch', os.fsencode(state), os.fsencode(task), os.fsencode(gen)]
    if not any(arguments[i:i + len(anchor)] == anchor for i in range(len(arguments))):
        return set()
    owner = json.loads((state / f'{task}.codex-owner.{gen}.json').read_text())
    if (owner.get('gen') != gen or owner.get('workspace') != meta.get('worktree')
            or not owner.get('endpoint') or owner.get('source') != 'vscode'):
        return set()
    endpoint = Path(owner['endpoint'])
    server = owner['pid']
    children = {pid for pid in members if rows[pid][0] == launcher}
    if len(children) != 2 or server not in children:
        return set()
    client, = children - {server}
    for pid, flag in ((client, b'--remote'), (server, b'--listen')):
        name, args = processes[pid]
        if name != 'codex' or flag not in args or args.index(flag) + 1 >= len(args):
            return set()
        uri = os.fsdecode(args[args.index(flag) + 1])
        # Codex may shorten a long AF_UNIX name with a link to its socket.
        if not uri.startswith('unix:///') or Path(uri[7:]).resolve(strict=True) != endpoint:
            return set()
    return children


def desktop_helper(state, task, meta, agent, pid, arguments):
    """Identify a bundled, argument-free tool host of this exact Codex worker."""
    if not arguments:
        return False
    args = list(arguments)
    if sys.platform == 'linux' and args[-1] == b'':
        args.pop()
    if not args or args[1:] not in ([], [b'--require-browser-access']):
        return False
    roots = {
        'linux': ('/usr/lib/chatgpt/resources',),
        'darwin': ('/Applications/ChatGPT.app/Contents/Resources',
                   '/Applications/Codex.app/Contents/Resources'),
    }
    tool = Path(os.fsdecode(args[0]))
    if tool not in [Path(root) / 'cua_node/bin/node_repl' for root in roots.get(sys.platform, ())]:
        return False
    generation = meta.get('busy_gen')
    if not generation or '/' in generation or not meta.get('worktree'):
        return False
    receipt = state / f'{task}.codex-owner.{generation}.json'
    if receipt.is_symlink() or not receipt.is_file():
        return False
    binding = json.loads(receipt.read_bytes())
    if (not isinstance(binding, dict) or binding.get('gen') != generation
            or binding.get('pid') != agent or binding.get('workspace') != meta['worktree']
            or not binding.get('executable')):
        return False
    from fm_codex_process import native_image, worker_identity
    info = tool.stat()
    return (info.st_uid == 0 and not info.st_mode & 0o022
            and tool.resolve(strict=True) == tool and native_image(pid).samefile(tool)
            and native_image(agent).samefile(binding['executable'])
            and worker_identity(agent) == binding.get('identity'))


def park_safe(path, gone=False, strict=False):
    """Return success only for a verified idle worker process tree."""
    if sys.platform not in ('linux', 'darwin'):
        return 2
    try:
        path = Path(path)
        meta = dict(line.split('=', 1) for line in path.read_text().splitlines() if '=' in line)
        scope = meta['process_scope']
        if scope != f"{path.parent.resolve()}/{path.stem}:{meta['spawn_gen']}":
            return 2
        # Judge one snapshot: a tree that keeps changing (a leftover test that
        # starts short commands) never matched a second one, so every check
        # was unverified and the idle pane was never released. The processes
        # the verdict rests on are rechecked against a later snapshot below.
        rows = snapshot()
        members = owned(scope, rows=rows, strict=strict and sys.platform == 'darwin')
        if gone:
            return 1 if members else 0
        processes = {}
        for pid in members:
            try:
                processes[pid] = executable_and_args(pid)
            except OSError:
                if not process_gone(pid):
                    raise
                processes[pid] = ('', [])  # exited since the snapshot
        wrappers = []
        for pid, (_, args) in processes.items():
            if any(arg.endswith(b'/fm-worker-processes.py') for arg in args) and b'run' in args and os.fsencode(scope) in args:
                wrappers.append(pid)
        if len(wrappers) != 1:
            return 2
        wrapper = wrappers[0]
        children = lambda pid: [p for p in members if rows[p][0] == pid]
        family = subprocess.run(
            ['bash', '-c', '. "$1"; fm_control_harness_family "$2"', '_',
             str(Path(__file__).resolve().parent / 'fm-control-lib.sh'), meta.get('harness', '')],
            capture_output=True, text=True, timeout=10)
        if family.returncode:
            return 2
        harness = family.stdout
        if harness not in ('codex', 'claude'):
            return 1
        # The wrapper's own shell runs exactly the agent.
        launches = []
        for shell in children(wrapper):
            agents = children(shell)
            if processes[shell][0] not in ('sh', 'bash') or len(agents) != 1:
                continue
            runner = agents[0]
            if processes[runner][0] == harness:
                runtime = {runner}
            elif harness == 'codex':
                runtime = private_codex_tree(path.parent, path.stem, meta, runner, members, rows, processes)
            else:
                runtime = set()
            if runtime:
                launches.append((shell, runner, runtime))
        if len(launches) != 1:
            return 1
        shell, runner, runtime = launches[0]
        allowed = {wrapper, shell, runner} | runtime
        # Native desktops also attach tool hosts to the Codex process. The
        # caller verifies an idle turn separately. A child or an unrecognized
        # helper must keep the tree open even when the turn has ended.
        helpers = {}
        for agent in runtime:
            for pid in children(agent):
                if harness != 'codex' or children(pid):
                    return 1
                name, arguments = processes[pid]
                if name == 'node_repl':
                    if not desktop_helper(path.parent, path.stem, meta, agent, pid, arguments):
                        return 1
                    helpers[pid] = agent
                elif name != 'codex-code-mode':
                    return 1
                allowed.add(pid)
        scoped = {pid: rows[pid] for pid in members}
        attached = descendants(scoped, {shell})
        if attached - allowed:
            return 1
        # A process orphaned to the wrapper (Linux subreaper) or to init
        # (macOS) outlived the command that started it. Callers park only a
        # completed turn with no [wait-pid=] wait, and the worker contract
        # declares its own background work as such a wait, so these are
        # leftovers, such as a browser bridge, and parking closes them.
        # A scoped process under any other live parent is still work.
        orphans = {pid for pid in members if pid not in attached and rows[pid][0] in (wrapper, 1)}
        if set(members) != {wrapper} | attached | descendants(scoped, orphans):
            return 1
        later = snapshot()
        if helpers:
            if any(parent in runtime | set(helpers) and pid not in allowed
                   for pid, (parent, _) in later.items()):
                return 1
            if any(later.get(pid) != rows[pid] or executable_and_args(pid) != processes[pid]
                   or not desktop_helper(path.parent, path.stem, meta, agent, pid, processes[pid][1])
                   for pid, agent in helpers.items()):
                return 2
        return 0 if all(later.get(pid, (0, None))[1] == rows[pid][1] for pid in allowed | attached) else 2
    except (OSError, KeyError, ValueError, RuntimeError, TypeError, struct.error,
            ImportError, subprocess.SubprocessError):
        return 2


def owns(path, pid):
    """Tell whether PID belongs to the task's own process scope."""
    try:
        path = Path(path)
        meta = dict(line.split('=', 1) for line in path.read_text().splitlines() if '=' in line)
        scope = meta['process_scope']
        if scope != f"{path.parent.resolve()}/{path.stem}:{meta['spawn_gen']}":
            return 2
        return 0 if int(pid) in owned(scope) else 1
    except (OSError, KeyError, ValueError, RuntimeError):
        return 2


def main():
    if len(sys.argv) == 4 and sys.argv[1] == 'owns':
        return owns(sys.argv[2], sys.argv[3])
    if len(sys.argv) == 3 and sys.argv[1] == 'park-safe':
        return park_safe(sys.argv[2])
    if len(sys.argv) == 3 and sys.argv[1] in ('park-gone', 'archive-gone'):
        return park_safe(sys.argv[2], gone=True, strict=sys.argv[1] == 'archive-gone')
    if len(sys.argv) == 3 and sys.argv[1] == "sample":
        return sample(sys.argv[2])
    if len(sys.argv) == 3 and sys.argv[1] == "footprint":
        return footprint(sys.argv[2])
    if len(sys.argv) in (4, 6) and sys.argv[1] == "run":
        scope = sys.argv[2]
        if os.environ.get(KEY[:-1].decode()) != scope:
            raise RuntimeError("worker scope missing from launch environment")
        return run(scope, *sys.argv[3:])
    if (sys.argv[1:2] == ["cleanup-meta"]
            and (len(sys.argv) == 3 or sys.argv[3:] == ["--stop-tests"])):
        path = Path(sys.argv[2])
        meta = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
        scope = meta.get("process_scope")
        if scope:
            if scope != f"{path.parent.resolve()}/{path.stem}:{meta.get('spawn_gen', '')}":
                raise RuntimeError("worker scope does not match task metadata")
            cleanup(scope, stop_tests=len(sys.argv) == 4)
        return 0
    raise SystemExit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
