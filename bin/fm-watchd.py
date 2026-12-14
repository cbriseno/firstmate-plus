#!/usr/bin/env python3
"""Resident Firstmate watcher, stage 1: a read-only shadow.

Usage (each command may also be spelled --mode, --shadow, --shadow-report):
  fm-watchd.py mode
  fm-watchd.py shadow [--until EPOCH] [--tolerance SECONDS] [--fs inotify|kqueue|scan]
                      [--log PATH] [--log-max-bytes N] [--nice N]
  fm-watchd.py shadow-report [--since ISO] [--json] [--log PATH]
  fm-watchd.py log-path

Common options: --home, --state, --config, --data (defaults: FM_HOME, then
FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE and FM_DATA_OVERRIDE, as the Bash
watcher resolves them).

`shadow` observes the home through one file-change adapter and computes when
the resident would start each watcher producer, then compares that with the
rows the running Bash watcher writes. It writes nothing under the home,
takes no lock, starts no process and never talks to herdr or tmux. Its only
output is a size-capped JSONL log in the machine's diagnostics folder, one
file per home. It runs only when started explicitly; config/watchd is not
consulted for it in stage 1 and nothing starts it automatically.

`mode` prints the configured resident mode from config/watchd (off, shadow,
producers, signals, delivery). A missing value is off; an unknown one is off
with a one-line warning on stderr.

`shadow-report` aggregates the log into the stage-1 exit verdict.
"""

import argparse
import hashlib
import json
import os
import select
import signal
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import fm_watchd_fs as fs  # noqa: E402
import fm_watchd_shadow as shadow  # noqa: E402
import fm_watchd_triggers as triggers  # noqa: E402

MODES = ("off", "shadow", "producers", "signals", "delivery")
DEFAULT_LOG_BYTES = 5 * 1024 * 1024


def repo_home():
    return os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def resolve(args, env):
    """Home folders; an explicit --home ignores the inherited *_OVERRIDE values."""
    home = os.path.abspath(args.home or env.get("FM_HOME") or repo_home())
    inherited = {} if args.home else env
    state = args.state or inherited.get("FM_STATE_OVERRIDE") or os.path.join(home, "state")
    config = args.config or inherited.get("FM_CONFIG_OVERRIDE") or os.path.join(home, "config")
    data = args.data or inherited.get("FM_DATA_OVERRIDE") or os.path.join(home, "data")
    lavish = env.get("LAVISH_AXI_STATE_DIR") or os.path.join(os.path.expanduser("~"), ".lavish-axi")
    return {"home": home, "state": os.path.abspath(state), "config": os.path.abspath(config),
            "data": os.path.abspath(data), "lavish": os.path.abspath(lavish)}


def diag_root(env, platform=None):
    """The machine's Firstmate diagnostics folder, as bin/fm-diag.sh resolves it."""
    platform = platform or sys.platform
    if env.get("FM_DIAGNOSTICS_HOME"):
        return os.path.join(env["FM_DIAGNOSTICS_HOME"], "firstmate")
    user = os.path.expanduser("~")
    if platform == "darwin":
        return os.path.join(user, "Library", "Logs", "Firstmate", "Diagnostics", "firstmate")
    state = env.get("XDG_STATE_HOME") or os.path.join(user, ".local", "state")
    return os.path.join(state, "firstmate", "diagnostics", "firstmate")


def default_log(home, env):
    """One shadow log per home: the diagnostics folder is per machine."""
    digest = hashlib.sha256(os.fsencode(os.path.realpath(home))).hexdigest()[:12]
    return os.path.join(diag_root(env), "watchd-shadow.%s.jsonl" % digest)


def configured_mode(config, warn=sys.stderr):
    try:
        with open(os.path.join(config, "watchd"), encoding="utf-8", errors="replace") as stream:
            value = stream.readline().strip()
    except OSError:
        return "off"
    if not value:
        return "off"
    if value not in MODES:
        warn.write("fm-watchd: unknown config/watchd value %r; using off\n" % value)
        return "off"
    return value


def roots_for(paths):
    return {"state": paths["state"], "config": paths["config"], "data": paths["data"],
            "home": paths["home"], "lavish": paths["lavish"]}


def seed_index(index, adapter):
    """Record every declared entry's identity before the first event.

    The adapter listed each directory when it joined the plan; those
    identities seed the index without a second pass over the tree.
    """
    count = 0
    listings = getattr(adapter.tree, "listings", {})
    for spec in list(adapter.tree.specs.values()):
        listing = listings.get(spec.path)
        if listing is None:
            listing = fs.list_entries(spec)
        for name, ident in listing.items():
            if spec.interest(name):
                index.seed(os.path.join(spec.path, name), ident)
                count += 1
    return count


