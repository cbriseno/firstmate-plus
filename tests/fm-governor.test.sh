#!/usr/bin/env bash
# The resource governor derives its budget from hardware, the owner's measured
# use and one usage profile; it queues heavy work, lowers and pauses the work
# that causes contention, and never signals a process outside its pool.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-governor)
python3 -B - "$ROOT/bin/fm-governor.py" "$tmp" <<'PY' || fail "governor fixtures: a Python check failed (traceback above)"
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

cli, base = sys.argv[1], Path(sys.argv[2])
GIB = 1 << 30
case_number = [0]


def case(profile, hardware, sample):
    """A fresh isolated pool, profile and machine description."""
    case_number[0] += 1
    root = base / f"case{case_number[0]}"
    (root / "config").mkdir(parents=True)
    (root / "xdg").mkdir()
    fixture = root / "fixture.json"
    fixture.write_text(json.dumps({"hardware": hardware, "sample": sample}))
    env = dict(os.environ, FM_GOVERNOR_DIR=str(root / "pool"), FM_GOVERNOR_FIXTURE=str(fixture),
               FM_GOVERNOR_TIME_SCALE="0.1", FM_CONFIG_OVERRIDE=str(root / "config"),
               XDG_CONFIG_HOME=str(root / "xdg"))
    env.pop("FM_GOVERNOR_UNIT", None)
    env.pop("FM_TEST_PUBLISH", None)
    if profile is None:
        env.pop("FM_USAGE_PROFILE", None)
    else:
        env["FM_USAGE_PROFILE"] = profile
    return root, fixture, env


def calm(available_gib, outside=0.0, runnable=0.5, **extra):
    return dict({"outside": outside, "runnable": runnable, "available": available_gib * GIB,
                 "swapin": 0.0, "psi_some": None, "psi_full": None, "pressure_level": 1}, **extra)


def status(env):
    out = subprocess.run([sys.executable, "-B", cli, "status", "--json"], env=env, capture_output=True,
                         text=True, check=True).stdout
    return json.loads(out)


def active(env):
    return [unit for unit in status(env)["units"] if unit["state"] == "active"]


def wait_for(predicate, seconds=20, what="condition"):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}")


# A unit that keeps working: a third of a core in short bursts, so the
# governor never measures it idle.
WORK = """import sys, time
end = time.monotonic() + float(sys.argv[1])
while time.monotonic() < end:
    burst = time.monotonic() + 0.05
    while time.monotonic() < burst:
        pass
    time.sleep(0.1)
"""


def holders(env, count, seconds, kind="test", work=False):
    command = [sys.executable, "-c", WORK, str(seconds)] if work else ["sleep", str(seconds)]
    return [subprocess.Popen([sys.executable, "-B", cli, "run", kind, "--"] + command, env=env,
                             stderr=subprocess.DEVNULL) for _ in range(count)]


def stop(procs):
    for proc in procs:
        proc.terminate()
    for proc in procs:
        proc.wait(timeout=20)


sys.path.insert(0, str(Path(cli).parent))
import fm_governor as gov  # noqa: E402


def desktop_session_admission():
    """Registered sessions and unclaimed reservations share the pressure limit."""
    from unittest.mock import patch
    hw = dict(cores=4, memory=16 * GIB, swap=0)
    root, _, env = case("occasional", hw, calm(12))
    pool = Path(env["FM_GOVERNOR_DIR"])
    (pool / "units").mkdir(parents=True)
    flag = root / "config/desktop-reserve"
    sample = calm(12, outside=4, runnable=20)
    state = dict(at=time.time(), level="critical", sample=sample)

    def admit(name, kind="session", reserve=True):
        state["at"] = time.time()
        gov.write_json(pool / "state.json", state)
        return gov.admit(kind, owner=name, reserve=reserve)

    with patch.dict(os.environ, env), patch.object(gov, "processes", return_value={}), \
         patch.object(gov, "hardware_cached", return_value=hw):
        assert admit("first")[0]
        assert admit("normal", reserve=False)[0], "an unset desktop policy changed admission"
        flag.write_text("half\n")
        assert admit("first")[0], "a retry counted its own reservation"
        ok, reason, detail = admit("second")
        assert not ok and "CPU budget" in reason and detail["session_limit"] == 1, (ok, reason, detail)
        assert len(gov.units(pool)) == 1, "a deferred session took another place"
        assert admit("first", "replacement")[0], "a live replacement got stuck behind itself"
        flag.write_text("one\n")
        assert admit("second")[0] and not admit("third")[0]
        state.update(level="ok", sample=calm(12))
        assert admit("calm", reserve=False)[0], "a recovered host did not reopen"
        state.update(level="high", sample=sample)
        assert not admit("third", reserve=False)[0]
        for entry in gov.units(pool):
            gov.remove_unit(pool, entry["id"])
        flag.write_text("half\n")
        helper = dict(id="helper", kind="session", state="active", waiting=True)
        idle = dict(id="idle", kind="session", state="active", owner="another")
        sample["idle_units"] = ["idle"]
        with patch.object(gov, "units", return_value=[helper, idle]):
            assert admit("active", reserve=False)[0], "a slot waiter or an idle tree counted as new CPU work"
            sample["idle_units"] = []
            assert not admit("active", reserve=False)[0], "an active session vanished from the count"
        job = dict(id="job", kind="job", state="active", owner="build")
        suite = dict(id="suite", kind="test", state="active", parent="job", owner="build")
        state.update(level="critical", sample=sample)
        with patch.object(gov, "units", return_value=[job, suite]):
            ok, reason, detail = admit("other", reserve=False)
            assert not ok and detail["busy_jobs"] == 1, (reason, detail)
            assert admit("build", reserve=False)[0], "a task blocked its own handoff"
            assert admit("other", "replacement")[0], "an existing session could not be replaced"
            suite["paused"] = True
            assert admit("other", reserve=False)[0], "a paused leaf consumed the CPU allowance"
            suite["paused"] = False
            state.update(level="high")
            assert admit("other", reserve=False)[0], "an ordinary validation stalled admission after recovery"
        state.update(level="critical", sample=calm(0.2))
        assert not admit("first")[0], "the desktop limit overrode the memory veto"
    print("ok - desktop pressure limits new sessions and leaves retries, recovery and ordinary profiles intact")


desktop_session_admission()
if os.environ.get("FM_TEST_ONLY") == "desktop-sessions":
    sys.exit(0)


def slot_waiting_job():
    """A queued runner cannot be both a consumer and its own blocker."""
    from unittest.mock import patch
    import fm_test_slots as slots
    root, _, env = case("occasional", dict(cores=2, memory=8 * GIB), calm(6))
    pid = os.getpid()
    job = dict(id="job-fixture", kind="job", pid=pid, identity="birth", state="active")
    test = dict(id="test-fixture", kind="test", state="queued")
    table = {pid: (1, "", 0, 0, "birth")}
    (root / f"firstmate-testrun-{os.getuid()}-{pid}.root").write_text("copy")
    demand = root / (slots.prefix() + "run-cpu")
    demand.write_text(f"{pid} 1 1.0 0 0 616263\n")
    with patch.dict(os.environ, FM_TEST_LOCK_DIR=str(root)):
        observe = lambda: gov.slot_waiting_jobs([job, test], table, [])
        assert observe() == [], "ignored a stale demand file"
        with demand.open("r+") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            assert observe() == [job["id"]]
            wrapper = dict(job, pid=pid+1)
            wrapped = {pid+1: (1, "S", 0, 0, "birth"), pid: (pid+1, "S", 0, 0, "child")}
            assert gov.slot_waiting_jobs([wrapper, test], wrapped, []) == [job["id"]]
            wrapped[pid+2] = (pid+1, "R", 0, 0, "other")
            assert not gov.slot_waiting_jobs([wrapper, test], wrapped, []), "a busy sibling disappeared"
            del wrapped[pid+2]
            wrapped[pid+1] = (1, "R", 0, 0, "birth")
            assert not gov.slot_waiting_jobs([wrapper, test], wrapped, []), "a runnable parent disappeared"
            hardware = dict(cores=2, memory=8 * GIB)
            snapshot = calm(6)
            assert not gov.evaluate("occasional", [job, test], test, snapshot, {}, "high", hardware)[0]
            snapshot["idle_units"] = observe()
            assert gov.evaluate("occasional", [job, test], test, snapshot, {}, "high", hardware)[0]
            snapshot["available"] = 0
            assert not gov.evaluate("occasional", [job, test], test, snapshot, {}, "critical", hardware)[0]
            assert not gov.slot_waiting_jobs([job, test], {pid: (1, "", 0, 0, "other")}, [])
            assert not gov.slot_waiting_jobs([dict(job, paused=1), test], table, [])
            assert not gov.slot_waiting_jobs([job, dict(test, parent=job["id"])], table, [])
            active = root / (slots.prefix() + "1.lock")
            with active.open("w+") as current:
                fcntl.flock(current, fcntl.LOCK_EX)
                current.write(f"{pid} 616263\n")
                current.flush()
                assert observe() == [], "a running sibling was treated as idle"
            with (root / (slots.prefix()+"run-other")).open("w+") as other:
                fcntl.flock(other, fcntl.LOCK_EX)
                other.write(f"{pid} 1 1.0 0 1 616263\n")
                other.flush()
                assert observe() == [], "a borrowed reservation was treated as idle"
        assert observe() == []
    print("ok - a directly queued runner cannot block the slot owner while real work and memory remain protected")


if os.environ.get("FM_TEST_ONLY") in ("waiting-wrapper", None, ""):
    slot_waiting_job()
    if os.environ.get("FM_TEST_ONLY") == "waiting-wrapper":
        sys.exit(0)


