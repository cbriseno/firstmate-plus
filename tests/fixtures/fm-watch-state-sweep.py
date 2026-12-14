"""Exercise the ordinary watcher with a dirty installation-sized state directory."""

import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import time

ROOT, CASE = map(Path, sys.argv[1:3])
PLATFORM = sys.argv[3]
STATE = CASE / "state"
INBOX = STATE / "procevent-inbox"
NOW = time.time()
OLD = NOW - 2 * 86400
WINDOW_PREFIXES = (
    "hash", "count", "stale", "stale-since", "churn-since", "paused",
    "paused-rechecked", "paused-resurfaced", "paused-resumed", "dead-reported",
    "wedge-escalations", "wedge-permanent", "wedge-terminal-queued",
    "wedge-rollback-failed", "writing-since", "writing-resurfaced",
    "validating-since", "validating-resurfaced", "waiting-resurfaced",
    "guard-deferrals",
)
TEMP_PREFIXES = (
    "inactive-outcome-reconcile", "watch-arm-output", "status-presentation.prepared",
    "claude-autoarm-output", "watcher-down.tmp", "status-presentation-cursor.tmp",
)


def put(name, contents="", mtime=NOW):
    path = STATE / name
    path.write_text(contents)
    os.utime(path, (mtime, mtime))
    return path


def receipt(key):
    return ".seen-procevent-" + key.encode().hex()


def run_round(env, number):
    put(".worker-obligations-scan", mtime=OLD)
    put(".last-check", mtime=time.time())
    put(".pane-observed", mtime=time.time())
    output = CASE / f"watch-{number}.log"
    with output.open("w") as log:
        start = time.monotonic()
        watcher = subprocess.Popen(["bash", str(ROOT / "bin/fm-watch.sh")],
                                   env=env, stdout=log, stderr=log)
        try:
            # The receipt belongs to the whole poll, including startup and
            # unrelated checks whose wall time depends on host load.
            for _ in range(600):
                beat = STATE / ".last-watcher-beat"
                if beat.exists() and beat.read_text().startswith(f"{watcher.pid}:"):
                    print(f"{PLATFORM} vuelta {number}: {time.monotonic()-start:.3f} s")
                    return
                if watcher.poll() is not None:
                    break
                time.sleep(0.1)
            elapsed = time.monotonic() - start
            raise AssertionError(f"the watcher did not complete a poll after {elapsed:.1f} s: {output.read_text()}")
        finally:
            watcher.terminate()
            watcher.wait(timeout=10)


def assert_present(names):
    missing = [name for name in names if not os.path.lexists(STATE / name)]
    assert not missing, f"active or unrelated state was removed: {missing[:10]}"


def assert_absent(names):
    retained = [name for name in names if os.path.lexists(STATE / name)]
    assert not retained, f"{len(retained)} residues survived: {retained[:10]}"