def pump(adapter, engine, specs):
    """Feed the adapter's changes to the engine; return the adapter to keep.

    An inotify watch-limit overflow (a change with a folder but no name)
    switches to the bounded scan of the declared entries: no silent loss.
    """
    for dirpath, name, kind in adapter.read():
        if kind == "overflow" and dirpath and adapter.name == "inotify":
            adapter.close()
            adapter = fs.ScanAdapter(specs)
            engine.adapter_name = adapter.name
            engine.emit("adapter-fallback", why="inotify watch limit at %s" % dirpath)
        engine.handle(dirpath, name, kind)
    return adapter


class Stop(object):
    def __init__(self):
        self.requested = None
        self.read_fd, self.write_fd = os.pipe()
        for fd in (self.read_fd, self.write_fd):
            os.set_blocking(fd, False)
        signal.set_wakeup_fd(self.write_fd)
        for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(signum, self.handler)

    def handler(self, signum, _frame):
        self.requested = signal.Signals(signum).name

    def drain(self):
        try:
            while os.read(self.read_fd, 512):
                pass
        except (BlockingIOError, InterruptedError):
            pass


def run_shadow(args, env):
    paths = resolve(args, env)
    if not os.path.isdir(paths["state"]):
        sys.stderr.write("fm-watchd: no state folder at %s\n" % paths["state"])
        return 2
    if args.nice:
        try:
            os.nice(args.nice)
        except OSError:
            pass
    # Catch a stop before the first scan: seeding a large home takes a while.
    stop = Stop()
    plist = triggers.producers(env)
    tmap = triggers.Map(plist)
    roots = roots_for(paths)
    specs = triggers.dir_specs(roots, tmap.input_patterns(), fs.DirSpec)
    adapter, reasons = fs.open_adapter(specs, forced=args.fs)
    log = shadow.LogWriter(args.log or default_log(paths["home"], env), args.log_max_bytes)
    engine = shadow.Shadow(roots, plist=plist, env=env, log=log, tolerance=args.tolerance,
                           adapter_name=adapter.name)
    for reason in reasons:
        engine.emit("adapter-fallback", why=reason)
    engine.emit("seeded", entries=seed_index(engine.index, adapter),
                directories=len(adapter.tree.specs), pid=os.getpid())
    until = args.until
    try:
        while stop.requested is None:
            now = time.time()
            if until is not None and now >= until:
                stop.requested = "until"
                break
            waits = [w for w in (adapter.timeout(), engine.timeout()) if w is not None]
            if until is not None:
                waits.append(max(0.0, until - now))
            fds = [stop.read_fd]
            if adapter.fileno() is not None:
                fds.append(adapter.fileno())
            try:
                ready, _w, _x = select.select(fds, [], [], min(waits) if waits else None)
            except InterruptedError:
                ready = []
            if stop.read_fd in ready:
                stop.drain()
            adapter = pump(adapter, engine, specs)
            engine.tick()
    finally:
        engine.summary(time.time(), final=True)
        engine.emit("stop", why=stop.requested or "error")
        adapter.close()
    return 0


def run_report(args, env):
    paths = resolve(args, env)
    path = args.log or default_log(paths["home"], env)
    data = shadow.report(shadow.read_records(path, args.since), args.minimum_events)
    data["log"] = path
    if args.json:
        print(json.dumps(data, sort_keys=True))
    else:
        print("log: %s" % path)
        print(shadow.format_report(data))
    return 0


def parser():
    top = argparse.ArgumentParser(prog="fm-watchd.py", description=__doc__.split("\n\n")[0])
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--home")
    common.add_argument("--state")
    common.add_argument("--config")
    common.add_argument("--data")
    common.add_argument("--log")
    sub = top.add_subparsers(dest="command")
    sub.required = True
    sub.add_parser("mode", parents=[common])
    sub.add_parser("log-path", parents=[common])
    run = sub.add_parser("shadow", parents=[common])
    run.add_argument("--until", type=float)
    run.add_argument("--tolerance", type=float, default=30.0)
    run.add_argument("--fs", choices=("inotify", "kqueue", "scan"))
    run.add_argument("--log-max-bytes", type=int, default=DEFAULT_LOG_BYTES)
    run.add_argument("--nice", type=int, default=10)
    rep = sub.add_parser("shadow-report", parents=[common])
    rep.add_argument("--since")
    rep.add_argument("--json", action="store_true")
    rep.add_argument("--minimum-events", type=int, default=1)
    return top


def main(argv=None, env=None):
    env = os.environ if env is None else env
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] in ("--mode", "--shadow", "--shadow-report", "--log-path"):
        argv[0] = argv[0][2:]
    args = parser().parse_args(argv)
    if args.command == "mode":
        print(configured_mode(resolve(args, env)["config"]))
        return 0
    if args.command == "log-path":
        print(args.log or default_log(resolve(args, env)["home"], env))
        return 0
    if args.command == "shadow":
        return run_shadow(args, env)
    return run_report(args, env)


if __name__ == "__main__":
    sys.exit(main())