def yield_to_publication():
    # A receiver has no need to wait for a sender's CPU queue. Use one
    # numbered slot, a real launcher and a private pressured governor.
    import fm_test_slots as slots
    machine = dict(cores=2, memory=8 * GIB, swap=0)
    root, fixture, env = case("occasional", machine, calm(0.2))
    locks = root / "locks"
    locks.mkdir()
    for key in ("FM_TEST_SLOT_TOKEN", "FM_TEST_HOST_LOCKED", "FM_TEST_SKIP_HOST_LOCK",
                "FM_TEST_LAUNCHER", "FM_TEST_READY", "FM_TEST_RUNNER", "FM_TEST_OFFER_RESERVATION"):
        env.pop(key, None)
    cpus = root / "getconf"
    cpus.write_text("#!/bin/sh\necho 2\n")
    cpus.chmod(0o700)
    env.update(FM_TEST_LOCK_DIR=str(locks), FM_TEST_REMOTE="0", FM_HOME=str(root),
               FM_LOAD_ROOT_TASK="ordinary", PATH=str(root) + os.pathsep + env["PATH"],
               FM_DIAGNOSTICS_HOME=str(root / "diag"), ORDER=str(root / "order"))
    script = root / "ordinary.test.sh"
    script.write_text('printf "ordinary\\n" >> "$ORDER"\n')
    script.chmod(0o700)
    tools = Path(cli).parent
    log = root / "output"
    ready = root / "priority-ready"
    owner = str(os.getpid())
    ordinary = publisher = None
    try:
        with log.open("w") as out:
            ordinary = subprocess.Popen(["bash", tools / "fm-test-run.sh", "--json", root / "result.json", script],
                                        env=env, stdout=out, stderr=out)
        def waiting():
            for record in slots.slot_records(locks):
                if len(record) == 3:
                    queued = os.fsdecode(bytes.fromhex(record[2])).removesuffix(".running")
                    if Path(queued + ".yieldable").is_file():
                        return queued
            return None
        reservation = wait_for(waiting, seconds=45, what="a CPU reservation")
        assert not Path(reservation + ".running").exists()
        publisher = subprocess.Popen([sys.executable, "-B", tools / "fm_test_slots.py", "1", ready,
                                      root / "notice", owner, owner, "0"], env=dict(
                                      env, FM_TEST_PUBLISH="1", FM_TEST_OWNER="publication"),
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        wait_for(ready.exists, seconds=45, what="publication borrowing an unused reservation")
        wait_for(lambda: "FM_TEST_YIELD " in log.read_text() or ordinary.poll() is not None,
                 seconds=20, what="reservation return")
        assert not (root / "order").exists() and ordinary.poll() is None, log.read_text()[-480:]
        assert log.read_text().count("FM_TEST_YIELD ") == 1
        # Restoring memory cannot start the other suite under the publisher.
        updated = root / "next"
        updated.write_text(json.dumps(dict(hardware=machine, sample=calm(6))))
        updated.replace(fixture)
        assert not (root / "order").exists()
        publisher.terminate()
        publisher.wait(timeout=20)
        assert ordinary.wait(timeout=80) == 0, log.read_text()
        assert (root / "order").read_text().splitlines() == ["ordinary"]
        assert log.read_text().count("FM_TEST_BEGIN ") == 1
        assert log.read_text().count("FM_TEST_END ") == 1
        assert json.loads((root / "result.json").read_bytes())["summary"]["total"] == 1
        assert not slots.locked_text(locks / (slots.prefix() + "publication.lock"))
        # A real script that exits 75 cannot turn its own status into a retry.
        script.write_text('printf "real exit\\n" >> "$ORDER"\nexit 75\n')
        result = subprocess.run(["bash", tools / "fm-test-run.sh", script], env=env,
                                text=True, capture_output=True, timeout=80)
        assert result.returncode and "FM_TEST_YIELD " not in result.stdout, result
        assert (root / "order").read_text().splitlines() == ["ordinary", "real exit"]
    finally:
        for proc in (publisher, ordinary):
            if proc is not None and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=30)
    print("ok - publication takes a queued CPU reservation and the original suite executes once")


if os.environ.get("FM_TEST_ONLY") in ("slot-handoff", None, ""):
    yield_to_publication()
    if os.environ.get("FM_TEST_ONLY") == "slot-handoff":
        sys.exit(0)


def desktop_reserve():
    import shlex
    import fm_background as background
    from unittest.mock import patch
    root, _, env = case("occasional", dict(cores=4, memory=8 * GIB, swap=0), calm(6))
    config = root / "config"
    flag = config / "desktop-reserve"
    assert background.background_cpus({0, 1, 2, 3}, 4, "half") == {2, 3}
    assert background.background_cpus({0, 1, 2, 3}, 4, "one") == {1, 2, 3}
    assert background.background_cpus({2, 3}, 4, "half") == {2, 3}
    assert background.background_cpus({5}, 1, "half") == {5}
    with patch.dict(os.environ, FM_USAGE_PROFILE="occasional"):
        assert background.setting(config) == ""
        flag.write_text("half\n")
        assert background.setting(config) == "half"
    with patch.dict(os.environ, FM_USAGE_PROFILE="off"):
        assert background.setting(config) == ""
    with patch.object(sys, "platform", "darwin"), patch.object(os, "access", return_value=True):
        assert background.apply("one", adjust_priority=False) == ["/usr/sbin/taskpolicy", "-b"]
    with patch.object(sys, "platform", "darwin"), patch.object(os, "access", return_value=False):
        assert background.apply("half", adjust_priority=False) == []
    tools = Path(cli).parent
    prefix = [sys.executable, "-IB", str(tools / "fm_background.py"), str(config)]
    parent = sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else []
    target = sorted(background.background_cpus(parent, os.cpu_count() or len(parent), "half"))
    probe = [sys.executable, "-IB", "-c",
             'import json,os;print(json.dumps(sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else []))']
    env.update(FM_HOME=str(root), FM_DIAGNOSTICS_HOME=str(root / "diagnostics"))
    for command in [prefix + probe, prefix + prefix + probe,
                    [sys.executable, "-B", cli, "run", "test", "--"] + probe]:
        result = subprocess.run(command, env=env, timeout=30, capture_output=True, text=True)
        assert result.returncode == 0 and json.loads(result.stdout) == target, result
    if sys.platform == "linux":
        state = root / "state"
        state.mkdir()
        scope = str(state.resolve() / "test") + ":watch"
        launch = [sys.executable, "-B", str(tools / "fm-worker-processes.py"), "run", scope,
                  shlex.join(probe), str(root), str(config)]
        result = subprocess.run(launch, env=dict(env, FM_WORKER_PROCESS_SCOPE=scope,
                                DBUS_SESSION_BUS_ADDRESS="disabled:"), timeout=30, capture_output=True, text=True)
        assert result.returncode == 0 and json.loads(result.stdout) == target, result
        assert parent == sorted(os.sched_getaffinity(0))
    flag.write_text("invalid\n")
    assert json.loads(subprocess.check_output(prefix + probe, env=env, timeout=20)) == parent
    print("ok - watch, worker and heavy launchers leave the desktop outside their inherited CPU reserve")


def publication_transport():
    # Run the actual sender and receiver against a local SSH fixture. The
    # receiver must prioritize the holder without opting a test into publish.
    tools = Path(cli).parent
    root, _, env = case("occasional", dict(cores=4, memory=8 * GIB, swap=0), calm(6))
    host = root / "fm-test-remote" / "fixture"
    (host / "bin").mkdir(parents=True)
    (host / "tests").mkdir()
    for script in ("git-config-helpers.sh", "fm-test-home.sh"):
        shutil.copy2(tools.parent / "tests" / script, host / "tests" / script)
    (host / "bin/fm-test-run.sh").write_text("#!/bin/bash\nprintf '2\\n'\n")
    (host / "bin/fm_test_slots.py").write_text(
        'import os, pathlib, sys, time\n'
        'pathlib.Path("priority").write_text(os.environ["FM_TEST_PUBLISH"])\n'
        'pathlib.Path(sys.argv[2]).touch()\ntime.sleep(25)\n')
    (host / "tests/example.sh").write_text('printf "suite=%s\\n" "${FM_TEST_PUBLISH:-unset}"\n')
    login = root / "ssh"
    login.write_text('#!/bin/bash\nunset FM_TEST_PUBLISH BASH_ENV\nexec bash -c "${!#}"\n')
    login.chmod(0o700)
    config = root / "destination"
    config.write_text("fixture\n")
    env.update(HOME=str(root), PATH=str(root) + os.pathsep + env["PATH"])
    env.pop("FM_TEST_REMOTE_PHASE_FILE", None)
    for requested in ("1", "0"):
        out = subprocess.run(["bash", str(tools / "fm-test-remote.sh"), "run", str(config), "fixture",
                              "tests/example.sh"], env=dict(env, FM_TEST_PUBLISH=requested),
                             input="", capture_output=True, text=True, timeout=35)
        assert out.returncode == 0 and "suite=unset" in out.stdout, out
        assert (host / "priority").read_text() == requested
    print("ok - publication priority reaches only the remote test holder")


desktop_reserve()
publication_transport()
if os.environ.get("FM_TEST_ONLY") == "desktop-reserve":
    sys.exit(0)



def account_short_children():
    from unittest.mock import patch
    root = os.getpid()
    roots = [root]
    old = gov.raw_sample(roots=roots)
    # All three children have gone by the second reading. No PID in the
    # second process table can account for their work on its own.
    for _ in range(3):
        subprocess.run([sys.executable, "-B", "-c",
                        "import time\nend=time.process_time()+0.12\nwhile time.process_time()<end: pass"], check=True)
    table = gov.processes()
    new = gov.raw_sample(table, roots)
    used = gov.pool_cpu(old, new, table, roots) * (new["at"] - old["at"])
    assert used >= 0.30, ("reaped work was charged to other programs", used)

    # The parent has reaped a child whose earlier time was already counted.
    # Nested roots must not count its CPU twice. A replaced or unreadable
    # owner must not cause a previous tree's usage to be subtracted.
    parent = (1, "S", 1.0, 0, "a")
    child = (11, "S", 2.0, 0, "b")
    table = {11: parent, 12: child}
    with patch.object(gov, "tree_cpu", return_value=3.0) as read:
        sample = gov.raw_sample(table, [11, 12])
        assert set(read.call_args.args[0]) == {11, 12} and len(read.call_args.args[0]) == 2
    with patch.object(gov, "tree_cpu", return_value=None):
        assert "pool_seconds" not in gov.raw_sample(table, [11])
    with patch.object(gov.sys, "platform", "darwin"), patch.object(gov.subprocess, "run") as read:
        read.return_value.stdout = "11 0:01.00\n12 0:02.00\n"
        assert gov.tree_cpu({11, 12}, complete=True) == 3
        read.return_value.stdout = "11 0:01.00\n"
        assert gov.tree_cpu({11, 12}, complete=True) is None
    before = dict(at=1, cpu={"11": [1.0, "a"], "12": [2.0, "b"]},
                  pool_owners=[[11, "a"]], pool_seconds=3.0)
    after = dict(at=2, cpu={"11": [1.25, "a"]}, pool_owners=[[11, "a"]], pool_seconds=3.5)
    assert gov.pool_cpu(before, after, {11: parent}, [11]) == 0.5
    for stale in (dict(pool_owners=[[11, "retired"]]), dict(pool_seconds=None),
                  dict(pool_seconds=4.0), dict(pool_owners=None)):
        assert gov.pool_cpu(dict(before, **stale), after, {11: parent}, [11]) == 0.25
    assert gov.pool_cpu(dict(before, cpu={"11": [1, "old"]}, pool_owners=[[11, "old"]]),
                        dict(after, cpu={"11": [0.5, "a"]}), {11: parent}, [11]) == 0


account_short_children()
print("ok - account for reaped children once and fall back across owner turnover or partial reads")
if os.environ.get("FM_TEST_ONLY") == "account-short-children":
    sys.exit(0)