def main():
    INBOX.mkdir()
    home = CASE / "home"
    (home / "data").mkdir(parents=True)
    # BSD and procps both supply elapsed time; exercise day and sub-hour
    # records without requiring a sleeping process to have run for days.
    real_ps = shlex.quote(shutil.which("ps"))
    short_age = "07:59" if PLATFORM == "macos" else "00:07:59"
    ps = CASE / "fakebin/ps"
    ps.write_text(f"""#!/bin/sh
if [ "$1 $2 $3 $4" = '-A -ww -o etime=' ]; then
  printf '%s\n' '3-00:00:00 /bin/bash /fixture/fm-watch-arm.sh' \
    '{short_age} /bin/bash /fixture/fm-claude-stop-autoarm.sh'
  exit 0
fi
exec {real_ps} "$@"
""")
    ps.chmod(0o755)
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(STATE),
               FM_CONFIG_OVERRIDE=str(home / "config"), FM_DATA_OVERRIDE=str(home / "data"),
               PATH=f"{CASE / 'fakebin'}:{os.environ['PATH']}",
               FM_DIAGNOSTICS="0", FM_CHECK_INTERVAL="300", FM_HEARTBEAT="999999",
               FM_POLL="0.2")

    put("worker.meta", "backend=herdr\nwindow=default:w1:p2\nspawn_gen=live\n")
    put("worker.parked", "window=default:w1:p2\npark_phase=parked\n")
    put("legacy.meta", "window=fm:live/2.3\n")
    put("legacy.parked", "window=fm:recorded\npark_phase=parked\n")
    stale = [f".{prefix}-default_w0_p1" for prefix in WINDOW_PREFIXES]
    live = [f".{prefix}-default_w1_p2" for prefix in WINDOW_PREFIXES
            if prefix != "paused-resumed"]
    keep = live + [".hash-fm_live_2_3", ".hash-fm_recorded"]

    for result in ("handled.1.result", "handled.1.handled", "pending.1.result"):
        put(f"procevent-inbox/{result}")
    stale += [receipt(f"procevent:{key}") for key in
              ("handled:1", "gone:2", "gone:stranded:old", "gone:launch-failed:old",
               "gone:unattended:old:1")]
    queued = ["procevent:queued:unattended:current", "procevent:queued:1"]
    keep += [receipt(key) for key in ["procevent:pending:1", *queued]]
    put(".wake-queue", "".join(f"{int(NOW)}\t{i}\tcheck\t{key}\tcheck: fixture\n"
                               for i, key in enumerate(queued, 1)))

    # A still-running legacy writer can own a day-old arm output. An older
    # legacy output predates it and can be retired. New files carry a PID.
    for prefix in TEMP_PREFIXES:
        suffix = "2147483647" if prefix.endswith("cursor.tmp") else "Zab123"
        name = f".{prefix}.{suffix}"
        put(name, mtime=NOW - 4 * 86400)
        stale.append(name)
        if not prefix.endswith("cursor.tmp"):
            name = f".{prefix}.2147483647.Abc123"
            put(name, mtime=OLD)
            stale.append(name)
        suffix = str(os.getpid()) if prefix.endswith("cursor.tmp") else f"{os.getpid()}.Abc123"
        name = f".{prefix}.{suffix}"
        put(name, mtime=OLD)
        keep.append(name)
        suffix = "2147483646" if prefix.endswith("cursor.tmp") else "def456"
        name = f".{prefix}.{suffix}"
        put(name)
        keep.append(name)
    put(".watch-arm-output.Ghi789", mtime=OLD)
    keep.append(".watch-arm-output.Ghi789")
    # Same apparent families, different filesystem types or ownership.
    for name in (".count-obsolete.lock.owner.123", ".hash-nonfile"):
        (STATE / name).mkdir()
        keep.append(name)
    put("unrelated", mtime=OLD)
    (STATE / ".count-link").symlink_to(STATE / "unrelated")
    keep += [".count-link", "unrelated"]

    stale += [receipt(f"procevent:old-{i}:1") for i in range(2100)]
    stale += [f".{prefix}-default_obsolete_{i}" for i in range(1000)
              for prefix in ("hash", "count", "paused")]
    for name in stale + keep:
        if not os.path.lexists(STATE / name):
            put(name)
    for i in range(2400):
        put(f"unrelated-{i}")
    print(f"{PLATFORM} entradas iniciales: {len(list(STATE.iterdir()))}")
    run_round(env, 1)
    assert_present(keep)
    assert_absent(stale)

    put("worker.meta", "backend=herdr\nwindow=default:w2:p2\nspawn_gen=next\n")
    put("worker.parked", "window=default:w2:p2\npark_phase=parked\n")
    put(".hash-default_w2_p2")
    # A result survives acknowledgement until its queue row is also retired.
    (STATE / ".wake-queue").unlink()
    put("procevent-inbox/pending.1.handled")
    put(".status-presentation.prepared.new001", mtime=OLD)
    run_round(env, 2)
    assert_present([".hash-default_w2_p2", ".count-obsolete.lock.owner.123"])
    assert_absent(live + [receipt("procevent:pending:1"), *(receipt(key) for key in queued),
                          ".status-presentation.prepared.new001"])


if __name__ == "__main__":
    main()