def retry_notification_turnover():
    """Replay repeated admission decisions on a persistent watcher directory."""
    import contextlib
    import io
    from unittest.mock import patch
    import fm_owned_wait as waits

    root, _, env = case("dedicated", {"cores": 4, "memory": 8 * GIB}, calm(6))
    state = root / "state"
    receipts = state / "owned-waits" / "paged"
    receipts.mkdir(parents=True)
    env.update(FM_HOME=str(root), FM_TEST_LOCK_DIR=str(root), FM_OWNED_WAIT_SECS="0")
    (state / "sleeper.parked").write_text("spawn_gen=one\npark_phase=parked\n")
    with patch.dict(os.environ, env, clear=True):
        def pages():
            output = io.StringIO()
            with patch.object(sys, "argv", ["wait", str(state), "pages"]), contextlib.redirect_stdout(output):
                assert waits.main() == 0
            issued = output.getvalue().splitlines()
            for item in issued:
                (receipts / item.split("\t")[0]).touch()
            return issued

        # The full watcher scan used to delete a receipt on each switch
        # and announce the same action again a few seconds later.
        capacity = "machine: memory kept for the owner"
        retry = "waiting for the general-pause resume already in progress"
        quota = "Codex weekly quota is at or below 6% remaining"
        busy = ("deferred: Herdr relaunch could not acquire its presentation lock for sleeper before "
                "stopping the agent; another relaunch holds it and the agent keeps running")
        parked_busy = "deferred: Herdr presentation lock busy; sleeper stays parked pending retry"
        lock = "exit 76; deferred: another process holds this home's task-set lock"
        rows = []
        for number in range(5):
            for value in (capacity, retry, quota, lock, "no recorded launch verdict"):
                waits.observe(state, "dispatch", "task", "task", value)
                waits.observe(state, "resume", "sleeper", "one:key", "resume sleeper chat=fixture-" +
                              str(number) + '\n{"allowed": true}\n' + (busy if number == 0 else parked_busy))
                rows.extend(pages())
        print("alternating launch causes", len(rows), "pages", flush=True)
        assert len(rows) == 6, "a returning admission action woke the same worker twice"
        assert all("chat=" not in row and "agent keeps running" not in row for row in rows)
        assert all("last" in row.lower() for row in rows if "quota" in row.lower())
        waits.observe(state, "dispatch", "task", "task", "could not read ready work")
        assert len(pages()) == 1
        assert not pages()
        waits.observe(state, "dispatch", "task", "task", capacity)
        assert not pages()
        waits.observe(state, "dispatch", "task", "task", "a new operator decision is required")
        assert len(pages()) == 1
        waits.clear(state, "dispatch", "task")
        assert not pages()
        waits.observe(state, "dispatch", "task", "task", capacity)
        assert len(pages()) == 1
        (state / "sleeper.parked").write_text("spawn_gen=two\npark_phase=parked\n")
        waits.observe(state, "resume", "sleeper", "two:key", busy)
        assert len(pages()) == 1
        waits.clear(state, "dispatch", "task")
        waits.clear(state, "resume", "sleeper")
        assert not pages() and not list(receipts.iterdir())


retry_notification_turnover()
print("ok - retry actions retain their receipt through churn and reset on release or generation change")
if os.environ.get("FM_TEST_ONLY") == "retry-notifications":
    sys.exit(0)


def job_children_share_the_queue():
    """An active launcher is not a license for every later suite to pass an older job."""
    from contextlib import ExitStack
    from unittest.mock import patch
    hardware = dict(cores=4, memory=8 * GIB)
    for name, outer, child, priority, expected in (
            ("test from a job", "job", "test", 1, 75),
            ("lint from a job", "job", "lint", 1, 75),
            ("lab from a job", "job", "lab", 1, 75),
            ("published suite", "job", "test", 0, None),
            ("work within a host lock", "lab", "test", 1, None)):
        root, _, env = case("dedicated", hardware, calm(6))
        pool = root / "pool"
        with ExitStack() as leave, patch.dict(os.environ, env, clear=True), \
                patch.object(gov, "_HARDWARE", hardware), patch.object(gov, "processes", return_value={}):
            def create(kind, owner, **fields):
                unit, lock = gov.new_unit(kind, owner, pool)
                leave.callback(lock.close)
                unit.update(fields)
                gov.save_unit(pool, unit)
                return unit

            launcher = create(outer, "active", state="active", pid=os.getpid(), admitted_at=time.time())
            first = create("lab", "older", queued_at=time.time()-600)
            newer = create(child, "active", parent=launcher["id"], priority=priority)
            def attempt(row):
                gov.write_json(pool / "state.json", dict(at=time.time(), level="critical", sample=calm(6)))
                return gov.wait_admission("dedicated", row, pool, quiet=True, once=True)
            assert attempt(newer) == expected, name
            if expected == 75:
                assert newer["wait"]["cause"] == "queued behind " + first["id"], name
                assert attempt(first) is None, name
                assert attempt(newer) == 75, name
                gov.remove_unit(pool, first["id"])
                assert attempt(newer) is None, name
            else:
                assert attempt(first) == 75, name


job_children_share_the_queue()
print("ok - new job children take their turn behind runnable work and keep publication and lock progress")
if os.environ.get("FM_TEST_ONLY") == "job-child-order":
    sys.exit(0)


def follower_rechecks():
    """Quiet followers back off without retaining a grant or losing cancellation."""
    from contextlib import ExitStack
    from unittest.mock import patch
    hw = dict(cores=4, memory=8 * GIB)
    for scenario in ("unchanged", "turn", "priority", "silent", "nested", "cancel"):
        root, _, env = case("dedicated", hw, calm(6))
        pool = root / "pool"
        env.pop("FM_GOVERNOR_UNIT", None)
        env.pop("FM_TEST_PUBLISH", None)
        now = time.time()
        clock, rounds, locks = [10.0], [], {}
        with ExitStack() as leave, patch.dict(os.environ, env, clear=True), \
                patch.object(gov, "_HARDWARE", hw), patch.object(gov, "processes", return_value={}):
            def add(kind, name, **fields):
                item, lock = gov.new_unit(kind, name, pool)
                leave.callback(lock.close)
                locks[name] = lock
                item.update(fields)
                gov.save_unit(pool, item)
                return item
            busy = add("test", "busy", state="active", pid=os.getpid(), admitted_at=now)
            first = add("lab", "head", queued_at=now - 600)
            child = add("lint", "follower", parent=busy["id"] if scenario == "nested" else None)
            if scenario == "nested":
                add("lab", "second", state="active", pid=os.getpid(), admitted_at=now)
            gov.write_json(pool / "state.json", dict(at=now, level="critical", sample=calm(6)))
            def stop():
                if len(rounds) == (2 if scenario == "cancel" else 10):
                    return 130
            def poll(delay):
                assert delay == gov.timing("queue_poll")
                clock[0] += delay
                rounds.append(child["wait"].copy())
                if len(rounds) != 3:
                    return
                if scenario == "priority":
                    add("job", "priority", priority=0)
                if scenario in ("turn", "silent"):
                    for item in (first, busy):
                        if scenario == "turn":
                            gov.remove_unit(pool, item["id"])
                        else:
                            locks[item["owner"]].close()
            with patch.object(gov.time, "monotonic", side_effect=lambda: clock[0]), \
                    patch.object(gov.time, "time", return_value=now), \
                    patch.object(gov.time, "sleep", side_effect=poll), \
                    patch.object(gov, "units", wraps=gov.units) as reads:
                result = gov.wait_admission("dedicated", child, pool, quiet=True, give_up=stop)
            if scenario in ("turn", "silent"):
                assert result is None and child["state"] == "active", (scenario, rounds)
                assert len(rounds) == 3, (scenario, rounds)
                if scenario == "turn":
                    assert not (pool / "units" / (first["id"] + ".lock")).exists()
            else:
                assert result == 130 and child["state"] == "queued", (scenario, rounds)
            if scenario == "priority":
                assert rounds[3]["cause"].startswith("queued behind job-"), rounds
            if scenario == "unchanged":
                assert reads.call_count <= 5 and all(v == rounds[0] for v in rounds), (reads.call_count, rounds)
            if scenario == "nested":
                assert reads.call_count == len(rounds), "a child holding a lock must poll every turn"
            if scenario == "cancel":
                assert len(rounds) == 2

follower_rechecks()
print("ok - unchanged followers avoid full censuses, retain age and revisit on handoff or owner loss")
if os.environ.get("FM_TEST_ONLY") == "follower-rechecks":
    sys.exit(0)


def governor_wait_pages(hardware, memory_pressure):
    """Replay admission, exact wait records, autonomy and durable watcher pages."""
    from contextlib import ExitStack
    from unittest.mock import patch
    from fm_owned_wait import page_key, snapshot
    from fm_wait_sources import governor_waits

    profile = "occasional"
    pressure = calm(4, outside=hardware["cores"])
    root, _, env = case(profile, hardware, pressure)
    state, pool = root / "state", Path(env["FM_GOVERNOR_DIR"])
    env.update(FM_HOME=str(root), FM_STATE_OVERRIDE=str(state))
    for name in ("FM_OWNED_WAIT_SECS", "FM_READY_STALL_SECS"):
        env.pop(name, None)
    state.mkdir()
    (pool / "units").mkdir(parents=True)
    queue = state / ".wake-queue"
    scripts = Path(cli).parent
    started = time.time() - 950
    results = []

    def enqueue(locks, name, at=started, priority=1):
        unit = dict(id=name, owner_state=str(state), kind="job", state="queued",
                    queued_at=at, priority=priority)
        lock = locks.enter_context((pool / "units" / f"{name}.lock").open("w"))
        fcntl.flock(lock, fcntl.LOCK_EX)
        gov.write_json(pool / "units" / f"{name}.json", unit)
        return unit

    def poll(unit, level, at, sample=pressure):
        gov.write_json(pool / "state.json", dict(at=at, level=level, sample=sample))
        attempts = iter((None, 75))
        with patch.object(gov.time, "time", return_value=at), patch.object(gov.time, "sleep"):
            result = gov.wait_admission(profile, unit, pool, quiet=True, give_up=lambda: next(attempts))
        return result

    def waits():
        report = subprocess.check_output([sys.executable, "-B", str(scripts / "fm-budgets.py"), "autonomy"],
                                         env=env, text=True)
        return {item["id"]: item for item in json.loads(report)["invariants"]["governor_queue_age"]["waits"]}

    def pages(label, *expected):
        # Start a fresh watcher process each time and read the same durable receipts.
        previous = queue.read_text().splitlines() if queue.is_file() else []
        subprocess.run(["bash", "-c", '. "$1" && owned_wait_pages', "_", str(scripts / "fm-watch.sh")],
                       env=env, check=True)
        actual = []
        if queue.is_file():
            lines = queue.read_text().splitlines()
            assert lines[:len(previous)] == previous
            for line in lines[len(previous):]:
                _, _, kind, key, message = line.split("\t", 4)
                assert kind == "check" and key.startswith("firstmate-fault:governor:"), line
                actual.append(message.split("governor wait for ", 1)[1].split(": ", 1)[0])
            queue.unlink()  # The primary has read and acknowledged this batch.
        print(f"governor pages {hardware['cores']} cores {label}: {sorted(actual)}", flush=True)
        results.append((label, sorted(actual), sorted(expected)))

    with ExitStack() as locks, patch.dict(os.environ, env, clear=True), \
            patch.object(gov, "_HARDWARE", hardware), patch.object(gov, "processes", return_value={}):
        admitted = enqueue(locks, "admitted")
        assert poll(admitted, "critical", started) is None
        assert admitted["state"] == "active" and admitted["admitted_at"] == started
        pages("first admission")

        head = enqueue(locks, "first")
        fresh = enqueue(locks, "fresh", started + 600)
        with patch.object(gov, "processes", wraps=gov.processes) as census:
            assert poll(head, "critical", started + 899) == 75
            assert poll(fresh, "critical", started + 899) == 75
            census.assert_not_called()
        before = dict(head["wait"])
        for age, overdue in ((899, False), (900, True)):
            now = started + age
            view = {item["id"]: item for item in snapshot(state, governor_waits(state, now), now)}
            assert view["first"]["age_s"] == age and view["first"]["overdue"] == overdue
        pages("first overdue", "first")
        assert waits()["first"]["bound_s"] == 900 and not waits()["fresh"]["overdue"]

        with patch.object(gov, "processes", wraps=gov.processes) as census:
            assert poll(head, "high", started + 920) == 75
            census.assert_not_called()
        assert head["wait"]["cause"] == "high contention" and head["wait"]["cause_since"] == started + 920
        assert head["wait"]["revision"] != before["revision"] and head["wait"]["since"] == before["since"]
        pages("high CPU")
        assert poll(head, "critical", started + 930) == 75
        pages("critical CPU again")
        stable = dict(head["wait"])
        assert poll(head, "critical", started + 931) == 75 and head["wait"] == stable
        pages("stable CPU")

        followers = [enqueue(locks, name, started + 1) for name in ("follower-a", "follower-b")]
        for unit in followers:
            assert poll(unit, "critical", started + 932) == 75
            assert unit["wait"]["cause"] == "queued behind first"
        pages("followers first overdue", "follower-a", "follower-b")

        new_head = enqueue(locks, "second", started + 10, priority=0)
        assert poll(new_head, "critical", started + 934) == 75
        for unit in followers:
            assert poll(unit, "critical", started + 934) == 75
            assert unit["wait"]["cause"] == "queued behind second"
            assert unit["wait"]["cause_since"] == started + 934
        pages("reordered queue and independent head", "second")
        view = waits()
        assert view["first"]["cause"] == "critical contention" and view["first"]["cause_age_s"] >= 20
        assert view["follower-a"]["cause"] == "queued behind second"
        assert view["follower-a"]["age_s"] - view["follower-a"]["cause_age_s"] == 933

        assert poll(new_head, "critical", started + 935, memory_pressure) == 75
        assert new_head["wait"]["cause"] == "critical memory contention"
        pages("material memory change", "second")
        pages("restart with current receipts")

        # A queued pre-upgrade holder and its already delivered page survive
        # the watcher replacement. The holder still writes the old wait shape.
        legacy = enqueue(locks, "legacy", priority=-1)
        assert poll(legacy, "critical", started + 936) == 75
        receipt = state / "owned-waits" / "paged" / page_key("governor", "legacy", legacy["wait"]["revision"])
        receipt.touch()
        assert waits()["legacy"]["paged"]
        pages("restart with previous receipt")
        assert poll(legacy, "high", started + 937) == 75
        pages("previous holder updates CPU")

        pending = enqueue(locks, "pending", priority=-2)
        assert poll(pending, "critical", started + 938) == 75
        previous_key = page_key("governor", "pending", pending["wait"]["revision"])
        subprocess.run(["bash", "-c", '. "$1" && fm_wake_append check "$2" "old governor wait for pending: CPU"',
                        "_", str(scripts / "fm-watch.sh"), previous_key], env=env, check=True)
        pages("restart after queued page before receipt")
        assert poll(pending, "high", started + 939) == 75
        pages("queued page receipt survives next reading")
        with patch.object(gov, "processes", wraps=gov.processes) as census:
            poll(pending, "ok", started + 940, calm(6))
            census.assert_called_once_with()

    differences = [item for item in results if item[1] != item[2]]
    assert not differences, differences


governor_wait_pages({"cores": 4, "memory": int(7.7 * GIB)}, calm(0.1))
governor_wait_pages({"cores": 12, "performance_cores": 6, "efficiency_cores": 6, "memory": 32 * GIB},
                    calm(8, pressure_level=4))
if os.environ.get("FM_TEST_ONLY") == "governor-wait-pages":
    sys.exit(0)


def installed_governor():
    root, _, env = case("dedicated", {"cores": 4, "memory": 16 * GIB}, calm(12))
    installed = root / "installed" / "bin"
    copy = root / "checkout" / "bin"
    for directory in (installed, copy):
        directory.mkdir(parents=True)
        shutil.copy(cli, directory / "fm-governor.py")
        shutil.copy(Path(cli).with_name("fm_owned_wait.py"), directory)
    library = Path(cli).with_name("fm_governor.py")
    shutil.copy(library, installed)
    # A checkout can have different policy code, even with a compatible launcher.
    (copy / library.name).write_text(library.read_text()
                                    + "\ndef profile_source(): return None, 'checkout'\n")

    def invoke(directory, environ, *args):
        return subprocess.check_output([sys.executable, "-B", str(directory / "fm-governor.py"), *args],
                                       env=environ, text=True, timeout=20).strip()

    shared = dict(env, FM_HOME=str(installed.parent), FM_TEST_LOCK_DIR=str(root))
    shared.pop("FM_GOVERNOR_DIR")
    assert invoke(installed, shared, "profile") == "dedicated FM_USAGE_PROFILE"
    result = invoke(copy, shared, "profile")
    assert result == "dedicated FM_USAGE_PROFILE", result

    pool = root / f"firstmate-governor-{os.getuid()}"
    pool.mkdir()
    before = {"at": time.time(), "profile": "dedicated", "installed_fixture": "from before upgrade"}
    state = pool / "state.json"
    state.write_text(json.dumps(before))
    with (pool / "control.lock").open("a+") as legacy:
        fcntl.flock(legacy, fcntl.LOCK_EX)
        invoke(installed, shared, "bind-installed", str(installed.parent))
        assert json.loads(invoke(copy, shared, "tick")) == before
        try:
            with (pool / "control.lock").open("a+") as late:
                fcntl.flock(late, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except IsADirectoryError:
            pass
        else:
            raise AssertionError("a legacy holder opened the retired control path")
    shared.pop("FM_HOME")
    assert invoke(copy, shared, "profile") == "dedicated FM_USAGE_PROFILE"
    result = json.loads(invoke(copy, shared, "tick"))
    assert result["installed_fixture"] == before["installed_fixture"]
    assert "idle_units" in result["sample"]
    assert invoke(copy, dict(shared, FM_GOVERNOR_DIR=str(root / "isolated")), "profile") == "off checkout"
    assert int(invoke(installed, shared, "lint-memory-kib")) > 0
    assert invoke(copy, shared, "lint-memory-kib") == ""

    (copy.parent / ".fm-secondmate-home").touch()
    invoke(copy, shared, "bind-installed", str(copy.parent))
    assert invoke(copy, shared, "profile") == "dedicated FM_USAGE_PROFILE"
    remote = dict(shared, FM_TEST_LOCK_DIR=str(root / "secondmate-first"))
    invoke(copy, remote, "bind-installed", str(copy.parent))
    assert invoke(installed, remote, "profile") == "off checkout"
    invoke(installed, remote, "bind-installed", str(installed.parent))
    assert invoke(copy, remote, "profile") == "dedicated FM_USAGE_PROFILE"

    # Replace the installed code while a real holder manages a running command.
    # Its next pass must come from the new on-disk implementation.
    holder = subprocess.Popen([sys.executable, "-B", str(copy / "fm-governor.py"), "run", "test",
                               "--", "sleep", "60"], env=shared, stderr=subprocess.DEVNULL)
    try:
        def active_holder():
            for path in (pool / "units").glob("test-*.json"):
                unit = json.loads(path.read_text())
                if unit["holder"] == holder.pid and unit.get("pid"):
                    return True
            return False

        wait_for(active_holder, what="shared unit launched through the installed governor")
        candidate = installed / ".next-governor.py"
        candidate.write_text(library.read_text() + """
_previous_pass = control_pass
def control_pass(profile, root, version=None):
    state = _previous_pass(profile, root, version)
    state["installed_fixture"] = "upgraded controller"
    write_json(root / "state.json", state)
    return state
""")
        candidate.replace(installed / library.name)
        wait_for(lambda: json.loads(state.read_text()).get("installed_fixture") == "upgraded controller",
                 what="a pass from the upgraded installation")
        assert holder.poll() is None
    finally:
        stop([holder])


installed_governor()
if os.environ.get("FM_GOVERNOR_FOCAL") == "1":
    print("Installed governor dispatch and isolated pool selection: OK")
    sys.exit(0)


def settled_active(env, procs, want):
    """Wait until WANT units run, check no more start, then stop every holder."""
    try:
        wait_for(lambda: len(active(env)) >= want, seconds=60, what=f"{want} active units")
        time.sleep(1.5)
        return len(active(env))
    finally:
        for proc in procs:
            proc.terminate()
        for proc in procs:
            proc.wait(timeout=20)


def state_of(pid):
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return out[:1]


def nice_of(pid):
    out = subprocess.run(["ps", "-o", "ni=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return int(out) if out.lstrip("-").isdigit() else None


# 1. Same formula, three machines: the profile and the measured owner use set
#    how much heavy work runs at once.
build_host = {"cores": 8, "memory": 16 * GIB, "swap": 0}
mac = {"cores": 12, "performance_cores": 6, "efficiency_cores": 6, "memory": 32 * GIB, "swap": 0}
pc = {"cores": 4, "memory": int(7.7 * GIB), "swap": 7 * GIB}
expectations = [
    # dedicated remote host, nobody at the keyboard: every core is for Firstmate.
    ("dedicated", build_host, calm(14, outside=0.0), 8),
    # agents-first Mac: browser, Teams, a simulator and the security agents
    # use 3 cores; 25 % of the cores stay idle for the owner; the rest work.
    ("agents-first", mac, calm(20, outside=3.0), 6),
    # the same Mac while the owner's use grows to 6 cores: work shrinks.
    ("agents-first", mac, calm(20, outside=6.0), 3),
    # this PC, an owner who opens a program now and then.
    ("occasional", pc, calm(4, outside=1.0), 2),
    # occasional use on Apple silicon: background work is confined to the 6
    # efficiency cores, which bound it although 10.8 cores are free.
    ("occasional", mac, calm(20, outside=0.0), 6),
]
for profile, hardware, sample, want in expectations:
    _root, _fixture, env = case(profile, hardware, sample)
    procs = holders(env, want + 3, 120)
    got = settled_active(env, procs, want)
    assert got == want, f"{profile} on {hardware['cores']} cores with {sample['outside']} owner cores ran {got}, want {want}"

# Memory kept for the owner bounds work too: a 32 GiB Mac keeps 8 GiB, so
# with 8.2 GiB available no 0.4 GiB test fits beside another; the progress
# rule still admits the first one when nothing else runs.
root, _fixture, env = case("agents-first", mac, calm(8.2, outside=0.0))
state_dir = root / "state"
state_dir.mkdir()
env["FM_GOVERNOR_OWNER_STATE"] = str(state_dir)
procs = holders(env, 3, 120)
try:
    assert settled_active(env, [], 1) == 1, "memory kept for the owner must hold extra work"
    reporter = str(Path(cli).with_name("fm-budgets.py"))
    report_env = dict(env, FM_STATE_OVERRIDE=str(state_dir), FM_OWNED_WAIT_SECS="0")
    def memory_wait():
        report = subprocess.check_output([sys.executable, "-B", reporter, "autonomy"], env=report_env, text=True)
        waits = json.loads(report)["invariants"]["governor_queue_age"]["waits"]
        return next((item for item in waits if item["cause"] == "memory kept for the owner"), None)
    assert wait_for(memory_wait, what="the recorded governor verdict")["overdue"]
finally:
    stop(procs)

# 2. Unset profile means agents-first; off passes straight through even under
#    critical contention; an unknown word is a usage error.
_root, _fixture, env = case(None, pc, calm(4))
assert status(env)["profile"] == "agents-first", status(env)["profile"]
root, _fixture, env = case(None, pc, calm(0.1, runnable=40))
(root / "xdg" / "firstmate").mkdir(parents=True)
(root / "xdg" / "firstmate" / "usage-profile").write_text("off\n")
started = time.monotonic()
done = subprocess.run([sys.executable, "-B", cli, "run", "test", "--", "sh", "-c", "exit 7"], env=env)
assert done.returncode == 7 and time.monotonic() - started < 5, "off must run at once and keep the status"
(root / "config" / "usage-profile").write_text("dedicated\n")
assert status(env)["profile"] == "dedicated", "the home's setting overrides the user-level one"
(root / "config" / "usage-profile").write_text("# why this machine is shared\noccasional  # owner works here\n")
assert status(env)["profile"] == "occasional", "a comment line before the word must not hide the setting"
env["FM_USAGE_PROFILE"] = "turbo"
bad = subprocess.run([sys.executable, "-B", cli, "profile"], env=env, capture_output=True, text=True)
assert bad.returncode == 64 and "unknown usage profile" in bad.stderr, bad

# 3. Exit status passes through and the kind learns its cost.
_root, _fixture, env = case("occasional", pc, calm(4))
done = subprocess.run([sys.executable, "-B", cli, "run", "lint", "--", "sh", "-c", "exit 3"], env=env)
assert done.returncode == 3, done.returncode
assert status(env)["costs"]["lint"]["runs"] == 1, "a finished unit must teach its kind's cost"
# The owner option is the callers' form (fm-test-run, fm-task-job) and must
# not leak into the command, governed or off.
for profile in ("occasional", "off"):
    env["FM_USAGE_PROFILE"] = profile
    done = subprocess.run([sys.executable, "-B", cli, "run", "test", "--owner", "t9", "--", "sh", "-c", "exit 4"],
                          env=env)
    assert done.returncode == 4, (profile, done.returncode)
del env["FM_USAGE_PROFILE"]

# 3b. Progress under contention someone else causes: with every core busy
#     outside the pool, exactly one heavy unit still starts (at the lowest
#     priority) so work never starves; critical memory starts none.
_root, fixture, env = case("occasional", pc, calm(4, outside=4.0, runnable=40))
procs = holders(env, 3, 120)
assert settled_active(env, procs, 1) == 1, "critical CPU contention must still let one heavy unit progress"
_root, fixture, env = case("occasional", pc, calm(0.3, outside=0.5))
procs = holders(env, 1, 120)
try:
    time.sleep(2)
    assert not active(env), "critical memory contention must not start heavy work"
finally:
    for proc in procs:
        proc.terminate()
        proc.wait(timeout=20)

# 3c. Agent sessions mostly wait on their model, so neither contention from
#     outside the pool nor a long-lived heavy unit nor other sessions hold
#     them back: under critical CPU contention beside a running job, sessions
#     keep being admitted while memory has room, each admitted one counting
#     against the room, and the first that does not fit is deferred.  This PC
#     keeps 1.16 GiB of its 4 GiB available; the job and each session commit
#     0.5 GiB, which leaves room for exactly four sessions.
_root, fixture, env = case("occasional", pc, calm(4, outside=4.0, runnable=40))
procs = holders(env, 1, 120, kind="job")
try:
    wait_for(lambda: len(active(env)) == 1, seconds=60, what="the heavy unit")
    for owner in ("s1", "s2", "s3", "s4"):
        admitted = subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", owner], env=env,
                                  capture_output=True, text=True)
        assert admitted.returncode == 0 and admitted.stdout.startswith("admit"), (owner, admitted)
    full = subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", "s5"], env=env,
                          capture_output=True, text=True)
    assert full.returncode == 75 and "memory kept for the owner" in full.stdout, full
finally:
    for proc in procs:
        proc.terminate()
        proc.wait(timeout=20)

# 3d. A long-lived unit whose tree has used next to no CPU for the whole idle
#     window (180 s, 3.6 s at this time scale) is no heavy work running: under
#     the same critical contention from outside the pool, the one unit the
#     progress rule lets start still starts beside it, commits no CPU for it,
#     and is not paused for running beside it.
_root, fixture, env = case("occasional", pc, calm(4, outside=4.0, runnable=40))
env["FM_GOVERNOR_TIME_SCALE"] = "0.02"
procs = holders(env, 1, 120, kind="job")
try:
    wait_for(lambda: len(active(env)) == 1, seconds=60, what="the long-lived job")
    quiet = time.monotonic() + 15
    while time.monotonic() < quiet and not active(env)[0].get("idle"):
        time.sleep(0.2)
    procs += holders(env, 1, 120)
    wait_for(lambda: len(active(env)) == 2, seconds=30, what="a test to start beside the idle job")
    report = status(env)
    kinds = {unit["kind"]: unit for unit in report["units"]}
    assert kinds["job"]["idle"] and not kinds["test"]["idle"], report["units"]
    assert report["next_test"]["committed_cpu"] == 1.0, "an idle unit must commit no CPU"
    time.sleep(1.5)
    assert len(active(env)) == 2 and not [unit for unit in active(env) if unit["paused"]], \
        "a unit running beside an idle one must not be paused"
finally:
    stop(procs)
# A unit that keeps working past the same window keeps one-at-a-time progress,
# also when contention leaves it next to no CPU, because it still waits to run.
_root, fixture, env = case("occasional", pc, calm(4, outside=4.0, runnable=40))
env["FM_GOVERNOR_TIME_SCALE"] = "0.02"
procs = holders(env, 1, 120, kind="job", work=True)
try:
    wait_for(lambda: len(active(env)) == 1, seconds=60, what="the working job")
    time.sleep(5)
    procs += holders(env, 1, 120)
    time.sleep(2)
    running = active(env)
    assert len(running) == 1 and not running[0]["idle"], "a working unit must hold the next one back"
finally:
    stop(procs)

# 4. Agent sessions: one-shot admission with a reservation, deferral (75)
#    under critical contention, and a relay of a live agent stays admitted.
_root, fixture, env = case("occasional", pc, calm(4))
ok = subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", "t1", "--footprint-gb", "0.6"],
                    env=env, capture_output=True, text=True)
assert ok.returncode == 0 and ok.stdout.startswith("admit"), ok
assert [unit["owner"] for unit in active(env)] == ["t1"], "an admitted launch must hold its place"
time.sleep(0.5)
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(0.3, runnable=12)}))
deferred = subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", "t2"], env=env,
                          capture_output=True, text=True)
assert deferred.returncode == 75 and "critical" in deferred.stdout, deferred
relay = subprocess.run([sys.executable, "-B", cli, "admit", "replacement", "--owner", "t1"], env=env,
                       capture_output=True, text=True)
assert relay.returncode == 75, "critical memory defers even a relay"
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(3, runnable=12)}))
time.sleep(0.5)
relay = subprocess.run([sys.executable, "-B", cli, "admit", "replacement", "--owner", "t1"], env=env,
                       capture_output=True, text=True)
assert relay.returncode == 0, "a relay replaces a live agent: admitted while memory has room"

# A stopped unit must resume when its working peer finishes under CPU
# contention, even beside an idle job; critical memory still holds it back.
root, fixture, env = case("occasional", pc, calm(4))
first = holders(env, 1, 120, work=True)
second = []
queued = []
try:
    wait_for(lambda: len(active(env)) == 1, what="first progress unit")
    second = holders(env, 1, 120, work=True)
    wait_for(lambda: len(active(env)) == 2, what="second progress unit")
    fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=10)}))
    stopped = wait_for(lambda: [unit for unit in active(env) if unit["paused"]], what="progress unit pause")[0]
    running = next(proc for proc in first + second if proc.pid != int(stopped["id"].split("-")[1]))
    fixture.write_text(json.dumps({"hardware": pc, "sample": calm(0.2, runnable=10)}))
    running.terminate()
    running.wait(timeout=20)
    queued = holders(env, 1, 120, kind="lint", work=True)
    time.sleep(2)
    assert active(env)[0]["paused"] and state_of(stopped["pid"]) == "T", "critical memory must keep paused work stopped"
    fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=10)}))
    wait_for(lambda: any(unit["id"] == stopped["id"] and not unit["paused"] for unit in active(env)),
             seconds=15, what="paused work to progress under CPU contention")
    assert state_of(stopped["pid"]) != "T", "paused process must actually continue"
finally:
    for proc in first + second + queued:
        if proc.poll() is None:
            proc.terminate()
    for proc in first + second + queued:
        proc.wait(timeout=20)

# An older watcher can alternate between idle and working. Once the newer
# unit resumes, a new contention episode must not always stop it again.
root, fixture, env = case("occasional", pc, calm(4))
flag = root / "busy"
flag.touch()
watcher_code = """import pathlib, sys, time
flag = pathlib.Path(sys.argv[1])
while True:
    if flag.exists():
        end = time.monotonic() + 0.05
        while time.monotonic() < end:
            pass
    time.sleep(0.1)
"""
watcher = subprocess.Popen([sys.executable, "-B", cli, "run", "job", "--", sys.executable,
                            "-c", watcher_code, str(flag)], env=env, stderr=subprocess.DEVNULL)
worker = []
try:
    wait_for(lambda: len(active(env)) == 1, what="watcher to start")
    worker = holders(env, 1, 180, kind="job", work=True)
    wait_for(lambda: len(active(env)) == 2, what="worker to start")
    fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=10)}))
    stopped = wait_for(lambda: [u for u in active(env) if u["paused"]], what="worker to pause")[0]
    assert int(stopped["id"].split("-")[1]) == worker[0].pid
    flag.unlink()
    wait_for(lambda: any(u["id"] == stopped["id"] and not u["paused"] for u in active(env)),
             seconds=80, what="worker to resume beside idle watcher")
    flag.touch()
    paused_again = wait_for(lambda: [u for u in active(env) if u["paused"]],
                            seconds=40, what="a fair pause after watcher wakes")
    assert paused_again[0]["id"] != stopped["id"], "flapping watcher must not repeatedly displace the worker"
    assert state_of(stopped["pid"]) != "T", "resumed worker must keep progressing"
finally:
    for proc in [watcher] + worker:
        if proc.poll() is None:
            proc.terminate()
    for proc in [watcher] + worker:
        proc.wait(timeout=20)

# 5. Backpressure on real processes: high contention lowers running work,
#    sustained critical contention stops the newest pausable working unit
#    (never the last running one and never an outside process); calm
#    continues it.
root, fixture, env = case("occasional", pc, calm(4))
outside = subprocess.Popen(["sleep", "60"])
first = holders(env, 1, 60, work=True)
wait_for(lambda: len(active(env)) == 1, what="first unit")
time.sleep(0.3)
second = holders(env, 1, 60, work=True)
wait_for(lambda: len(active(env)) == 2, what="second unit")
units = {unit["id"]: unit for unit in active(env)}
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=10)}))
paused = wait_for(lambda: [unit for unit in active(env) if unit["paused"]], what="a paused unit")
assert len(paused) == 1, paused
newest = max(units.values(), key=lambda unit: unit["id"].rsplit("-", 1)[1])
oldest = min(units.values(), key=lambda unit: unit["id"].rsplit("-", 1)[1])
assert paused[0]["id"] == newest["id"], "the newest unit must be the one paused"
assert state_of(newest["pid"]) == "T", state_of(newest["pid"])
assert state_of(oldest["pid"]) != "T", "the last running unit must keep running"
assert state_of(outside.pid) != "T" and nice_of(outside.pid) == nice_of(os.getpid()), \
    "an outside process must never be signalled or reniced"
assert nice_of(oldest["pid"]) == 19, "running work must be lowered under contention"
time.sleep(1.5)
assert len([unit for unit in active(env) if unit["paused"]]) == 1, "never pause the last running unit"
third = holders(env, 1, 1)
time.sleep(1.5)
assert len(active(env)) == 2, "nothing new starts while a unit is paused"
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=0.5)}))
wait_for(lambda: not [unit for unit in active(env) if unit["paused"]], what="the paused unit to continue")
assert state_of(newest["pid"]) != "T", "the paused unit must continue once calm"
third[0].wait(timeout=30)
assert third[0].returncode == 0

# 6. A holder that dies while its unit is paused leaves no stopped orphan:
#    the next controller continues the tree and drops the unit.
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=10)}))
paused = wait_for(lambda: [unit for unit in active(env) if unit["paused"]], what="a second pause")
victim = next(proc for proc in first + second if proc.pid == int(paused[0]["id"].split("-")[1]))
victim.kill()
victim.wait()
fixture.write_text(json.dumps({"hardware": pc, "sample": calm(4, runnable=0.5)}))
wait_for(lambda: state_of(paused[0]["pid"]) not in ("T", ""), what="the orphan to continue")
wait_for(lambda: len(active(env)) == 1, what="the stale unit to go")
os.kill(paused[0]["pid"], signal.SIGTERM)

# 7. A holder forwards TERM (continuing first) and returns the child's status.
survivor = next(proc for proc in first + second if proc.poll() is None)
survivor.send_signal(signal.SIGTERM)
assert survivor.wait(timeout=10) in (143, -15, 128 + 15), survivor.returncode
wait_for(lambda: not active(env), what="an empty pool")
outside.kill()
outside.wait()
# 8. A controller pass run from inside a governed unit's tree (a nested
#    holder, such as a lab started by a test suite) never stops that tree:
#    stopping it would stop the pass itself while it holds control.lock, so no
#    pass would ever run again and every queued unit would wait forever.  The
#    pass pauses another unit instead and completes.
root, fixture, env = case("occasional", pc, calm(4))
older = holders(env, 1, 60, work=True)
wait_for(lambda: len(active(env)) == 1, what="the older unit")
time.sleep(0.3)
marker = root / "controller-done"
CONTROLLER = """import json, os, sys, time
sys.path.insert(0, sys.argv[1])
import fm_governor as g
fixture, marker, crowded = sys.argv[2], sys.argv[3], json.loads(sys.argv[4])
root = g.governor_dir()
deadline = time.monotonic() + 20
while len([u for u in g.units(root) if u.get("state") == "active"]) < 2 and time.monotonic() < deadline:
    time.sleep(0.05)
lock = g.Lock(root / "control.lock")
with open(fixture, "w") as handle:
    json.dump(crowded, handle)
state = g.read_json(root / "state.json", {})
state.update(level="critical", level_since=time.time() - 600, last_action_at=0, profile="occasional")
g.write_json(root / "state.json", state)
done = g.control_pass("occasional", root)
lock.close()
with open(marker, "w") as handle:
    handle.write(done.get("last_action") or "")
"""
crowded = {"hardware": pc, "sample": calm(4, runnable=10)}
newer = subprocess.Popen([sys.executable, "-B", cli, "run", "test", "--", sys.executable, "-c", CONTROLLER,
                          os.path.dirname(cli), str(fixture), str(marker), json.dumps(crowded)],
                         env=env, stderr=subprocess.DEVNULL)
try:
    finished = wait_for(lambda: marker.exists(), seconds=30, what="the nested controller pass to finish")
    older_unit = next(unit for unit in active(env) if unit["pid"] and unit["id"].split("-")[1] == str(older[0].pid))
    assert marker.read_text() == f"paused test {older_unit['id']}", marker.read_text()
    assert state_of(older_unit["pid"]) == "T", "the pass must pause the unit outside its own tree"
finally:
    for proc in older + [newer]:
        for child in subprocess.run(["pgrep", "-P", str(proc.pid)], capture_output=True,
                                    text=True).stdout.split():
            try:
                os.kill(int(child), signal.SIGCONT)
            except OSError:
                pass
        if proc.poll() is None:
            proc.terminate()
    for proc in older + [newer]:
        proc.wait(timeout=20)

# 9. A controller stopped while it holds control.lock (a holder running a
#    governor from before case 8, whose pass stopped its own tree) is
#    continued by another holder once passes have stalled, so the pool never
#    freezes for good.
if sys.platform.startswith("linux"):
    root, fixture, env = case("occasional", pc, calm(4))
    worker = holders(env, 1, 60, work=True)
    wait_for(lambda: len(active(env)) == 1, what="a working unit")
    STALLED = """import fcntl, json, os, signal, sys, time
pool = sys.argv[1]
handle = open(os.path.join(pool, "control.lock"), "a+")
fcntl.flock(handle, fcntl.LOCK_EX)
with open(os.path.join(pool, "state.json")) as source:
    state = json.load(source)
state["at"] = time.time() - 3600
with open(os.path.join(pool, "state.json"), "w") as target:
    json.dump(state, target)
os.kill(os.getpid(), signal.SIGSTOP)
"""
    stalled = subprocess.Popen([sys.executable, "-c", STALLED, env["FM_GOVERNOR_DIR"]])
    try:
        wait_for(lambda: stalled.poll() is not None, seconds=30,
                 what="a holder to continue the stopped controller")
        wait_for(lambda: time.time() - json.loads((Path(env["FM_GOVERNOR_DIR"]) / "state.json")
                                                  .read_text()).get("at", 0) < 5,
                 what="controller passes to resume")
    finally:
        if stalled.poll() is None:
            os.kill(stalled.pid, signal.SIGCONT)
            stalled.kill()
            stalled.wait()
        for proc in worker:
            proc.terminate()
        for proc in worker:
            proc.wait(timeout=20)

# 10. A queued unit whose holder is stopped (its tree stopped from outside,
#     or a holder whose own pass stopped it) cannot take its turn: the unit
#     behind it starts instead of waiting behind it for good.
root, fixture, env = case("occasional", pc, calm(4, runnable=10))
working = holders(env, 1, 60, work=True)
wait_for(lambda: len(active(env)) == 1, what="a working unit")


def queued(env):
    return [unit for unit in status(env)["units"] if unit["state"] == "queued"]


stalled = holders(env, 1, 30)
wait_for(lambda: len(queued(env)) == 1, what="a queued unit")


def admission_owner(pool):
    """The pid holding the pool's admission.lock, where /proc/locks tells it."""
    try:
        info = os.stat(pool / "admission.lock")
        lines = Path("/proc/locks").read_text().splitlines()
    except OSError:
        return None
    for line in lines:
        fields = line.split()
        if len(fields) > 5 and fields[5].endswith(f":{info.st_ino}"):
            return int(fields[4])
    return None


# Stop it between polls: stopped inside admission.lock it would be continued
# by the next waiter (case 14), which is a different scenario.
while True:
    os.kill(stalled[0].pid, signal.SIGSTOP)
    if admission_owner(Path(env["FM_GOVERNOR_DIR"])) != stalled[0].pid:
        break
    os.kill(stalled[0].pid, signal.SIGCONT)
    time.sleep(0.05)
behind = holders(env, 1, 30)
try:
    wait_for(lambda: len(queued(env)) == 2, what="a unit queued behind it")
    stop(working)
    wait_for(lambda: [unit for unit in active(env) if unit["id"].split("-")[1] == str(behind[0].pid)],
             seconds=30, what="the unit behind a stopped holder to start")
    assert [unit["id"].split("-")[1] for unit in queued(env)] == [str(stalled[0].pid)], queued(env)
finally:
    os.kill(stalled[0].pid, signal.SIGCONT)
    stop(stalled + behind)

# 10b. A queued unit whose live holder never takes the turn these rules
#      grant (an older governor's holder refuses it) yields after the stalled
#      head interval: the unit behind it starts instead of waiting for good.
root, fixture, env = case("occasional", pc, calm(4, runnable=0.5))
pool = Path(env["FM_GOVERNOR_DIR"])
(pool / "units").mkdir(parents=True, exist_ok=True)
silent = subprocess.Popen([sys.executable, "-c", (
    "import fcntl, sys, time; handle = open(sys.argv[1], 'w'); fcntl.flock(handle, fcntl.LOCK_EX); "
    "print('held', flush=True); time.sleep(120)"), str(pool / "units" / "test-1-1.lock")],
    stdout=subprocess.PIPE, text=True)
try:
    assert silent.stdout.readline().strip() == "held"
    (pool / "units" / "test-1-1.json").write_text(json.dumps(
        {"id": "test-1-1", "kind": "test", "owner": "older", "holder": silent.pid, "parent": None,
         "priority": 1, "queued_at": time.time() - 60, "state": "queued"}))
    behind = holders(env, 1, 30)
    try:
        wait_for(lambda: [unit for unit in active(env) if unit["id"].split("-")[1] == str(behind[0].pid)],
                 seconds=30, what="the unit behind a head that never takes its granted turn to start")
        assert [unit["id"] for unit in queued(env)] == ["test-1-1"], queued(env)
    finally:
        stop(behind)
finally:
    silent.kill()
    silent.wait()

# 11. A job that runs the Firstmate linter, which admits its own local
#     ShellCheck stage, starts at once under contention instead of queueing
#     as a whole job; a script without that admission call still queues.
root, fixture, env = case("occasional", pc, calm(4, runnable=10))
working = holders(env, 1, 60, work=True)
tools = root / "tools"
tools.mkdir()
(tools / "fm-lint.sh").write_text('#!/usr/bin/env bash\n'
                                  '# exec python3 -B "$SELF_DIR/fm-governor.py" run lint -- "$@"\n'
                                  'echo linted\n')
(tools / "other.sh").write_text('#!/usr/bin/env bash\necho ran\n')
ordinary = []
try:
    wait_for(lambda: len(active(env)) == 1, what="a working unit")
    linted = subprocess.run([sys.executable, "-B", cli, "run", "job", "--", "bash", str(tools / "fm-lint.sh")],
                            env=env, capture_output=True, text=True, timeout=20)
    assert linted.returncode == 0 and linted.stdout == "linted\n", (linted.returncode, linted.stdout)
    ordinary.append(subprocess.Popen([sys.executable, "-B", cli, "run", "job", "--", "bash", str(tools / "other.sh")],
                                     env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    wait_for(lambda: [unit for unit in status(env)["units"] if unit["state"] == "queued"],
             what="an ordinary job to queue")
finally:
    stop(ordinary + working)

# 12. A unit measured idle commits no memory beyond what it holds: three
#     idle long-lived jobs (a soak run, jobs waiting on the remote test host)
#     do not keep an agent session from starting, while the same jobs at
#     work still reserve their learned peak.
# Two short pauses in a long run must not subtract the intervening work.
# Drive the holder with exact ticks so scheduling delays cannot mask an
# inflated estimate. Keep the real private unit records and cost learner.
def resume_accounting():
    from types import SimpleNamespace
    from unittest.mock import patch
    root, _, env = case("occasional", pc, calm(4))
    pool = Path(env["FM_GOVERNOR_DIR"])
    clock = [0.0]
    def sleep(_):
        clock[0] += 1
    def wait4(pid, _):
        if clock[0] < 18:
            return 0, 0, None
        return pid, 0, SimpleNamespace(ru_utime=5.0, ru_stime=1.0, ru_maxrss=1024)
    def tick(_, directory):
        path, = (directory / "units").glob("lint-*.json")
        record = json.loads(path.read_text())
        if clock[0] in (3, 9):
            record["paused"] = 1000 + clock[0]
        else:
            record.pop("paused", None)
        gov.write_json(path, record)

    env["FM_GOVERNOR_TIME_SCALE"] = "1"
    child = SimpleNamespace(pid=4321, poll=lambda: 0)
    with patch.dict(os.environ, env, clear=True), patch.object(gov, "_HARDWARE", pc), \
            patch.object(gov, "wait_admission", return_value=None), patch.object(gov, "tick", tick), \
            patch.object(gov, "processes", return_value={}), patch.object(gov.os, "wait4", wait4), \
            patch.object(gov.subprocess, "Popen", return_value=child), \
            patch.object(gov.time, "sleep", sleep), patch.object(gov.time, "time", lambda: 1000 + clock[0]), \
            patch.object(gov.time, "monotonic", lambda: clock[0]):
        assert gov.run("lint", ["fixture"]) == 0
        actual = gov.costs(pool)["lint"]
        assert actual["cpu"] == 0.5, ("6 CPU seconds in 12 active seconds", actual)
        poisoned = dict(cpu=5.056, memory_gib=3.79, runs=32)
        gov.write_json(pool / "costs.json", {"lint": poisoned})
        restored = gov.costs(pool)["lint"]
        assert restored == dict(poisoned, cpu=gov.PRIORS["lint"][0]), restored
        gov.learn(pool, "lint", 0.5, 4 * GIB)
        assert gov.costs(pool)["lint"] == dict(cpu=0.85, memory_gib=4.0, runs=33)
        gov.learn(pool, "lint", 80, 5 * GIB)
        assert gov.costs(pool)["lint"] == dict(cpu=0.85, memory_gib=5.0, runs=34)


resume_accounting()

def idle_burst():
    from unittest.mock import patch
    # Model a brief observer wake after a long quiet period. Reclassifying
    # the observer as heavy stopped the only test for nearly three minutes.
    job = dict(id="observer", kind="job", state="active", pid=42, identity="observer")
    table = {42: (1, "S", 0, 0, "observer")}
    tracked = {}
    tick = gov.timing("tick")
    budget = gov.IDLE_CPU * tick
    now = 1000
    used = 0.0
    def sample(cost, interval=tick):
        nonlocal now, used
        used += cost
        now += interval
        with patch.object(gov, "tree_cpu", return_value=used):
            return gov.track_idle(tracked, [job], table, now)
    assert sample(0) == []
    assert sample(0, gov.timing("idle_after")) == ["observer"]
    assert sample(0.16 * tick / 3) == ["observer"], "one small wake reset a full idle window"
    assert sample(0.16 * tick / 3) == [], "back-to-back overages must count as work"
    assert sample(0, gov.timing("idle_after")) == ["observer"]
    assert sample(2.1 * budget) == [], "an old quiet period hid a real workload"
    assert sample(0, gov.timing("idle_after")) == ["observer"]
    assert sample(-budget) == [], "a lost CPU measurement reused the previous window"
    assert sample(0, gov.timing("idle_after")) == ["observer"]
    table[42] = (1, "R", 0, 0, "observer")
    assert sample(1.1 * budget) == [], "a runnable process spent another interval's allowance"
    assert gov.track_idle(tracked, [], {}, now + tick) == []
    assert not tracked.get("unit_quiet_unused")


idle_burst()

learned = {"job": {"cpu": 1.2, "memory_gib": 1.7, "runs": 9}}
jobs = [{"id": f"job-{n}", "kind": "job", "state": "active"} for n in range(3)]
session = {"id": "candidate", "kind": "session", "memory": 1.0 * GIB}
ok, reason, numbers = gov.evaluate("occasional", jobs, session,
                                   calm(3.3, idle_units=[job["id"] for job in jobs]), learned, "ok", pc, {})
assert ok, (reason, numbers)
ok, reason, numbers = gov.evaluate("occasional", jobs, session, calm(3.3), learned, "ok", pc, {})
assert not ok and reason == "memory kept for the owner", (reason, numbers)

# 12b. A unit watched long enough commits its own peak, not its kind's: a job
#      that has held 30 MB for its whole settle window no longer reserves the
#      1.7 GiB its kind learned, while one first seen still does.
table = {101: (1, "S", 0.0, 30 << 20, "id-101")}
job = {"id": "job-remote", "kind": "job", "state": "active", "pid": 101, "identity": "id-101"}
tracked = {}
assert gov.track_peaks(tracked, [job], table, 1000.0) == {}, "a unit first seen has no settled peak yet"
settled = gov.track_peaks(tracked, [job], table, 1000.0 + gov.timing("memory_settle"))
assert settled == {"job-remote": 30 << 20}, settled
ok, reason, numbers = gov.evaluate("occasional", [job], session, calm(2.6, settled_memory=settled),
                                   learned, "ok", pc, table)
assert ok, (reason, numbers)
ok, reason, numbers = gov.evaluate("occasional", [job], session, calm(2.6), learned, "ok", pc, table)
assert not ok and reason == "memory kept for the owner", (reason, numbers)
gov.track_peaks(tracked, [], table, 2000.0)
assert gov.track_peaks(tracked, [job], table, 2000.0 + gov.timing("memory_settle") / 2) == {}, \
    "a unit missing from a pass (paused) must start its window over"

# 12d. A unit paused while idle keeps its idle window, and a paused idle unit
#      holds no heavy work back: an older governor that counts every heavy
#      unit as working paused a job waiting on the remote host every few
#      seconds, restarting its window, so the queue never moved.
sleeper = subprocess.Popen(["sleep", "300"])
try:
    # This table is reused for a simulated three-minute interval. On a
    # busy host the newly created sleeper can still be runnable at first.
    def sleeping_table():
        table = gov.processes()
        return table if table[sleeper.pid][1] == "S" else None
    table = wait_for(sleeping_table, what="the idle fixture to enter sleep")
    job = {"id": "job-waiting", "kind": "job", "state": "active", "pid": sleeper.pid,
           "identity": table[sleeper.pid][4]}
    tracked, window = {}, gov.timing("idle_after")
    assert gov.track_idle(tracked, [job], table, 1000.0) == []
    assert gov.track_idle(tracked, [job], table, 1000.0 + window / 2) == []
    held = dict(job, paused=1000.0 + window / 2)
    assert gov.track_idle(tracked, [], table, 1000.0 + window * 0.75, [held]) == [], \
        "a unit paused before its window ends is not idle yet"
    assert "job-waiting" in tracked["unit_quiet"], "a paused unit lost its idle window"
    # An older governor's pass rewrites unit_cpu without its paused units.
    tracked["unit_cpu"] = {}
    assert gov.track_idle(tracked, [], table, 1000.0 + window + 1, [held]) == ["job-waiting"], tracked
    assert gov.track_idle(tracked, [job], table, 1000.0 + window + 2) == ["job-waiting"], \
        "a continued idle unit must stay idle"
    # A recent pass by this version supplies its idle units when the last
    # pass came from an older governor that never measured them.
    now = time.time()
    record = tracked["unit_quiet"]["job-waiting"]
    tracked["unit_quiet"]["job-waiting"] = [record[0], now - 5, now - 5 - window - 1, record[3], record[4]]
    tracked["sample"] = calm(2.6)
    assert gov.pass_sample(tracked)["idle_units"] == ["job-waiting"], gov.pass_sample(tracked)
    tracked["unit_quiet"]["job-waiting"][1] = now - gov.timing("idle_fresh") - 5
    assert gov.pass_sample(tracked)["idle_units"] == [], "a stale measurement must not make a unit idle"
    # A paused unit keeps its memory window too, so a job paused every few
    # seconds still settles to its own peak.
    peaks = {}
    gov.track_peaks(peaks, [job], table, 1000.0)
    peaks["unit_peak"] = {}
    settled = gov.track_peaks(peaks, [], table, 1000.0 + gov.timing("memory_settle"), [held])
    assert list(settled) == ["job-waiting"], ("a paused unit lost its memory window", peaks)
    candidate = {"id": "candidate", "kind": "test"}
    ok, reason, numbers = gov.evaluate("occasional", [held], candidate,
                                       calm(2.6, idle_units=["job-waiting"]), learned, "high", pc, table)
    assert ok and reason.startswith("progress"), (reason, numbers)
    ok, reason, numbers = gov.evaluate("occasional", [held], candidate, calm(2.6), learned, "high", pc, table)
    assert not ok, "a paused unit not measured idle must still hold heavy work back"
finally:
    sleeper.kill()
    sleeper.wait()

# 12e. A job and the linter it waits for must not compete with each other.
# Exercise the real signal paths in a private pool, including a mixed-version
# discharge where both a parent and its child already have pause records.
def nested_progress():
    root, _, env = case("occasional", pc, calm(4, runnable=12))
    units = root / "pool" / "units"
    units.mkdir(parents=True)
    wrapper = subprocess.Popen([sys.executable, "-c",
        "import subprocess; child = subprocess.Popen(['sleep', '120']); "
        "print(child.pid, flush=True); child.wait()"], stdout=subprocess.PIPE, text=True)
    child = int(wrapper.stdout.readline())
    peer = subprocess.Popen(["sleep", "120"])
    locks = []
    try:
        table = gov.processes()
        def register(key, kind, pid, since, parent=None):
            locks.append(gov.Lock(units / (key + ".lock")))
            return dict(id=key, kind=kind, pid=pid, identity=table[pid][4], state="active",
                        admitted_at=since, parent=parent, lowered=True)

        def tick(*records):
            for record in records:
                gov.write_json(units / (record["id"] + ".json"), record)
            gov.write_json(units.parent / "state.json", dict(level="critical", level_since=time.time()-600))
            step = subprocess.run([sys.executable, "-B", cli, "tick"], env=env, text=True,
                                  capture_output=True, timeout=25, check=True)
            return json.loads(step.stdout).get("last_action")

        job = register("wrapper", "job", wrapper.pid, 1)
        lint = register("nested", "lint", child, 2, job["id"])
        action = tick(job, lint)
        assert action is None, ("stopped the only useful work", action)
        os.kill(child, signal.SIGSTOP)
        wait_for(lambda: state_of(child) == "T", what="a paused linter")
        action = tick(job, dict(lint, paused=10))
        assert action == "continued lint nested", ("the waiting wrapper kept its child stopped", action)
        wait_for(lambda: state_of(child) != "T", what="the nested linter to resume")

        os.kill(child, signal.SIGSTOP)
        wrapper.send_signal(signal.SIGSTOP)
        wait_for(lambda: state_of(wrapper.pid) == state_of(child) == "T", what="two nested pauses")
        action = tick(dict(job, paused=20), dict(lint, paused=10))
        assert action == "continued job wrapper", action
        wait_for(lambda: state_of(wrapper.pid) != "T", what="the wrapper to resume first")
        assert state_of(child) == "T", "resuming the wrapper also released a separately paused child"
        assert tick(job, dict(lint, paused=10)) == "continued lint nested"
        wait_for(lambda: state_of(child) != "T", what="the child to resume independently")
        other = register("peer", "test", peer.pid, 3)
        wrapper.send_signal(signal.SIGSTOP)
        os.kill(child, signal.SIGSTOP)
        wait_for(lambda: state_of(wrapper.pid) == state_of(child) == "T", what="interrupted stop")
        tick(dict(job, paused=20, pause_pending=True), dict(lint, paused=10), other)
        wait_for(lambda: state_of(wrapper.pid) != "T", what="interrupted parent to recover")
        assert state_of(child) == "T", "crash recovery released a separately paused child"
        os.kill(child, signal.SIGCONT)
        assert tick(job, lint, other) == "paused test peer", "independent pressure went unchecked"
        wait_for(lambda: state_of(peer.pid) == "T", what="independent test to pause")
    finally:
        for lock in locks:
            lock.close()
        for pid in (wrapper.pid, child, peer.pid):
            try:
                os.kill(pid, signal.SIGCONT)
            except ProcessLookupError:
                pass
        try:
            os.kill(child, signal.SIGTERM)
        except ProcessLookupError:
            pass
        peer.terminate()
        wrapper.wait(timeout=10)
        peer.wait(timeout=10)


nested_progress()

# 12c. A pass by an older governor publishes no settled peaks (or resets
#      them), but the windows a current pass recorded still apply to
#      admission, and a current pass's own sample stands as it is.
recorded = {"sample": calm(2.6), "unit_memory": {"job-remote": [30 << 20, time.time() - gov.timing("memory_settle") - 1],
                                                  "job-new": [30 << 20, time.time()]}}
assert gov.pass_sample(recorded)["settled_memory"] == {"job-remote": 30 << 20}, gov.pass_sample(recorded)
current = {"sample": calm(2.6, settled_memory={}, governor=gov.PASS_FORMAT), "unit_memory": recorded["unit_memory"]}
assert gov.pass_sample(current)["settled_memory"] == {}, "a current pass's own settled peaks stand"
# A recent pass by an older governor, even one that records its own peaks,
# does not stand in for a pass by this version.
_legacy_root, _legacy_fixture, legacy_env = case("occasional", pc, calm(2.6))
legacy_pool = Path(legacy_env["FM_GOVERNOR_DIR"])
gov.write_json(legacy_pool / "state.json", {"profile": "occasional", "at": time.time(), "sample": calm(2.6),
                                            "unit_peak": {}})
saved = {name: os.environ.get(name) for name in ("FM_GOVERNOR_DIR", "FM_GOVERNOR_FIXTURE")}
os.environ.update({name: legacy_env[name] for name in saved if name in legacy_env})
try:
    passed = gov.tick("occasional", legacy_pool)
    assert passed["sample"].get("governor") == gov.PASS_FORMAT and "unit_memory" in passed, \
        "a pass must follow a recent pass by an older governor"
    assert gov.tick("occasional", legacy_pool)["at"] == passed["at"], "a recent current pass stands"
finally:
    for name, value in saved.items():
        if value is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value

# 13. A retried launch holds one reservation: the same owner's earlier
#     reservation neither counts against its retry nor stays beside the new
#     one, while another owner still sees it.
_root, fixture, env = case("occasional", pc, calm(2.0))


def admit_session(owner):
    return subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", owner,
                           "--footprint-gb", "0.6"], env=env, capture_output=True, text=True)


assert admit_session("t1").returncode == 0
retry = admit_session("t1")
assert retry.returncode == 0, retry
reservations = [unit for unit in active(env) if unit["id"].startswith("reserve-")]
assert [unit["owner"] for unit in reservations] == ["t1"], reservations
other = admit_session("t2")
assert other.returncode == 75, other

# 14. A holder stopped while it holds admission.lock (inside a tree a pass
#     paused, or stopped from outside) is continued by the next waiter, so
#     admission never blocks behind it for good.
if sys.platform.startswith("linux"):
    _root, fixture, env = case("occasional", pc, calm(4))
    pool = Path(env["FM_GOVERNOR_DIR"])
    pool.mkdir(parents=True, exist_ok=True)
    HOLD = """import fcntl, os, signal, sys
handle = open(os.path.join(sys.argv[1], "admission.lock"), "a+")
fcntl.flock(handle, fcntl.LOCK_EX)
os.kill(os.getpid(), signal.SIGSTOP)
"""
    stuck = subprocess.Popen([sys.executable, "-c", HOLD, str(pool)])
    try:
        wait_for(lambda: state_of(stuck.pid) == "T", what="a stopped lock holder")
        admitted = subprocess.run([sys.executable, "-B", cli, "admit", "session", "--owner", "t1",
                                   "--footprint-gb", "0.6"], env=env, capture_output=True, text=True, timeout=30)
        assert admitted.returncode == 0, admitted
        wait_for(lambda: stuck.poll() is not None, what="the continued holder to finish")
    finally:
        if stuck.poll() is None:
            os.kill(stuck.pid, signal.SIGCONT)
            stuck.kill()
            stuck.wait()

# 15. A wrapper inside a working job that only waits on the remote test host
#     registers as the job's nested waiting child: the job holds no heavy slot
#     while it waits, and holds it again once the wrapper exits.
_root, fixture, env = case("occasional", pc, calm(4, runnable=40))
job = holders(env, 1, 120, kind="job", work=True)
waiter = None
try:
    unit = wait_for(lambda: [u for u in active(env) if u["kind"] == "job"], what="a working job")[0]
    assert not status(env)["next_test"]["admit"], "a working job must hold the heavy slot"
    waiter = subprocess.Popen(["bash", "-c", '"$1" -B "$2" nest </dev/null >/dev/null 2>&1 & sleep 4', "waiter",
                               sys.executable, cli], env=dict(env, FM_GOVERNOR_UNIT=unit["id"]))
    wait_for(lambda: any(u["kind"] == "session" for u in active(env)), what="the nested wait")
    assert status(env)["next_test"]["admit"], status(env)["next_test"]
    waiter.wait(timeout=20)
    wait_for(lambda: not any(u["kind"] == "session" for u in active(env)), seconds=15,
             what="the nested wait to end with its wrapper")
    assert not status(env)["next_test"]["admit"], "the job must hold the slot again once the wait ends"
finally:
    if waiter is not None and waiter.poll() is None:
        waiter.kill()
        waiter.wait()
    stop(job)

# 16. Admission order is fair but bounded: an owner with nothing running
#     goes ahead of an owner with a running unit only while it queued within
#     the owner share, so a long-lived unit that never ends cannot hold its
#     owner's older queued work behind every newcomer.
root, fixture, env = case("occasional", pc, calm(4, outside=1.0))
env["FM_GOVERNOR_TIME_SCALE"] = "0.02"
share = 120.0 * 0.02


def owned(owner, kind, seconds):
    return subprocess.Popen([sys.executable, "-B", cli, "run", kind, "--owner", owner, "--",
                             sys.executable, "-c", WORK, str(seconds)], env=env, stderr=subprocess.DEVNULL)


started = []
try:
    started.append(owned("old", "job", 120))
    wait_for(lambda: len(active(env)) == 1, what="long-lived job")
    busy = owned("busy", "test", 120)
    started.append(busy)
    wait_for(lambda: len(active(env)) == 2, what="budget to fill")
    started.append(owned("old", "job", 120))
    wait_for(lambda: [u for u in status(env)["units"] if u["state"] == "queued"], what="older queued work")
    time.sleep(share + 1.0)
    started.append(owned("new", "job", 120))
    wait_for(lambda: len([u for u in status(env)["units"] if u["state"] == "queued"]) == 2,
             what="newer queued work")
    busy.terminate()
    busy.wait(timeout=20)

    def refilled():
        units = active(env)
        return units if len(units) == 2 and all(u["owner"] != "busy" for u in units) else None

    owners = sorted(u["owner"] for u in wait_for(refilled, seconds=30, what="next admission"))
    assert owners == ["old", "old"], f"older queued work must not be overtaken past the owner share: {owners}"
finally:
    for proc in started:
        if proc.poll() is None:
            proc.terminate()
    for proc in started:
        proc.wait(timeout=20)

os.environ["FM_GOVERNOR_TIME_SCALE"] = "1"
live = [{"id": "a", "owner": "old", "kind": "job", "state": "active"},
        {"id": "s", "owner": "new", "kind": "session", "state": "active"}]
first = {"id": "q1", "owner": "old", "kind": "test", "state": "queued", "queued_at": 1000.0}
within = {"id": "q2", "owner": "new", "kind": "test", "state": "queued", "queued_at": 1060.0}
beyond = {"id": "q3", "owner": "new", "kind": "test", "state": "queued", "queued_at": 1180.0}
assert [u["id"] for u in gov.ordered([first, within], live + [within])] == ["q2", "q1"], \
    "an owner with nothing running still goes first within the owner share"
assert [u["id"] for u in gov.ordered([first, beyond], live + [beyond])] == ["q1", "q3"], \
    "past the owner share the older queued unit goes first"

# 17. A live installed controller keeps the legacy flock while its policy
#     changes on disk, and a restarted controller recovers an interrupted stop.
root, fixture, env = case("occasional", build_host, calm(12))
pool = Path(env["FM_GOVERNOR_DIR"])
installed = root / "installed"
installed.mkdir()
controller_source = Path(cli).with_name("fm-governor-controller.py")
controller_entry = installed / controller_source.name
module_source = Path(cli).with_name("fm_governor.py")
module_entry = installed / module_source.name
shutil.copyfile(module_source, module_entry)
if controller_source.is_file():
    shutil.copyfile(controller_source, controller_entry)
controller_record = pool / "controller.json"
state_path = pool / "state.json"


def state():
    return json.loads(state_path.read_text())


def start_controller():
    if controller_entry.is_file():
        subprocess.run([sys.executable, "-B", str(controller_entry)], env=env, check=True, timeout=15)
        if controller_record.is_file():
            return json.loads(controller_record.read_text())["pid"]
    return None


def legacy_pause(pid):
    # The historical controller takes this lock independently of current
    # samples and can stop the newest unit while the other one is idle.
    with (pool / "control.lock").open("a") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        os.kill(pid, signal.SIGSTOP)
        return True


def ready_units():
    started = [unit for unit in active(env) if unit["pid"]]
    return started if len(started) == 2 else None


job = holders(env, 1, 240, kind="job")
lint = holders(env, 1, 240, kind="lint", work=True)
controller_pid = None
try:
    ready = wait_for(ready_units, what="both heavy units to start")
    job_unit, lint_unit = sorted(ready, key=lambda unit: unit["kind"])
    lint_pid = lint_unit["pid"]
    controller_pid = start_controller()
    wait_for(lambda: job_unit["id"] in state()["sample"].get("idle_units", []), seconds=45,
             what="the installed policy to mark the old job idle")
    updated = fixture.with_suffix(".tmp")
    updated.write_text(json.dumps({"hardware": build_host, "sample": calm(12, runnable=60)}))
    updated.replace(fixture)
    wait_for(lambda: state()["level"] == "critical", what="critical contention")
    assert not legacy_pause(lint_pid), "a legacy pass stopped lint beside an idle job"
    assert state_of(lint_pid) != "T", "the idle job must leave lint running"

    revised_module = module_entry.with_suffix(".tmp")
    revised_module.write_text(module_entry.read_text() + "\nPASS_FORMAT = 112\n")
    revised_module.replace(module_entry)
    wait_for(lambda: state()["sample"].get("governor") == 112, what="the replacement installed code to take over")
    assert not legacy_pause(lint_pid), "the historical lock was dropped across the update"

    os.kill(controller_pid, signal.SIGSTOP)
    wait_for(lambda: state_of(controller_pid) == "T", what="the installed controller to stop")
    stopped_at = state()["at"]

    def restarted_pass():
        assert start_controller() == controller_pid, "stopped controller must be recovered in place"
        return state()["at"] > stopped_at

    wait_for(restarted_pass, what="a fresh pass after the controller was stopped")
    os.kill(controller_pid, signal.SIGSTOP)
    wait_for(lambda: state_of(controller_pid) == "T", what="an interrupted pass to stop")
    lint_path = pool / "units" / (lint_unit["id"] + ".json")
    interrupted = json.loads(lint_path.read_text())
    interrupted.update(paused=time.time(), pause_pending=True)
    lint_path.write_text(json.dumps(interrupted))
    os.kill(lint_pid, signal.SIGSTOP)
    os.kill(controller_pid, signal.SIGKILL)
    dead = controller_pid

    def replacement():
        pid = start_controller()
        return pid if pid != dead else None

    controller_pid = wait_for(replacement, what="the controller to be replaced after death")
    wait_for(lambda: state_of(lint_pid) != "T" and not json.loads(lint_path.read_text()).get("paused"),
             what="lint to continue after an interrupted pause")
    assert job[0].poll() is None and lint[0].poll() is None, "the original holders must remain alive"
finally:
    if controller_pid:
        try:
            os.kill(controller_pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    stop(job + lint)

print("governor fixtures and real-process backpressure ok")
PY
pass 'Governor budgets from hardware, owner use and profile; queues, lowers and pauses only its own work'
