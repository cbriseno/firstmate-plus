#!/usr/bin/env bash
# Isolated local dispatch with fm_dispatch.py, fm_dispatch_events.py,
# fm_local_run.py, fm_dispatch_command.py, fm_dispatch_evidence.py, fm_governor.py and fm_return.py.
set -eu
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export FM_LIVE=0
export TEST_BIN="$ROOT/bin"
tmp=$(fm_test_tmproot fm-durable-dispatch)
export FM_GOVERNOR_DIR="$tmp/private-pool"
unset FM_GOVERNOR_UNIT FM_GOVERNOR_FIXTURE FM_GOVERNOR_TIME_SCALE
# A file lets the child restart the same driver after abrupt process death.
cat > "$tmp/cases.py" <<'PYCASES'
"""Exercise the isolated dispatch lane through its public interface and real processes."""
import json
import fcntl
from contextlib import closing, contextmanager
from functools import partial
import os
from dataclasses import replace
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

BIN = Path(os.environ["TEST_BIN"])
sys.path.insert(0, str(BIN))

from fm_dispatch import Admission, Decision, Denial, Dispatch, capture_order, order_from
from fm_local_run import CombinedReturn, LocalRun, ReturnedCommit
from fm_dispatch_events import HomeControls, serve
from fm_watchd_fs import DirSpec, ScanAdapter
import fm_governor as gov


def git(path, *args):
    return subprocess.check_output(["git", "-C", path, *args], text=True).strip()


def view(*ids):
    return {"tasks": [{"id": task, "kind": "ship", "state": "queued"} for task in ids]}


# The deadline owner is the direct parent. Confirm the exact disposable
# controller's place in this process tree before simulating a lost response.
LOSE_CONTROLLER = r"""
def interrupt_controller(root):
    import os, signal, subprocess
    controller = int((root / "controller.pid").read_text())
    parent = os.getppid()
    assert controller > 1 and controller == int(subprocess.check_output(
        ["ps", "-o", "ppid=", "-p", str(parent)]))
    os.kill(controller, signal.SIGKILL)
"""

WORKER = LOSE_CONTROLLER + r"""
from pathlib import Path
import os, signal, subprocess, sys, time
root, task = Path(sys.argv[1]), sys.argv[2]
if (root / "emit-progress").exists():
    print("unstructured worker progress", flush=True)
with (root / "launches").open("a") as log:
    print(task, file=log)
if task == "held":
    raise RuntimeError("paused work ran")
if task == "normal":
    Path("message.txt").write_text("one-time edit")
    Path("draft.txt").write_bytes(b"one-time draft\x00")
    while (root / "hold-worker").exists():
        time.sleep(.05)
if task == "urgent" and not Path("draft.txt").exists():
    Path("message.txt").write_text("staged")
    subprocess.run(["git", "add", "message.txt"], check=True)
    Path("message.txt").write_text("one-time edit")
    Path("draft.txt").write_bytes(b"one-time draft\x00")
    if (root / "return-early").exists():
        sys.exit(int((root / "return-early").read_text()))
    if (root / "interrupt-worker").exists():
        os.kill(os.getpid(), signal.SIGKILL)
    interrupt_controller(root)
    for _ in range(600):
        if (root / "release").exists():
            break
        time.sleep(.05)
    sys.exit(19)
if task == "urgent":
    assert Path("draft.txt").read_bytes() == b"one-time draft\x00"
    assert Path("message.txt").read_text() == "one-time edit"
    assert subprocess.check_output(["git", "show", ":message.txt"]) == b"staged"
Path("app.py").write_text('print("ready")\n')
subprocess.run(["git", "add", "app.py", "message.txt", "draft.txt"], check=True)
subprocess.run(["git", "-c", "user.name=Test owner", "-c", "user.email=owner@example.invalid",
                "commit", "-qm", "Finish requested change"], check=True)
if (root / "crash-after-commit").exists():
    interrupt_controller(root)
if (root / "failure-after-commit").exists():
    sys.exit(75)
"""

CHECK = LOSE_CONTROLLER + r"""
from pathlib import Path
import os, signal, subprocess, sys
root = Path(sys.argv[1])
if (root / "emit-progress").exists():
    print("unstructured check progress", flush=True)
assert subprocess.check_output([sys.executable, "-B", "app.py"]) == b"ready\n"
assert Path("message.txt").read_text() == "one-time edit"
assert Path("draft.txt").read_bytes() == b"one-time draft\x00"
if (root/"lane/current").resolve() == Path.cwd():
    if (root / "crash-after-switch").exists():
        (root / "crash-after-switch").unlink()
        interrupt_controller(root)
    if (root / "reject").exists():
        sys.exit(7)
"""


def lane(root):
    base = (root / "base").read_text()
    jobs = {task: LocalRun(root / "source", base,
                           (sys.executable, "-B", str(root / "worker.py"), str(root), task),
                           (sys.executable, "-B", str(root / "check.py"), str(root)),
                           timeout=3 if (root / "short-timeout").exists() else 120,
                           retry_exit=19 if task == "urgent" else None,
                           attempts=1 if (root / "one-try").exists() else 2)
            for task in ("held", "normal", "urgent")}
    return Dispatch(root / "lane", jobs, wait_seconds=15)


def order(root):
    return json.loads((root / "order").read_text())


def after_child_exit(call):
    for _ in range(200):
        result = call()
        if result.state != "busy":
            return result
        time.sleep(.05)
    raise AssertionError("previous owner did not release the lane")


def run(root):
    engine = lane(root)
    return after_child_exit(lambda: engine.advance(lambda: order(root), lambda task: None))


def event_order(root):
    (root / 'controller.pid').write_text(str(os.getpid()))
    return order(root)


def capacity(root, task):
    if not (root / "available").exists():
        return Denial("capacity", "occupied")


def report(root, decision):
    with (root / "events").open("a") as stream:
        print(decision.state, decision.task, flush=True, file=stream)


def listen(root):
    engine = lane(root)
    engine.wait_seconds = 2
    serve(engine, partial(event_order, root), partial(capacity, root),
          [root / "order", root / "available"], root / "stop",
          notify=partial(report, root), retry_limit=30)


def governed(root):
    controls = HomeControls(root / "home")
    return replace(controls.admission, capacity=lambda _: None, confirm=None)


class Recovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="dispatch home ")
        self.addCleanup(temp.cleanup)
        root = self.root = Path(temp.name).resolve()
        source = root / "source"
        source.mkdir()
        git(source, "init", "-q", "-b", "main")
        git(source, "config", "user.name", "Test owner")
        git(source, "config", "user.email", "owner@example.invalid")
        (source / "message.txt").write_text("initial")
        git(source, "add", "message.txt")
        git(source, "commit", "-qm", "Initial project")
        (root / "base").write_text(git(source, "rev-parse", "HEAD"))
        (root / "order").write_text(json.dumps(order_from(view("held", "normal", "urgent"), paused={"held"})))
        (root / "worker.py").write_text(WORKER)
        (root / "check.py").write_text(CHECK)

    def one_core(self):
        from unittest.mock import patch
        root = self.root
        home = root / "home"
        for name in ("normal", "other"):
            brief = home / "data" / name / "brief.md"
            brief.parent.mkdir(parents=True, exist_ok=True)
            brief.write_text("Run on a free slot.\n")
        (home / "config").mkdir(exist_ok=True)
        (home / "state").mkdir(exist_ok=True)
        (home / "config/usage-profile").write_text("dedicated\n")
        fixture = root / "one-core.json"
        fixture.write_text(json.dumps(dict(hardware=dict(cores=1, memory=8 * gov.GIB),
            sample=dict(outside=0, runnable=.5, available=6 * gov.GIB, swapin=0, psi_some=None,
                        psi_full=None, pressure_level=1))))
        override = patch.dict(os.environ, FM_GOVERNOR_DIR=str(root / "pool"),
                              FM_GOVERNOR_FIXTURE=str(fixture), FM_GOVERNOR_TIME_SCALE="0.2")
        hardware = patch.object(gov, "_HARDWARE", None)
        override.start()
        hardware.start()
        self.addCleanup(override.stop)
        self.addCleanup(hardware.stop)
        return home

    def interrupt(self):
        with (self.root / "controller.log").open("ab") as log:
            child = subprocess.run([sys.executable, "-B", __file__, "drive", self.root],
                                   timeout=60, stdout=log, stderr=log)
        self.assertEqual(child.returncode, -signal.SIGKILL, (self.root / "controller.log").read_text())

    def native_home(self):
        home = self.root / "home"
        for directory in ("data", "state", "config"):
            (home / directory).mkdir(parents=True)
        (home / ".tasks.toml").write_text('backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n')
        (home / "data/projects.md").write_text("- example [local-only] - Example\n")
        (home / "data/backlog.md").write_text("## In flight\n\n## Queued\n\n## Done\n")
        env = dict(HOME=str(home), PATH=os.environ["PATH"], FM_HOME=str(home), FM_LIVE="0", FM_DIAGNOSTICS="0")

        def tasks(*args, payload=None):
            result = subprocess.run(["bash", BIN / "fm-tasks-axi.sh", *args], env=env, check=True,
                                    input=json.dumps(payload) if payload is not None else None,
                                    text=True, stdout=subprocess.PIPE, timeout=60)
            if args[0] == "work":
                return json.loads(result.stdout)
        for priority, task in enumerate(("held", "normal", "urgent")):
            tasks("add", task, task + " delivery", "--repo", "example", "--kind", "ship",
                  "--priority", str(priority))
        pause = home / "state/.pause-general"
        pause.write_text("1\nChange of course\nnormal\nurgent\n")
        return home, tasks

    def test_native_order_and_course_pause(self):
        home, tasks = self.native_home()
        pause = home / "state/.pause-general"
        self.assertEqual(capture_order(home), ["normal", "urgent"])
        tasks("update", "urgent", "--priority", "0")
        controls = HomeControls(home)
        self.assertEqual(controls.order(), ["urgent", "normal"])
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        self.assertEqual(controls.admission("urgent").code, "brief")
        (home / "data/urgent/brief.md").write_text("Test admission\n")
        slot = home / "state/occupied.meta"
        slot.write_text("kind=ship\n")
        self.assertEqual(controls.admission("urgent").code, "full")
        slot.unlink()
        self.assertIsNone(controls.admission("urgent"))
        (home / "state/urgent.meta").write_text("kind=ship\n")
        self.assertEqual(controls.admission("urgent").code, "claimed")
        (home / "state/urgent.meta").unlink()
        parked = home / "state/urgent.parked"
        parked.write_text("park_phase=parked\n")
        self.assertIn(parked, controls.inputs(["urgent"]))
        self.assertEqual(controls.admission("urgent").code, "claimed")
        parked.unlink()
        (home / "state/.autodispatch-paused").write_text("since=1\nuntil=0\nreason=operator\n")
        self.assertEqual(capture_order(home), [])
        self.assertEqual(controls.explain(["normal"])["normal"]["dispatch_pause"], "automatic")
        (home / "state/.autodispatch-paused").unlink()
        pause.unlink()
        self.assertIn("held", capture_order(home))

    def test_native_resume_preserves_independent_pause_layers_across_handoff(self):
        home, tasks = self.native_home()
        root = self.root
        brief = home / "data/normal/brief.md"
        brief.write_text("Deliver once.\n")
        course = home / "state/.pause-general"
        original = course.read_bytes()
        request = root / "request.json"
        request.write_text(json.dumps({"request": {"id": "demo", "label": "Demo", "project": "example"}}))
        tasks("presentation", "normal", "--presentation-file", str(request))
        seed = root / "aliases.json"
        seed.write_text(json.dumps({"schema": "fm-work-alias-seed.v1", "home": str(home), "entries": []}))
        tasks("work", "aliases-init", "--map", seed, "--request-id", "dispatch-alias-init-0001")
        signals = []

        def signal_scope(verb, scope):
            signals.append(scope)
            result = tasks("work", verb + ".request", payload={
                "scope": scope, "rev": tasks("work", "snapshot")["rev"],
                "request_id": f"dispatch-signal-{len(signals):08d}"})
            self.assertEqual(result["state"], "applied", result)
            self.assertEqual(result["events"][0]["event"], verb + ".confirmed")

        job = replace(lane(root).jobs["normal"], project="example")
        engine = Dispatch(root / "native", {"normal": job})
        engine.register()
        controls = HomeControls(home)
        probes = []

        def capacity(task):
            probes.append(task)
            if len(probes) == 2:
                signal_scope("pause", "req:demo")

        self.assertEqual(engine.step(controls.order, replace(controls.admission, capacity=capacity)).state, "waiting")
        self.assertEqual(controls.order(), ["urgent"])
        signal_scope("pause", "task:normal")
        signal_scope("pause", "project:example")
        successor = HomeControls(home)
        replacement = Dispatch(root / "native", {"normal": job}, completion=successor)
        replacement.require_registered()
        admission = replace(successor.admission, capacity=lambda _: None)
        signal_scope("resume", "req:demo")
        self.assertEqual(successor.order(), [])
        signal_scope("resume", "project:example")
        self.assertEqual(successor.order(), ["urgent"])
        self.assertEqual(replacement.advance(successor.order, admission).state, "idle")
        self.assertFalse((root / "launches").exists())
        signal_scope("resume", "task:normal")
        self.assertEqual(successor.order(), ["normal", "urgent"])
        self.assertEqual(replacement.advance(successor.order, admission).state, "delivered")
        self.assertEqual(replacement.advance(successor.order, admission).state, "idle")
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(course.read_bytes(), original)

    def test_last_capacity_read_cannot_override_new_native_priority(self):
        root = self.root
        home, tasks = self.native_home()
        for key in ("normal", "urgent"):
            (home / "data" / key / "brief.md").write_text("Isolated delivery\n")
        engine = lane(root)
        controls = HomeControls(home)
        probes = []
        def capacity(task):
            probes.append(task)
            if len(probes) == 2:
                tasks("update", "urgent", "--priority", "0")
        admission = replace(controls.admission, capacity=capacity)
        self.assertEqual(engine.step(controls.order, admission, now=11).state, "waiting")
        self.assertEqual(probes, ["normal", "normal"])
        self.assertFalse((root / "launches").exists())
        self.assertEqual(controls.order(), ["urgent", "normal"])
        self.assertIn(("normal", "order-refresh"), [(w["task"], w["trigger"]) for w in engine.waits()])
        # The next ordered task really starts. No previous generation was
        # consumed for the deferred checkout.
        (root / "return-early").write_text("75")
        self.assertEqual(engine.step(controls.order, admission).state, "saving")
        self.assertEqual((root / "launches").read_text(), "urgent\n")

    def test_scoped_pause_and_claim_during_last_grant(self):
        root = self.root
        home, _ = self.native_home()
        (home / "data/normal/brief.md").write_text("Isolated delivery\n")
        controls = HomeControls(home)
        engine = lane(root)
        pause = home / "state/.pause-general"
        original = pause.read_bytes()
        claim = home / "state/normal.meta"
        probes = []
        def capacity(task):
            probes.append(task)
            if len(probes) == 2:
                pause.write_text("2\nOnly urgent work\nurgent\n")
            elif len(probes) == 4:
                claim.write_text("kind=ship\n")
        admission = replace(controls.admission, capacity=capacity)
        self.assertEqual(engine.step(controls.order, admission).state, "waiting")
        self.assertEqual(controls.order(), ["urgent"])
        pause.write_bytes(original)
        self.assertEqual(engine.step(controls.order, admission).state, "waiting")
        self.assertFalse((root / "launches").exists())
        claim.unlink()
        self.assertEqual(engine.advance(controls.order, admission).state, "delivered")
        self.assertEqual(engine.receipt("normal")["attempt"], 1)
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(pause.read_bytes(), original)

    def driver(self, home, *args, code=0):
        result = subprocess.run([sys.executable, "-B", BIN / "fm-dispatch-local.py", "--home", home, *args],
                                capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, code, (result.stdout, result.stderr))
        return [json.loads(line) for line in result.stdout.splitlines()]

    def request_file(self, name, task, job):
        fields = dict(source=str(job.source), project=job.project, base=job.base, check=job.check)
        if job.returned:
            fields["returned"] = dict(bundle=str(job.returned.bundle), head=job.returned.head, paths=job.returned.paths)
        else:
            fields["worker"] = job.worker
        path = self.root / (name + ".json")
        path.write_text(json.dumps({task: fields}))
        return path

    @contextmanager
    def receiving(self, home, *initial, scan=False):
        folder = Path(tempfile.mkdtemp(dir=self.root))
        log, stop = folder / "events", folder / "stop"
        env = dict(os.environ)
        if scan:
            env["FM_WATCHD_FS"] = "scan"
        with log.open("w") as stream:
            proc = subprocess.Popen([sys.executable, "-B", BIN / "fm-dispatch-local.py", "--home", home,
                                     "run", *initial, "--until", stop], env=env, stdout=stream, stderr=stream)
            def wait_for(check):
                end = time.monotonic() + 50
                while time.monotonic() < end:
                    self.assertIsNone(proc.poll(), log.read_text())
                    if check(log.read_text()):
                        return
                    time.sleep(.05)
                self.fail(log.read_text())
            try:
                yield wait_for
            finally:
                stop.touch()
                (self.root / "hold-worker").unlink(missing_ok=True)
                proc.wait(timeout=60)
            self.assertEqual(proc.returncode, 0, log.read_text())

    def test_submit_after_idle_activates_only_the_pinned_return_and_follows_its_bundle(self):
        root = self.root
        home, _ = self.native_home()
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        (home / "data/normal/brief.md").write_text("Install the separately reviewed return.\n")
        job = replace(self.remote_result(), project="example")
        extra = self.request_file("incoming", "normal", job)
        pending = root / "transferring"
        job.returned.bundle.rename(pending)
        with self.receiving(home, scan=True) as wait_for:
            wait_for(lambda log: '"idle"' in log)
            # A board entry or a touched wake marker grants no executable work.
            (home / "state/local-dispatch/submissions.changed").write_text(extra.read_text())
            self.assertEqual(self.driver(home, "status")[0]["tasks"], [])
            for _ in range(2):
                self.assertEqual(self.driver(home, "submit", extra), [{"submitted": ["normal"]}])
            wait_for(lambda log: "waiting for the reviewed bundle" in log)
            self.assertEqual(self.driver(home, "status")[0]["tasks"][0]["attempt"], 0)
            pending.rename(job.returned.bundle)
            wait_for(lambda log: '"delivered"' in log)
        item, = self.driver(home, "status")[0]["tasks"]
        self.assertEqual((item["head"], item["attempt"], item["checkout"]), (job.returned.head, 1, "released"))
        self.assertEqual((home / "data/backlog.md").read_text().count(item["head"]), 1)
        extra.unlink()
        with self.receiving(home) as wait_for:
            wait_for(lambda log: '"idle"' in log)

    def test_submit_changed_input_survives_restart_without_executing_the_edit(self):
        root = self.root
        home, _ = self.native_home()
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        (home / "data/normal/brief.md").write_text("Run the original request.\n")
        job = replace(lane(root).jobs["normal"], project="example")
        saved = self.request_file("trusted", "normal", job)
        self.driver(home, "submit", saved)
        database = home / "state/local-dispatch/dispatch.sqlite3"
        self.assertNotIn(b"worker.py", database.read_bytes())
        replacement = root / "restored.json"
        saved.rename(replacement)
        edited = json.loads(replacement.read_text())
        edited["normal"]["worker"] = ["touch", str(root / "changed")]
        saved.write_text(json.dumps(edited))
        with self.receiving(home) as wait_for:
            wait_for(lambda log: "restore the submitted request" in log)
            before = self.driver(home, "status")[0]
            self.assertEqual(before["tasks"][0]["attempt"], 0)
            self.assertEqual(before["waits"][0]["trigger"], "request-restored")
            self.driver(home, "submit", saved, code=1)
        saved.unlink()
        with self.receiving(home) as wait_for:
            wait_for(lambda log: "restore the submitted request" in log)
            self.assertEqual(self.driver(home, "status")[0]["waits"], before["waits"])
            replacement.rename(saved)
            wait_for(lambda log: '"delivered"' in log)
        self.assertFalse((root / "changed").exists())
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(self.driver(home, "status")[0]["waits"], [])

    def test_submit_during_work_preserves_the_current_owner_and_yields_to_new_priority(self):
        root = self.root
        home, tasks = self.native_home()
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        with (home / "data/projects.md").open("a") as projects:
            projects.write("- other [local-only] - Other\n")
        tasks("add", "incoming", "New priority", "--repo", "other", "--kind", "ship", "--priority", "0")
        pause = home / "state/.pause-general"
        pause.write_text(pause.read_text() + "incoming\n")
        for task in ["normal", "incoming"]:
            (home / "data" / task / "brief.md").write_text("Check and install.\n")
        first = self.request_file("base", "normal", replace(lane(root).jobs["normal"], project="example"))
        late = self.request_file("late", "incoming", replace(self.remote_result(), project="other"))
        self.driver(home, "register", first)
        hold = root / "hold-worker"
        hold.touch()
        with self.receiving(home, first) as wait_for:
            wait_for(lambda _: (root / "launches").exists())
            self.driver(home, "register", late, code=1)
            self.driver(home, "submit", late)
            self.driver(home, "run", first, code=1)
            def observed(_):
                rows = Dispatch(home / "state/local-dispatch", {}).waits()
                return any(w["task"] == "incoming" and w["owner"] == "normal" for w in rows)
            wait_for(observed)
            hold.unlink()
            def done(log):
                deliveries = [json.loads(line)["task"] for line in log.splitlines()
                              if line.startswith("{") and '"delivered"' in line]
                if len(deliveries) != 2:
                    return False
                self.assertEqual(deliveries, ["incoming", "normal"])
                return True
            wait_for(done)
        status = self.driver(home, "status")[0]
        self.assertEqual(status["waits"], [])
        self.assertEqual([item["attempt"] for item in status["tasks"]], [1, 1])
        self.assertEqual((root / "launches").read_text(), "normal\n")
        with closing(sqlite3.connect(home / "state/local-dispatch/dispatch.sqlite3")) as db:
            self.assertEqual(db.execute("SELECT count(*) FROM submissions").fetchone()[0], 0)

    def test_submit_batch_conflicts_are_atomic_and_do_not_activate_static_work(self):
        root = self.root
        home = root / "home"
        (home / "state").mkdir(parents=True)
        job = replace(lane(root).jobs["normal"], project="example")
        first = self.request_file("first", "normal", job)
        extra = self.request_file("extra", "other", job)
        self.driver(home, "register", first)
        specs = json.loads(extra.read_text())
        specs["normal"] = dict(specs["other"], check=["false"])
        extra.write_text(json.dumps(specs))
        self.driver(home, "submit", extra, code=1)
        self.assertEqual([row["task"] for row in self.driver(home, "status")[0]["tasks"]], ["normal"])
        self.driver(home, "run", "--until", root / "stop", code=1)
        self.driver(home, "run", code=2)
        alias = root / "indirect"
        alias.symlink_to(first)
        self.driver(home, "submit", alias, code=1)
        self.assertFalse((root / "launches").exists())

    def test_registered_driver_rechecks_capacity_and_never_stores_commands(self):
        root = self.root
        home, _ = self.native_home()
        (home / "data/normal/brief.md").write_text("Deliver the registered change.\n")
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        manifest = root / "trusted requests.json"
        job = lane(root).jobs["normal"]
        task = dict(source=str(job.source), project="example", base=job.base,
                    worker=job.worker, check=job.check)
        manifest.write_text(json.dumps({"normal": task}))
        self.assertEqual(self.driver(home, "status")[0]["tasks"], [])
        self.driver(home, "run", manifest, code=1)
        self.assertFalse((root / "launches").exists())
        self.assertEqual(self.driver(home, "register", manifest), [{"registered": ["normal"]}])
        (home / "state/occupied.meta").write_text("kind=ship\n")
        self.assertEqual(self.driver(home, "run", manifest, code=75)[0]["state"], "waiting")
        status = self.driver(home, "status")[0]
        self.assertEqual(status["waits"][0]["code"], "full")
        self.assertNotIn("token", status["tasks"][0])
        self.assertNotIn("worker.py", json.dumps(status))
        (home / "state/occupied.meta").unlink()
        manifest.write_text(json.dumps({"normal": dict(task, check=["false"])}))
        self.driver(home, "run", manifest, code=1)
        self.assertFalse((root / "launches").exists())
        manifest.write_text(json.dumps({"normal": task}))
        (root / "emit-progress").touch()
        self.assertEqual([d["state"] for d in self.driver(home, "run", manifest)], ["delivered", "idle"])
        self.assertEqual(self.driver(home, "run", manifest)[0]["state"], "idle")
        item = self.driver(home, "status")[0]["tasks"][0]
        current = home / "state/local-dispatch/project-example/current"
        self.assertEqual(item["head"], git(current, "rev-parse", "HEAD"))
        self.assertEqual(item["checkout"], "released")
        self.assertEqual(list(current.parent.glob("work-*")), [])
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertNotIn("normal", capture_order(home))
        self.assertEqual((home / "data/backlog.md").read_text().count(item["head"]), 1)

    def test_driver_explains_holds_and_retains_expired_wait_ownership(self):
        home, tasks = self.native_home()
        root = self.root
        engine = Dispatch(home / "state/local-dispatch", lane(root).jobs)
        engine.register()
        tasks("hold", "normal", "--kind", "external", "--reason", "Waiting for a test device")
        denied = Denial("claimed", "worker still active", "another-worker", "worker-release", task_only=True)
        for now in (10, 910, 950):
            self.assertEqual(engine.step(lambda: ["urgent"], lambda _: denied, now=now).state, "waiting")
        self.assertEqual(engine.step(lambda: [], self.fail).state, "idle")
        report = self.driver(home, "status", "--explain", "--after", "0")[0]
        self.assertEqual(report["waits"], [])
        self.assertEqual(report["board"]["held"]["dispatch_pause"], "general")
        self.assertIsNone(report["board"]["normal"]["dispatch_pause"])
        self.assertEqual(report["board"]["normal"]["reason"], "Waiting for a test device")
        notice, = report["notices"]
        self.assertEqual((notice["task"], notice["since"], notice["owner"], notice["trigger"]),
                         ("urgent", 10, "another-worker", "worker-release"))
        self.assertFalse(self.driver(home, "status", "--after", str(notice["id"]))[0]["notices"])
        self.assertNotIn("board", self.driver(home, "status")[0])
        self.driver(home, "status", "--after", "-1", code=2)
        self.assertFalse((root / "launches").exists())

    def test_driver_rechecks_a_retained_copy_without_reexecuting_it(self):
        import shutil
        home, _ = self.native_home()
        root = self.root
        job = lane(root).jobs["normal"]
        manifest = root / "requests.json"
        (home / "data/normal/brief.md").write_text("Deliver once.\n")
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        worker = WORKER + """
exclude = subprocess.check_output(['git', 'rev-parse', '--git-path', 'info/exclude'], text=True).strip()
with Path(exclude).open('a') as stream:
    print('local-only', file=stream)
Path('local-only').write_text('keep this')
"""
        manifest.write_text(json.dumps({"normal": dict(project="example", source=str(job.source),
            base=job.base, worker=[sys.executable, "-c", worker, str(root), "normal"], check=job.check)}))
        self.driver(home, "register", manifest)
        # Invoke an actual copy with no caller-supplied bytecode suppression.
        # Both the CLI and the native board helpers must keep it clean.
        copied = root / "checked/bin"
        shutil.copytree(BIN, copied, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        result = subprocess.run([sys.executable, copied / "fm-dispatch-local.py", "--home", home,
                                 "status", "--explain"], capture_output=True, text=True, timeout=60,
                                env=dict(PATH=os.environ["PATH"], FM_LIVE="0", HOME=str(home)))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["board"]["normal"]["state"], "ready")
        self.assertFalse(list(copied.rglob("*.pyc")))
        self.driver(home, "run", manifest)
        project = home / "state/local-dispatch/project-example"
        work, = project.glob("work-*")
        self.assertEqual(self.driver(home, "reclaim", manifest, code=75)[0]["checkouts"], {"normal": "retained"})
        (work / "local-only").rename(root / "saved")
        for _ in range(2):
            self.assertEqual(self.driver(home, "reclaim", manifest)[0]["checkouts"], {"normal": "released"})
        self.assertFalse(work.exists())
        self.assertTrue((project / "current/app.py").is_file())
        self.assertEqual((root / "saved").read_text(), "keep this")
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_partial_pause_response_never_admits_a_task(self):
        from unittest.mock import patch
        from fm_dispatch import unpaused
        for reply in ("", "clear urgent\n", "clear normal\nclear normal\n"):
            with patch("fm_dispatch.subprocess.run", return_value=subprocess.CompletedProcess([], 0, reply)):
                with self.assertRaises(ValueError):
                    unpaused(self.root, ["normal", "urgent"])

    def test_busy_board_defers_the_driver_preserves_clocks_and_recovers_once(self):
        from fm_work_lock import acquire
        root = self.root
        home, _ = self.native_home()
        (home / "data/normal/brief.md").write_text("Deliver after the edit.\n")
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        job = replace(lane(root).jobs["normal"], project="example")
        manifest = root / "requests.json"
        manifest.write_text(json.dumps({"normal": dict(source=str(job.source), project=job.project,
            base=job.base, worker=job.worker, check=job.check)}))
        self.driver(home, "register", manifest)
        slot = home / "state/occupied.meta"
        slot.write_text("kind=ship\n")
        self.driver(home, "run", manifest, code=75)
        before, = self.driver(home, "status")[0]["waits"]
        self.assertEqual(before["code"], "full")
        slot.unlink()
        fd = acquire(home / "data")
        try:
            reply, = self.driver(home, "run", manifest, code=75)
            self.assertEqual((reply["state"], reply["task"]), ("waiting", None))
            report = self.driver(home, "status", "--explain")[0]
            self.assertEqual(report["board"]["normal"]["state"], "busy")
            self.assertIn(before, report["waits"])
            shared, = [row for row in report["waits"] if row["task"] is None]
            self.assertEqual((shared["owner"], shared["trigger"]), ("work", "owner-release"))
            self.assertEqual(shared["deadline"], reply["due"])
            self.assertEqual(shared["deadline"] - shared["since"], 900)
            controls = HomeControls(home)
            for delta in (0, 10):
                successor = Dispatch(home / "state/local-dispatch", {"normal": job}, completion=controls)
                decision = successor.step(controls.order, self.fail, now=shared["deadline"] + delta)
                self.assertEqual((decision.state, decision.due, controls.revision), ("waiting", None, None))
            self.assertFalse((root / "launches").exists())
        finally:
            os.close(fd)
        self.assertEqual([r["state"] for r in self.driver(home, "run", manifest)], ["delivered", "idle"])
        report = self.driver(home, "status", "--after", "0")[0]
        self.assertEqual(report["waits"], [])
        notice, = report["notices"]
        self.assertEqual((notice["task"], notice["code"], notice["since"]), (None, "busy", shared["since"]))
        self.assertEqual((root / "launches").read_text(), "normal\n")
        fd = acquire(home / "data")
        try:
            self.assertEqual(self.driver(home, "run", manifest)[0]["state"], "idle")
            self.assertEqual(self.driver(home, "status", "--after", "0")[0], report)
            self.assertEqual(successor.advance(self.fail, self.fail).state, "idle")
        finally:
            os.close(fd)

    def test_unavailable_board_preserves_old_waits_and_recovers_once(self):
        from unittest.mock import patch
        root = self.root
        controls = HomeControls(root)
        tasks = ["normal"]
        entry = lane(root)
        entry.register()
        entry.step(lambda: tasks, lambda _: Denial("capacity", "occupied"), now=1)
        old, = entry.waits()
        errors = [subprocess.TimeoutExpired("work", 60),
                  subprocess.CalledProcessError(1, "work"),
                  subprocess.CompletedProcess([], 0, "{"),
                  subprocess.CompletedProcess([], 0, '{"tasks":{},"dispatch_revision":"bad"}'),
                  subprocess.CompletedProcess([], 0, '{"tasks":[],"dispatch_revision":""}')]
        for index, problem in enumerate(errors):
            controls.revision = "stale"
            with patch("subprocess.run", side_effect=[problem]):
                result = lane(root).step(controls.order, self.fail, now=2 + index)
            self.assertEqual((result.state, result.due, controls.revision), ("waiting", 17, None))
            previous, shared = entry.waits()
            self.assertEqual(previous, old)
            self.assertEqual((shared["task"], shared["code"], shared["trigger"]),
                             (None, "unavailable", "owner-recovery"))
        with patch("subprocess.check_output", side_effect=OSError("unavailable")):
            self.assertEqual(controls.explain(tasks)["normal"]["state"], "unavailable")
        for tick in [17, 30]:
            with patch("subprocess.run", side_effect=errors[0]):
                self.assertIsNone(lane(root).step(controls.order, self.fail, now=tick).due)
        page, = entry.notices()
        self.assertEqual((page["task"], page["code"], page["since"]), (None, "unavailable", 2))
        self.assertFalse((root / "launches").exists())
        self.assertEqual(lane(root).advance(lambda: tasks, lambda _: None).state, "delivered")
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(entry.waits(), [])

    def test_old_board_lock_clock_survives_upgrade_and_read_failure(self):
        from unittest.mock import patch
        root = self.root
        (root / "lane").mkdir()
        with closing(sqlite3.connect(root / "lane/dispatch.sqlite3")) as db, db:
            db.execute("CREATE TABLE owner_wait (singleton INTEGER PRIMARY KEY, since INTEGER, notified INTEGER)")
            db.execute("INSERT INTO owner_wait VALUES(1, 4, 0)")
        engine = lane(root)
        before, = engine.waits()
        self.assertEqual((before["code"], before["deadline"]), ("busy", 19))
        controls = HomeControls(root)
        busy = subprocess.CompletedProcess([], 1, '{"state":"rejected","code":"busy"}')
        for at, response in [(17, OSError()), (19, busy), (20, OSError())]:
            with patch("subprocess.run", side_effect=[response]):
                result = lane(root).step(controls.order, self.fail, now=at)
            self.assertEqual(result.due, 19 if at == 17 else None)
        page, = engine.notices()
        self.assertEqual((page["code"], page["since"]), ("busy", 4))
        self.assertEqual(engine.waits()[0]["trigger"], "owner-recovery")
        # A rollback must still be able to clear the old row and write a
        # fresh one using the previous driver's three-column statement.
        with closing(sqlite3.connect(root / "lane/dispatch.sqlite3")) as db, db:
            db.execute("DELETE FROM owner_wait WHERE singleton=1")
            db.execute("INSERT INTO owner_wait VALUES (1, ?, 0)", (21,))
        restored, = engine.waits()
        self.assertEqual((restored["code"], restored["deadline"]), ("busy", 36))
        self.assertEqual(engine.step(lambda: [], self.fail).state, "idle")
        self.assertFalse(engine.waits())

    def test_timed_out_capacity_and_final_check_never_grant_a_launch(self):
        from unittest.mock import patch
        root = self.root
        brief = root / "data/normal/brief.md"
        brief.parent.mkdir(parents=True)
        brief.write_text("Resume when eligible.\n")
        controls = HomeControls(root)
        controls.revision = "a" * 64
        order = lambda: ["normal"]
        engine = lane(root)
        engine.register()
        with patch("subprocess.run", side_effect=subprocess.TimeoutExpired("capacity", 90)):
            self.assertEqual(engine.step(order, controls.admission, now=12).state, "waiting")
        self.assertEqual(engine.waits()[0]["trigger"], "probe-recovery")
        admitted = replace(controls.admission, capacity=lambda _: None)
        with patch("fm_dispatch_events.subprocess.run", side_effect=subprocess.TimeoutExpired("check", 60)):
            self.assertEqual(engine.step(order, admitted, now=27).state, "waiting")
        current, = engine.waits()
        self.assertEqual((current["since"], current["trigger"]), (12, "order-refresh"))
        self.assertFalse((root / "launches").exists())
        self.assertEqual(lane(root).advance(order, lambda _: None).state, "delivered")
        self.assertEqual(engine.receipt("normal")["attempt"], 1)

    def test_busy_command_keeps_a_failed_board_read_visible_across_handoff(self):
        from fm_dispatch import WorkUnavailable
        root = self.root
        engine = lane(root)
        def order():
            if (root / "read-failure").exists():
                raise WorkUnavailable()
            return ["normal"]
        def run_once(call, observe, due):
            result = call()
            (root / "read-failure").touch()
            self.assertIsNotNone(observe())
            self.assertEqual(lane(root).waits()[0]["code"], "unavailable")
            return result
        self.assertEqual(engine.advance(order, lambda _: None, foreground=run_once).state, "waiting")
        self.assertEqual(engine.status()["tasks"][0]["phase"], "candidate")
        (root / "read-failure").unlink()
        self.assertEqual(lane(root).advance(order, self.fail).state, "delivered")
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(engine.waits(), [])

    def test_native_completion_survives_a_lost_reply_and_a_pause(self):
        from unittest.mock import patch
        root = self.root
        home, tasks = self.native_home()
        (home / "data/normal/brief.md").write_text("Deliver once.\n")
        jobs = {"normal": replace(lane(root).jobs["normal"], project="example")}
        controls = HomeControls(home)
        admission = replace(controls.admission, capacity=lambda _: None)
        engine = Dispatch(root / "native", jobs, completion=controls)
        for phase in ("candidate", "installing", "installed"):
            self.assertEqual(engine.step(controls.order, admission).state, phase)
        self.assertIsNone(engine.receipt("normal"))
        tasks("hold", "normal", "--kind", "external", "--reason", "Wait for review")
        self.assertEqual(engine.advance(controls.order, admission).state, "held")
        self.assertIn("Wait for review", (home / "data/backlog.md").read_text())
        tasks("unhold", "normal")

        class LostReply(BaseException):
            pass
        publish = controls.publish
        original = subprocess.run
        def lost_native_close(argv, **kwargs):
            response = original(argv, **kwargs)
            if "done" in argv:
                response.check_returncode()
                raise subprocess.TimeoutExpired("done", 90)
            return response
        def drop(*args):
            with patch("subprocess.run", side_effect=lost_native_close):
                self.assertIsNone(publish(*args))
            raise LostReply()
        with patch.object(controls, "publish", drop), self.assertRaises(LostReply):
            engine.step(controls.order, admission)
        self.assertIsNone(engine.receipt("normal"))
        self.assertNotIn("normal", controls.order())
        successor = HomeControls(home)
        replacement = Dispatch(root / "native", jobs, completion=successor)
        with patch.object(successor, "publish", side_effect=AssertionError("repeated close")):
            self.assertEqual(replacement.advance(successor.order, successor.admission).state, "delivered")
            self.assertEqual(replacement.advance(successor.order, successor.admission).state, "idle")
        head = replacement.receipt("normal")["head"]
        self.assertEqual((home / "data/backlog.md").read_text().count(head), 1)
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_native_completion_requires_current_install_and_accepted_requirements(self):
        root = self.root
        home, _ = self.native_home()
        brief = home / "data/normal/brief.md"
        requirement = "Demonstrate the installed result."
        brief.write_text(f"# Task\n## Captain's intent\n{requirement}\n\n## Captain's requirements\n1. {requirement}\n")
        jobs = {"normal": replace(lane(root).jobs["normal"], project="example")}
        controls = HomeControls(home)
        admission = replace(controls.admission, capacity=lambda _: None)
        engine = Dispatch(root / "native", jobs, completion=controls)
        for phase in ("candidate", "installing", "installed"):
            self.assertEqual(engine.step(controls.order, admission).state, phase)
        current = root / "native/project-example/current"
        marker = current / "local-edit"
        marker.write_text("keep")
        self.assertEqual(engine.step(controls.order, admission).state, "waiting")
        self.assertEqual(engine.waits()[0]["code"], "target")
        self.assertEqual(marker.read_text(), "keep")
        marker.unlink()
        self.assertEqual(engine.step(controls.order, admission).state, "waiting")
        self.assertEqual(engine.waits()[0]["code"], "completion")
        self.assertIn("normal", controls.order())
        self.assertIsNone(engine.receipt("normal"))
        acceptance = brief.with_name("acceptance.json")
        self.assertIn(acceptance, controls.inputs(jobs))
        evidence = f"Verified installed command at {git(current, 'rev-parse', 'HEAD')}"
        acceptance.write_text(json.dumps({"requirements": [
            {"text": requirement, "status": "fulfilled", "evidence": evidence}]}))
        self.assertEqual(engine.step(controls.order, admission).state, "delivered")
        self.assertNotIn("normal", controls.order())
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def proof_setup(self):
        from fm_dispatch_evidence import Evidence
        root = self.root
        home, _ = self.native_home()
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        brief = home / "data/normal/brief.md"
        brief.write_text("# Task\n## Captain's intent\nPrint the readiness message.\nRetain the draft bytes.\n\n"
                         "## Captain's requirements\n1. Print the readiness message.\n2. Retain the draft bytes.\n")
        checker = root / "approved verifier"
        checker.write_text(r"""#!/usr/bin/env python3
from pathlib import Path
import json, os, subprocess, sys
log = Path(sys.argv[1])
stage = os.environ["FM_CHECK_PHASE"]
with log.open("a") as output:
    print(stage, file=output)
assert subprocess.check_output([sys.executable, "-B", "app.py"]) == b"ready\n"
assert Path("draft.txt").read_bytes() == b"one-time draft\x00"
head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
assert os.environ["FM_CHECK_HEAD"] == head
if stage == "candidate":
    assert "FM_CHECK_REPORT" not in os.environ
    sys.exit(0)
assert (Path.home() / "current").resolve() == Path.cwd()
mode = sys.argv[2]
rows = [dict(text="Print the readiness message.", status="fulfilled", evidence="Installed program printed ready."),
        dict(text="Retain the draft bytes.", status="fulfilled", evidence="Installed binary draft matched including NUL.")]
if mode == "missing":
    sys.exit(0)
if mode == "partial":
    rows.pop()
if mode == "wrong":
    head = "0" * 40
if mode == "human":
    rows[0]["status"] = "open"
report = dict(task=os.environ["FM_CHECK_TASK"], head=head, requirements=rows)
Path(os.environ["FM_CHECK_REPORT"]).write_text(json.dumps(report))
""")
        checker.chmod(0o700)
        proof = Evidence.pin(home, "normal", checker)
        job = replace(lane(root).jobs["normal"], project="example", evidence=proof,
                      check=(str(checker), str(root / "checks"), "complete"))
        return home, brief, checker, job

    def test_evidence_program_closes_a_submitted_installation_once(self):
        import hashlib
        home, brief, checker, job = self.proof_setup()
        manifest = self.request_file("proof", "normal", job)
        spec = json.loads(manifest.read_text())
        spec["normal"]["check"] = dict(evidence_program=str(checker), args=job.check[1:])
        manifest.write_text(json.dumps(spec))
        self.driver(home, "submit", manifest)
        with self.receiving(home) as wait_for:
            wait_for(lambda log: '"delivered"' in log)
        current = home / "state/local-dispatch/project-example/current"
        head = git(current, "rev-parse", "HEAD")
        result = json.loads(brief.with_name("acceptance.json").read_text())
        self.assertEqual((result["task"], result["head"]), ("normal", head))
        self.assertEqual(result["brief_sha256"], hashlib.sha256(brief.read_bytes()).hexdigest())
        self.assertEqual(result["verifier_sha256"], hashlib.sha256(checker.read_bytes()).hexdigest())
        self.assertEqual([r["status"] for r in result["requirements"]], ["fulfilled", "fulfilled"])
        self.assertEqual(self.driver(home, "run", manifest)[0]["state"], "idle")
        self.assertEqual((self.root / "checks").read_text().splitlines(), ["candidate", "installed"])
        self.assertEqual((home / "data/backlog.md").read_text().count(head), 1)

    def test_evidence_rejects_incomplete_unproven_or_foreign_results(self):
        home, brief, checker, job = self.proof_setup()
        for mode in ("missing", "partial", "wrong", "human"):
            candidate = replace(job, check=(*job.check[:2], mode))
            engine = Dispatch(self.root / mode, {"normal": candidate}, completion=HomeControls(home))
            result = engine.advance(lambda: ["normal"], lambda _: None)
            self.assertEqual(result.state, "blocked", (mode, result))
            self.assertFalse(os.path.lexists(self.root / mode / "project-example/current"))
            self.assertIsNone(engine.receipt("normal"))
            self.assertFalse(brief.with_name("acceptance.json").exists())

    def test_evidence_respects_preexisting_open_decisions_and_survives_restart(self):
        from fm_dispatch_evidence import Evidence
        from unittest.mock import patch
        home, brief, checker, job = self.proof_setup()
        acceptance = brief.with_name("acceptance.json")
        manual = '{"requirements":[{"status":"open","evidence":"Awaiting operator review"}]}\n'
        acceptance.write_text(manual)
        controls = HomeControls(home)
        def reopen():
            return Dispatch(self.root / "protected", {"normal": job}, completion=controls)
        engine = reopen()
        self.assertEqual(engine.advance(controls.order, controls.admission).state, "waiting")
        self.assertEqual(engine.waits()[0]["code"], "evidence")
        self.assertEqual(acceptance.read_text(), manual)
        self.assertEqual(engine.status()["tasks"][0]["phase"], "installed")
        acceptance.rename(self.root / "prior-manual-record")
        original = Evidence.file
        def interrupt(*args):
            original(*args)
            raise SystemExit(35)
        with patch.object(Evidence, "file", interrupt), self.assertRaises(SystemExit):
            reopen().advance(controls.order, controls.admission)
        self.assertEqual(reopen().status()["tasks"][0]["phase"], "installed")
        before = acceptance.stat()
        self.assertEqual(reopen().advance(controls.order, controls.admission).state, "delivered")
        self.assertTrue(os.path.samestat(before, acceptance.stat()))
        self.assertEqual(json.loads(acceptance.read_text())["head"], reopen().receipt("normal")["head"])
        self.assertEqual((self.root / "checks").read_text().splitlines(), ["candidate", "installed"])
        self.assertEqual((self.root / "launches").read_text(), "normal\n")

    def test_evidence_rechecks_scope_and_program_after_registration(self):
        home, brief, checker, job = self.proof_setup()
        controls = HomeControls(home)
        engine = Dispatch(self.root / "pin", {"normal": job}, completion=controls)
        engine.register()
        original = brief.read_bytes()
        brief.write_bytes(original + b"New requirement\n")
        self.assertEqual(engine.step(controls.order, controls.admission).state, "waiting")
        self.assertFalse((self.root / "launches").exists())
        brief.write_bytes(original)
        self.assertEqual(engine.step(controls.order, controls.admission).state, "candidate")
        checker.write_text("#!/bin/sh\nexit 0\n")
        self.assertEqual(engine.advance(controls.order, controls.admission).state, "blocked")
        self.assertFalse((self.root / "checks").exists())
        self.assertFalse(brief.with_name("acceptance.json").exists())

    def test_driver_respects_home_ownership_and_rejects_ambiguous_work(self):
        home, _ = self.native_home()
        manifest = self.root / "requests.json"
        for invalid in ('{"a":{}, "a":{}}', '{"../task":{}}', '{}'):
            manifest.write_text(invalid)
            self.driver(home, "register", manifest, code=1)
        lock = home / "state/.lock"
        lock.write_text("existing owner\n")
        self.driver(home, "register", manifest, code=2)
        self.assertEqual(HomeControls(home).order(), [])
        self.assertEqual(lock.read_text(), "existing owner\n")
        self.assertFalse((home / "state/local-dispatch").exists())

    def test_foreground_driver_receives_one_return_when_the_file_arrives(self):
        self.receive_on_arrival(self.remote_result())

    def test_foreground_driver_waits_for_the_last_contribution_and_closes_once(self):
        self.receive_on_arrival(self.sibling_results())

    def receive_on_arrival(self, job):
        root = self.root
        home, _ = self.native_home()
        (home / "data/normal/brief.md").write_text("Verify the approved return.\n")
        (home / "config/usage-profile").write_text("off\n")
        (home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        manifest = root / "requests.json"
        pending = root / "pending"
        parts = job.returned.parts
        items = [dict(bundle=str(p.bundle), head=p.head, paths=p.paths) for p in parts]
        returned = items[0] if len(parts) == 1 else dict(
            parts=items, name=job.returned.name, email=job.returned.email)
        parts[-1].bundle.rename(pending)
        manifest.write_text(json.dumps({"normal": dict(
            project="example", source=str(job.source), base=job.base, check=job.check,
            returned=returned)}))
        self.driver(home, "register", manifest)
        stop = root / "end"
        current = home / "state/local-dispatch/project-example/current"
        log = root / "driver.log"
        with log.open("w") as stream:
            proc = subprocess.Popen([sys.executable, "-B", BIN / "fm-dispatch-local.py", "--home", home,
                                     "run", manifest, "--until", stop], stdout=stream, stderr=stream)
            def wait_until(ready):
                for _ in range(1000):
                    if ready():
                        return
                    self.assertIsNone(proc.poll(), log.read_text())
                    time.sleep(.05)
                self.fail(log.read_text())
            try:
                wait_until(lambda: '"waiting"' in log.read_text())
                self.driver(home, "run", manifest, code=1)
                self.assertFalse(os.path.lexists(current))
                pending.rename(parts[-1].bundle)
                wait_until(lambda: '"delivered"' in log.read_text())
                if len(parts) == 1:
                    self.assertEqual(git(current, "rev-parse", "HEAD"), job.returned.head)
                else:
                    self.assertEqual(git(current, "show", "-s", "--format=%P", "HEAD").split(),
                                     [p.head for p in parts])
                    self.assertEqual((home / "data/backlog.md").read_text().count(git(current, "rev-parse", "HEAD")), 1)
            finally:
                stop.touch()
                proc.wait(timeout=35)
            self.assertEqual(proc.returncode, 0, log.read_text())
            self.assertEqual(log.read_text().count('"delivered"'), 1)

    def staged_job(self):
        """Change the order during a real, immutable workspace-only step."""
        root = self.root
        prepare = r"""
import os, subprocess, sys
from pathlib import Path
root = Path(sys.argv[1])
with (root / "launches").open("a") as log:
    print("draft", file=log)
Path("message.txt").write_text("staged")
subprocess.run(["git", "add", "message.txt"], check=True)
Path("message.txt").write_text("one-time edit")
Path("draft.txt").write_bytes(b"one-time draft\x00")
(root / "order").write_text('["urgent", "normal"]')
"""
        job = lane(root).jobs["urgent"]
        return replace(job, project="ordinary", attempts=1,
                       steps=((sys.executable, "-c", prepare, str(root)),))

    def test_safe_point_yields_recovers_and_preserves_the_single_grant(self):
        root = self.root
        jobs = {"normal": self.staged_job(),
                "urgent": replace(lane(root).jobs["normal"], project="priority")}
        def reopen():
            return Dispatch(root / "lane", jobs)
        grants = reopen().register()
        paused = {"held"}
        def eligible():
            return [t for t in order(root) if t not in paused]
        def full(task):
            return Denial("full", "all lanes occupied")
        self.assertEqual(reopen().step(eligible, full).state, "waiting")
        self.assertFalse((root / "launches").exists())
        result = reopen().advance(eligible, lambda _: None)
        self.assertEqual((result.state, result.task), ("reordered", "urgent"))
        saved = reopen().checkpoints("normal")
        self.assertEqual([(s["step"], s["attempt"]) for s in saved], [(1, 1)])
        paused.add("normal")
        self.assertEqual(reopen().advance(eligible, lambda _: None).state, "delivered")
        self.assertEqual(reopen().advance(eligible, lambda _: None).state, "idle")
        self.assertEqual(reopen().checkpoints("normal"), saved)
        self.assertIsNone(reopen().receipt("normal"))
        paused.remove("normal")
        self.assertEqual(reopen().advance(eligible, full).state, "waiting")
        self.assertEqual(reopen().advance(eligible, lambda _: None).state, "delivered")
        self.assertEqual(reopen().advance(eligible, lambda _: None).state, "idle")
        self.assertEqual(reopen().register(), grants)
        for task, token in grants.items():
            receipt = reopen().receipt(task)
            self.assertEqual(receipt["token"], token)
            current = root / "lane" / ("project-" + jobs[task].project) / "current"
            self.assertEqual(git(current, "rev-parse", "HEAD"), receipt["head"])
            self.assertEqual((current / "draft.txt").read_bytes(), b"one-time draft\x00")
        # The normal task uses the worker routine that verifies every restored byte.
        self.assertEqual((root / "launches").read_text().splitlines(), ["draft", "normal", "urgent"])

    def saved_slot(self):
        job = self.staged_job()
        directory = self.root / "lane"
        engine = Dispatch(directory, {"normal": job})
        grant = engine.register()
        self.assertEqual(engine.step(lambda: ["normal"], lambda _: None).state, "ready")
        project = directory / ("project-" + job.project)
        work, = project.glob("work-*")
        snapshot, = engine.checkpoints("normal")
        ref = "refs/firstmate/archive/" + grant["normal"] + "/1"
        self.assertEqual(git(work, "rev-parse", ref), snapshot["revision"])
        return job, project, work, ref, snapshot["revision"]

    def test_slot_is_reused_once_even_if_final_admission_was_withdrawn(self):
        job, project, work, ref, revision = self.saved_slot()
        previous = (work / "draft.txt").stat()
        def reopen():
            return Dispatch(self.root / "lane", {"normal": job})
        probes = []
        def defer(task):
            probes.append(task)
            if len(probes) == 2:
                return Denial("memory", "wait")
        order = lambda: ["normal"]
        self.assertEqual(reopen().step(order, defer).state, "waiting")
        moved, = project.glob("work-*")
        self.assertNotEqual(work, moved)
        self.assertTrue(os.path.samestat(previous, (moved / "draft.txt").stat()))
        self.assertEqual(reopen().status()["tasks"][0]["attempt"], 1)
        self.assertEqual(reopen().advance(order, lambda _: None).state, "delivered")
        self.assertEqual(list(project.glob("work-*")), [])
        self.assertEqual(git(project / "repository", "rev-parse", ref), revision)
        self.assertEqual((self.root / "launches").read_text().splitlines(), ["draft", "urgent"])

    def test_slot_archive_restores_after_the_prior_checkout_has_left_the_pool(self):
        job, project, work, ref, revision = self.saved_slot()
        old = self.root / "retired"
        git(project / "repository", "worktree", "move", str(work), str(old))
        self.assertFalse(work.exists())
        # The retired path is outside this job. Retain unrelated later data there.
        (old / "draft.txt").write_text("independent")
        previous = git(old, "rev-parse", "HEAD")
        restored = Dispatch(self.root / "lane", {"normal": job})
        self.assertEqual(restored.advance(lambda: ["normal"], lambda _: None).state, "delivered")
        self.assertEqual(restored.receipt("normal")["attempt"], 2)
        self.assertEqual(git(project / "repository", "rev-parse", ref), revision)
        self.assertEqual((old / "draft.txt").read_text(), "independent")
        self.assertEqual(git(old, "rev-parse", "HEAD"), previous)
        self.assertEqual((project / "current/draft.txt").read_bytes(), b"one-time draft\x00")
        self.assertEqual((self.root / "launches").read_text().splitlines(), ["draft", "urgent"])
        self.assertFalse(list(project.glob("work-*")))

    def test_slot_resume_never_uses_a_different_checkpoint(self):
        job, project, work, ref, revision = self.saved_slot()
        repo = project / "repository"
        git(repo, "update-ref", ref, job.base, revision)
        engine = Dispatch(self.root / "lane", {"normal": job})
        self.assertEqual(engine.advance(lambda: ["normal"], lambda _: None).state, "blocked")
        self.assertEqual((work / "draft.txt").read_bytes(), b"one-time draft\x00")
        self.assertEqual(git(work, "show", ":message.txt"), "staged")
        self.assertEqual((self.root / "launches").read_text(), "draft\n")

    def test_slot_resume_keeps_a_changed_copy_and_a_locked_copy(self):
        job = self.staged_job()
        for reason in ("edit", "locked", "alias"):
            directory = self.root / reason
            engine = Dispatch(directory, {"normal": job})
            order = lambda: ["normal"]
            self.assertEqual(engine.step(order, lambda _: None).state, "ready")
            project = directory / ("project-" + job.project)
            work, = project.glob("work-*")
            if reason == "edit":
                (work / "extra").write_text("preserve")
            elif reason == "locked":
                git(work, "worktree", "lock", "--reason", "review", str(work))
            else:
                outside = self.root / "outside"
                git(project / "repository", "worktree", "move", str(work), str(outside))
                work.symlink_to(outside, target_is_directory=True)
            result = engine.advance(order, lambda _: None)
            self.assertEqual(result.state, "blocked", result)
            self.assertEqual((work / "draft.txt").read_bytes(), b"one-time draft\x00")
            self.assertFalse(os.path.lexists(project / "current"))
            if reason == "edit":
                self.assertEqual((work / "extra").read_text(), "preserve")
        self.assertEqual((self.root / "launches").read_text().splitlines(), ["draft"] * 3)

    def test_grant_cannot_change_during_a_capacity_wait(self):
        root = self.root
        job = self.staged_job()
        engine = Dispatch(root / "lane", {"normal": job})
        grants = engine.register()
        other = Dispatch(root / "lane", {"extra": job, "normal": replace(job, steps=())})
        with self.assertRaisesRegex(ValueError, "binding changed"):
            other.register()
        self.assertEqual(other.step(lambda: ["normal"], lambda _: None).state, "blocked")
        self.assertFalse((root / "launches").exists())
        self.assertEqual(engine.register(), grants)
        # A conflict rolls back the entire registration, including the first item.
        Dispatch(root / "lane", {"extra": replace(job, steps=())}).register()

    def test_intermediate_commit_cannot_become_the_final_result(self):
        root = self.root
        job = lane(root).jobs["normal"]
        bad = replace(job, steps=(job.worker,))
        engine = Dispatch(root / "lane", {"normal": bad})
        result = engine.advance(lambda: ["normal"], lambda _: None)
        self.assertEqual(result.state, "blocked")
        self.assertIn("intermediate", result.detail)
        self.assertIsNone(engine.receipt("normal"))
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertTrue(git(root / "lane/repository", "for-each-ref", "--format=%(refname)", "refs/firstmate/archive"))

    def test_restore_after_loss_between_git_custody_and_sqlite(self):
        from unittest.mock import patch
        from fm_local_run import _Runner
        root = self.root
        job = self.staged_job()
        engine = Dispatch(root / "lane", {"normal": job})
        original = _Runner.preserve
        def lose_reply(runner, attempt):
            original(runner, attempt)
            raise InterruptedErrorFromOwner()
        class InterruptedErrorFromOwner(BaseException):
            pass
        with patch.object(_Runner, "preserve", lose_reply), self.assertRaises(InterruptedErrorFromOwner):
            engine.step(lambda: ["normal"], lambda _: None)
        self.assertEqual(engine.checkpoints("normal"), [])
        recovered = Dispatch(root / "lane", {"normal": job})
        self.assertEqual(recovered.advance(lambda: ["normal"], lambda _: None).state, "delivered")
        self.assertEqual(len(recovered.checkpoints("normal")), 1)
        self.assertEqual((root / "launches").read_text(), "draft\nurgent\n")

    def remote_result(self):
        root = self.root
        job = lane(root).jobs["normal"]
        remote = root / "reviewed"
        git(root, "clone", "-q", str(job.source), str(remote))
        (remote / "result.txt").write_text("delivered once")
        git(remote, "add", "result.txt")
        git(remote, "-c", "user.name=Delivery", "-c", "user.email=test@example.invalid",
            "commit", "-qm", "Complete the remote task")
        bundle = root / "return with spaces.bundle"
        git(remote, "bundle", "create", str(bundle), "HEAD", "^" + job.base)
        approved = ReturnedCommit(bundle, git(remote, "rev-parse", "HEAD"), ("result.txt",))
        check = (sys.executable, "-c", 'from pathlib import Path; assert Path("result.txt").read_text()=="delivered once"')
        return replace(job, worker=(), returned=approved, check=check)

    def sibling_results(self):
        job = self.remote_result()
        root = self.root
        other = root / "other"
        git(root, "clone", "-q", str(job.source), str(other))
        (other / "message.txt").write_text("changed here")
        git(other, "add", "message.txt")
        git(other, "-c", "user.name=Other", "-c", "user.email=test@example.invalid",
            "commit", "-qm", "Change a different path")
        bundle = root / "second.bundle"
        git(other, "bundle", "create", str(bundle), "HEAD", "^" + job.base)
        second = ReturnedCommit(bundle, git(other, "rev-parse", "HEAD"), ("message.txt",))
        combined = CombinedReturn((job.returned, second), "Local Integration", "receiver@example.invalid")
        check = (*job.check[:2], job.check[2] + '; assert Path("message.txt").read_text()=="changed here"')
        return replace(job, returned=combined, attempts=1, check=check)

    def test_joined_return_resumes_partial_transfer_without_repeating_the_first_part(self):
        from unittest.mock import patch
        from fm_local_run import _Runner
        root = self.root
        job = self.sibling_results()
        one, two = job.returned.parts
        other = replace(lane(root).jobs["normal"], project="independent")
        def reopen():
            return Dispatch(root / "lane", {"joint": job, "other": other})
        grant = reopen().register()
        pending = two.bundle.with_suffix(".pending")
        original = _Runner._git
        def interrupt(receiver, path, *args, **kwargs):
            response = original(receiver, path, *args, **kwargs)
            if args[0] == "update-ref" and args[2] == one.head:
                one.bundle.unlink()
                two.bundle.rename(pending)
                raise SystemExit(46)
            return response
        with patch.object(_Runner, "_git", interrupt), self.assertRaises(SystemExit):
            reopen().advance(lambda: ["joint"], lambda _: None)
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual(reopen().step(lambda: ["joint"], self.fail, now=3).due, 903)
        self.assertEqual(reopen().advance(lambda: ["joint", "other"], lambda _: None).task, "other")
        self.assertEqual(reopen().waits()[0]["trigger"], "bundle-arrival")
        pending.rename(two.bundle)
        claim = Denial("claimed", "parked", "joint", "worker-release", task_only=True)
        self.assertEqual(reopen().advance(lambda: ["joint"], Admission(lambda _: claim, self.fail)).state, "waiting")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual(reopen().advance(lambda: ["joint"], self.fail).state, "delivered")
        receipt = reopen().receipt("joint")
        self.assertEqual(receipt["attempt"], 1)
        self.assertEqual(git(root / "lane/current", "rev-list", "--parents", "-1", "HEAD").split(),
                         [receipt["head"], one.head, two.head])
        self.assertEqual(reopen().register(), grant)
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_joined_return_recomputes_the_result_after_loss_without_sender_files(self):
        job = self.sibling_results()
        root = self.root
        def reopen():
            return Dispatch(root / "lane", {"joint": job})
        def cut(call, observe, due):
            self.assertTrue(call())
            raise SystemExit(40)
        with self.assertRaises(SystemExit):
            reopen().advance(lambda: ["joint"], lambda _: None, foreground=cut)
        work, = (root / "lane").glob("work-*")
        expected = git(work, "rev-parse", "HEAD")
        for part in job.returned.parts:
            part.bundle.unlink()
        successor = reopen()
        self.assertEqual(successor.advance(lambda: ["joint"], self.fail).state, "delivered")
        self.assertEqual(successor.receipt("joint")["head"], expected)
        self.assertEqual(successor.receipt("joint")["attempt"], 1)
        self.assertEqual(reopen().advance(self.fail, self.fail).state, "idle")
        self.assertEqual(git(root / "lane/current", "rev-list", "--count", job.base + "..HEAD"), "3")
        self.assertFalse((root / "launches").exists())

    def test_joined_return_rejects_scope_drift_and_unauthorized_identity(self):
        job = self.sibling_results()
        root = self.root
        one, two = job.returned.parts
        with self.assertRaises(ValueError):
            replace(job.returned, parts=(one, replace(two, paths=("Result.txt",))))
        engine = Dispatch(root / "lane", {"joint": job})
        engine.register()
        for changed in (replace(job.returned, parts=(two, one)),
                        replace(job.returned, email="other@example.invalid")):
            with self.assertRaises(ValueError):
                Dispatch(root / "lane", {"joint": replace(job, returned=changed)}).require_registered()
        bad = replace(job.returned, parts=(one, replace(two, paths=("unapproved",))))
        refused = Dispatch(root / "refused", {"joint": replace(job, returned=bad)})
        result = refused.advance(lambda: ["joint"], lambda _: None)
        self.assertEqual((result.state, result.detail), ("blocked", "returned paths differ from the grant"))
        self.assertFalse(os.path.lexists(root / "refused/current"))
        work, = (root / "refused").glob("work-*")
        self.assertEqual(git(work, "rev-parse", "HEAD"), job.base)
        self.assertFalse((work / "result.txt").exists())

    def test_joined_return_cannot_substitute_one_parent_after_a_lost_reply(self):
        job = self.sibling_results()
        root = self.root
        def reopen():
            return Dispatch(root / "lane", {"joint": job})
        def cut(call, observe, due):
            self.assertTrue(call())
            raise SystemExit(40)
        with self.assertRaises(SystemExit):
            reopen().advance(lambda: ["joint"], lambda _: None, foreground=cut)
        work, = (root / "lane").glob("work-*")
        git(work, "checkout", "-q", "--detach", job.returned.parts[0].head)
        result = reopen().advance(lambda: ["joint"], self.fail)
        self.assertEqual(result.state, "blocked")
        self.assertIn("approved result", result.detail)
        self.assertIsNone(reopen().receipt("joint"))
        self.assertFalse(os.path.lexists(root / "lane/current"))

    def test_one_return_recovers_after_lost_acknowledgement(self):
        from unittest.mock import patch
        from fm_local_run import _Runner
        root = self.root
        job = self.remote_result()
        def reopen():
            return Dispatch(root / "lane", {"remote": job})
        registered = reopen().register()
        def lose_reply(call, observe, due):
            self.assertTrue(call())
            raise InterruptedErrorFromOwner()
        class InterruptedErrorFromOwner(BaseException):
            pass
        with self.assertRaises(InterruptedErrorFromOwner):
            reopen().advance(lambda: ["remote"], lambda _: None, foreground=lose_reply)
        job.returned.bundle.unlink()
        with patch.object(_Runner, "start", side_effect=AssertionError("duplicate import")):
            result = reopen().advance(lambda: ["remote"], lambda _: None)
            self.assertEqual(result.state, "delivered", result)
            self.assertEqual(reopen().advance(lambda: ["remote"], lambda _: None).state, "idle")
        self.assertEqual(reopen().register(), registered)
        self.assertEqual(reopen().receipt("remote")["attempt"], 1)
        self.assertEqual(git(root / "lane/current", "rev-parse", "HEAD"), job.returned.head)
        self.assertEqual(git(root / "lane/current", "rev-parse", "HEAD^"), job.base)
        self.assertFalse((root / "launches").exists())

    def test_missing_bundle_yields_until_its_sender_returns(self):
        root = self.root
        job = self.remote_result()
        other = replace(lane(root).jobs["normal"], project="second")
        engine = Dispatch(root / "lane", {"source": job, "other": other})
        temporary = job.returned.bundle.with_suffix(".partial")
        job.returned.bundle.rename(temporary)
        self.assertEqual(engine.step(lambda: ["source"], self.fail, now=0).due, 900)
        self.assertEqual(engine.step(lambda: ["source"], self.fail, now=900).state, "waiting")
        self.assertEqual([(w["owner"], w["trigger"]) for w in engine.waits()], [("sender", "bundle-arrival")])
        self.assertEqual([n["task"] for n in engine.notices()], ["source"])
        order = lambda: ["source", "other"]
        self.assertEqual(engine.advance(order, lambda _: None).task, "other")
        temporary.rename(job.returned.bundle)
        self.assertEqual(engine.advance(order, lambda _: None).state, "delivered")
        self.assertEqual(engine.receipt("source")["head"], job.returned.head)
        self.assertEqual(engine.waits(), [])
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_wrong_or_unreviewed_return_never_switches_the_installation(self):
        root = self.root
        job = self.remote_result()
        with self.assertRaises(ValueError):
            replace(job, worker=("false",))
        with self.assertRaises(ValueError):
            replace(job.returned, paths=("../result.txt",))
        for key, changed in (
            ("scope", replace(job.returned, paths=("different.txt",))),
            ("head", replace(job.returned, head=job.base)),
        ):
            engine = Dispatch(root / key, {key: replace(job, returned=changed)})
            result = engine.advance(lambda: [key], lambda _: None)
            self.assertEqual(result.state, "blocked")
            self.assertIsNone(engine.receipt(key))
            self.assertFalse(os.path.lexists(root / key / "current"))
        remote = root / "reviewed"
        git(remote, "-c", "user.name=Delivery", "-c", "user.email=test@example.invalid",
            "commit", "--allow-empty", "-qm", "Another change")
        changed = replace(job.returned, head=git(remote, "rev-parse", "HEAD"), bundle=root / "second.bundle")
        git(remote, "bundle", "create", str(changed.bundle), "HEAD", "^" + job.base)
        engine = Dispatch(root / "extra", {"extra": replace(job, returned=changed)})
        self.assertIn("parent", engine.advance(lambda: ["extra"], lambda _: None).detail)
        self.assertFalse(os.path.lexists(root / "extra/current"))

    def test_recovery(self):
        root = self.root
        def denied(at, code):
            return lane(root).step(lambda: order(root), lambda task: Denial(code, "task " + task), now=at)
        self.assertEqual(denied(10, "full").task, "normal")
        (root / "order").write_text(json.dumps(order_from(view("held", "urgent", "normal"), paused={"held"})))
        self.assertEqual(denied(12, "full").task, "urgent")
        self.assertEqual(denied(13, "full").due, 25)
        self.assertFalse(lane(root).notices())
        denied(27, "full")
        denied(28, "full")
        denied(29, "memory")
        self.assertEqual([n["code"] for n in lane(root).notices() if n["task"] == "urgent"],
                         ["full", "memory"])
        self.assertFalse((root / "launches").exists())
        self.interrupt()
        try:
            self.assertEqual(lane(root).step(lambda: order(root), lambda task: None).state, "busy")
        finally:
            (root / "release").touch()
        (root / "crash-after-switch").touch()
        self.interrupt()
        current = root / "lane/current"
        before = current.lstat()
        restricted = lane(root)
        held = after_child_exit(lambda: restricted.step(lambda: ["normal"], lambda task: None))
        self.assertEqual(held.state, "held")
        self.assertIsNone(lane(root).receipt("urgent"))
        self.assertEqual(run(root).state, "delivered")
        self.assertEqual(current.lstat().st_ino, before.st_ino)
        self.assertEqual(current.lstat().st_ctime_ns, before.st_ctime_ns)
        receipt = lane(root).receipt("urgent")
        self.assertEqual(receipt["head"], git(current, "rev-parse", "HEAD"))
        self.assertEqual(receipt["attempt"], 2)
        self.assertEqual(git(current, "rev-list", "--count", "HEAD"), "2")
        self.assertEqual(git(root/"source", "rev-parse", "HEAD"), (root/"base").read_text())
        self.assertEqual(subprocess.check_output([sys.executable, current/"app.py"]), b"ready\n")
        self.assertEqual((root / "launches").read_text().splitlines(), ["urgent", "urgent"])
        self.assertEqual(lane(root).step(lambda: ["urgent"], lambda task: None).state, "idle")
        self.assertEqual(lane(root).receipt("urgent"), receipt)

    def test_worker_loss_recovers_without_restarting_the_controller(self):
        root = self.root
        (root / "interrupt-worker").touch()
        engine = lane(root)
        result = engine.advance(lambda: ["urgent"], lambda task: None)
        self.assertEqual(result.state, "delivered", result)
        self.assertEqual(engine.receipt("urgent")["attempt"], 2)
        self.assertEqual((root / "launches").read_text().splitlines(), ["urgent", "urgent"])

    def test_commit_survives_lost_worker_response(self):
        root = self.root
        (root / "crash-after-commit").touch()
        self.interrupt()
        self.assertEqual(run(root).state, "delivered")
        self.assertEqual(lane(root).receipt("normal")["attempt"], 1)
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_deadline_survives_controller_death_and_frees_the_lane(self):
        self.interrupt_while_writing(signal.SIGKILL)

    def test_interactive_interrupt_preserves_the_command_deadline(self):
        self.interrupt_while_writing(signal.SIGINT)

    def interrupt_while_writing(self, interruption):
        root = self.root
        (root / "short-timeout").touch()
        hold = root / "hold-worker"
        hold.touch()
        child = subprocess.Popen([sys.executable, "-B", __file__, "drive", root],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            limit = time.monotonic() + 30
            while not list((root / "lane").glob("work-*/draft.txt")):
                self.assertIsNone(child.poll())
                self.assertLess(time.monotonic(), limit)
                time.sleep(.05)
            child.send_signal(interruption)
            child.wait(timeout=10)
            engine = lane(root)
            self.assertEqual(engine.step(self.fail, self.fail).state, "busy")
            result = after_child_exit(lambda: engine.advance(lambda: ["normal"], self.fail))
            self.assertEqual((result.state, result.detail), ("blocked", "worker timed out"))
            row, = engine.status()["tasks"]
            self.assertEqual(row["attempt"], 1)
            self.assertTrue(row["checkpoint"])
            self.assertEqual(next((root / "lane").glob("work-*/draft.txt")).read_bytes(), b"one-time draft\x00")
            self.assertFalse(os.path.lexists(root / "lane/current"))
        finally:
            hold.unlink(missing_ok=True)
            if child.poll() is None:
                child.kill()
                child.wait(timeout=10)
        next_job = replace(engine.jobs["normal"], project="independent")
        successor = Dispatch(root / "lane", {"normal": engine.jobs["normal"], "next": next_job})
        self.assertEqual(successor.advance(lambda: ["normal", "next"], lambda _: None).task, "next")
        self.assertEqual(successor.receipt("next")["attempt"], 1)
        self.assertIsNone(successor.receipt("normal"))

    def test_reported_failure_after_commit_survives_controller_loss(self):
        root = self.root
        (root / "crash-after-commit").touch()
        (root / "failure-after-commit").touch()
        self.interrupt()
        result = run(root)
        self.assertEqual((result.state, result.detail), ("blocked", "worker exited with status 75"))
        self.assertTrue(lane(root).status()["tasks"][0]["checkpoint"])
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def interrupt_check(self, engine, order, admission, phase, payload=b""):
        from fm_local_run import _Runner
        from unittest.mock import patch
        actual = _Runner._bounded
        files = []
        def lose(runner, path, command, operation, **options):
            if operation.startswith(phase + ":"):
                marker = runner._receipt(operation)
                with marker.open("xb") as stream:
                    stream.write(payload)
                files.append(marker)
                raise SystemExit(43)
            return actual(runner, path, command, operation, **options)
        with patch.object(_Runner, "_bounded", lose), self.assertRaises(SystemExit):
            engine.advance(order, admission)
        return files[0]

    def test_empty_verifier_receipt_can_recheck_the_same_clean_checkout_once(self):
        root = self.root
        order = lambda: ["normal"]
        for phase in ("candidate", "installed"):
            directory = root / phase
            def reopen():
                return Dispatch(directory, {"normal": lane(root).jobs["normal"]})
            marker = self.interrupt_check(reopen(), order, lambda _: None, phase)
            self.assertEqual(reopen().advance(order, self.fail).state, "delivered")
            self.assertEqual(reopen().receipt("normal")["attempt"], 1)
            self.assertEqual(marker.read_bytes(), b"")
            self.assertEqual(reopen().advance(self.fail, self.fail).state, "idle")
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal", "normal"])

    def test_empty_verifier_recovery_honors_the_hold_and_the_previous_rollback(self):
        from fm_local_run import _Runner
        from unittest.mock import patch
        home, brief, checker, job = self.proof_setup()
        policy = HomeControls(home)
        def reopen():
            return Dispatch(self.root / "lane", {"normal": job}, completion=policy)
        grant = reopen().register()
        marker = self.interrupt_check(reopen(), policy.order, policy.admission, "installed")
        with patch.object(_Runner, "_check_key", lambda _, key: key):
            blocked = reopen().advance(policy.order, policy.admission)
        self.assertEqual((blocked.state, blocked.detail), ("blocked", "unconfirmed command outcome"))
        self.assertFalse(os.path.lexists(self.root / "lane/project-example/current"))
        reopen().resume_checks(lambda: [], policy.admission)
        self.assertEqual(reopen().status()["tasks"][0]["phase"], "blocked")
        reopen().resume_checks(policy.order, policy.admission)
        self.assertEqual(reopen().advance(policy.order, policy.admission).state, "delivered")
        self.assertEqual(reopen().register(), grant)
        self.assertEqual(reopen().receipt("normal")["attempt"], 1)
        self.assertEqual(marker.read_bytes(), b"")
        self.assertEqual((self.root / "launches").read_text(), "normal\n")
        self.assertEqual((self.root / "checks").read_text().splitlines(), ["candidate", "installed"])
        self.assertEqual(json.loads(brief.with_name("acceptance.json").read_text())["head"],
                         reopen().receipt("normal")["head"])

    def test_empty_verifier_recovery_rejects_a_second_loss_or_partial_verdict(self):
        root = self.root
        order = lambda: ["normal"]
        for key, payload in (("twice", b""), ("wrong", b"invalid")):
            def reopen():
                return Dispatch(root / key, {"normal": lane(root).jobs["normal"]})
            marker = self.interrupt_check(reopen(), order, lambda _: None, "installed", payload)
            if key == "twice":
                self.interrupt_check(reopen(), order, self.fail, "recheck-installed")
            self.assertEqual(reopen().advance(order, self.fail).state, "blocked")
            reopen().resume_checks(order, Admission(lambda _: None, self.fail))
            self.assertEqual(reopen().advance(order, self.fail).state, "blocked")
            self.assertFalse(os.path.lexists(root / key / "current"))
            self.assertEqual(marker.read_bytes(), payload)
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal", "normal"])

    def test_empty_verifier_never_retries_on_a_locally_modified_release(self):
        root = self.root
        job = lane(root).jobs["normal"]
        def reopen():
            return Dispatch(root / "lane", {"normal": job})
        order = lambda: ["normal"]
        marker = self.interrupt_check(reopen(), order, lambda _: None, "installed")
        current = (root / "lane/current").resolve(strict=True)
        edit = current / "app.py"
        git(current, "update-index", "--assume-unchanged", "app.py")
        edit.write_text("keep the local edit")
        self.assertEqual(reopen().advance(order, self.fail).state, "blocked")
        self.assertEqual(edit.read_text(), "keep the local edit")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual(marker.read_bytes(), b"")
        self.assertIsNone(reopen().receipt("normal"))
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_incomplete_or_wrong_receipts_never_authorize_delivery(self):
        root = self.root
        job = lane(root).jobs["normal"]
        def cut(call, observe, due):
            self.assertTrue(call())
            raise SystemExit(40)
        for name in ("empty", "foreign", "truncated"):
            directory = root / name
            current = Dispatch(directory, {"normal": job})
            with self.assertRaises(SystemExit):
                current.advance(lambda: ["normal"], lambda _: None, foreground=cut)
            receipt, = directory.glob("command-*")
            original = receipt.read_bytes()
            self.assertNotIn(b"worker.py", original)
            self.assertNotIn(os.fsencode(root), original)
            receipt.write_bytes({"empty": b"", "foreign": b"0" * 64 + b" 0\n", "truncated": original[:-1]}[name])
            successor = Dispatch(directory, {"normal": job})
            result = successor.advance(lambda: ["normal"], self.fail)
            self.assertEqual((result.state, result.detail), ("blocked", "unconfirmed command outcome"))
            self.assertTrue(successor.status()["tasks"][0]["checkpoint"])
            self.assertFalse(os.path.lexists(directory / "current"))
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal"] * 3)

    def test_lost_step_reply_recovers_edits_instead_of_running_the_step_again(self):
        root = self.root
        job = self.staged_job()
        def reopen():
            return Dispatch(root / "lane", {"normal": job})
        def cut(call, observe, due):
            self.assertTrue(call())
            raise SystemExit(40)
        with self.assertRaises(SystemExit):
            reopen().advance(lambda: ["normal"], lambda _: None, foreground=cut)
        self.assertEqual(reopen().status()["tasks"][0]["phase"], "running")
        self.assertEqual(reopen().advance(lambda: ["normal"], lambda _: None).state, "delivered")
        self.assertEqual(len(reopen().checkpoints("normal")), 1)
        self.assertEqual((root / "launches").read_text().splitlines(), ["draft", "urgent"])

    def test_lost_failure_after_switch_still_rolls_back(self):
        self.recover_rejected_switch(governed_wait=False)

    def test_governed_full_host_still_rolls_back_a_rejected_switch(self):
        self.one_core()
        self.recover_rejected_switch(governed_wait=True)

    def recover_rejected_switch(self, governed_wait):
        root = self.root
        (root / "crash-after-switch").touch()
        (root / "reject").touch()
        self.interrupt()
        self.assertTrue((root / "lane/current").is_symlink())
        def recover():
            with (root / "lane/owner.lock").open("a") as lease:
                try:
                    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return Decision("busy")
                (root / "reject").unlink()
            if governed_wait:
                controls = governed(root)
                with controls.reserve("other") as other:
                    self.assertFalse(isinstance(other, Denial))
                    result = lane(root).advance(lambda: ["normal"], controls)
                    self.assertEqual([item["owner"] for item in gov.units()], ["other"])
                    self.assertEqual(lane(root).waits(), [])
                    return result
            return run(root)
        result = after_child_exit(recover)
        self.assertEqual((result.state, result.detail), ("blocked", "verification exited with status 7"))
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_delivery_survives_loss_before_or_after_checkout_release(self):
        from unittest.mock import patch
        from fm_local_run import _Runner
        root = self.root
        job = lane(root).jobs["normal"]
        original = _Runner.release_checkout

        class LostReply(BaseException):
            pass

        for after in (False, True):
            directory = root / ("after" if after else "before")
            engine = Dispatch(directory, {"normal": job})

            def interrupt(runner, attempt, head):
                self.assertEqual(engine.receipt("normal")["head"], head)
                if after:
                    original(runner, attempt, head)
                raise LostReply()

            with patch.object(_Runner, "release_checkout", interrupt), self.assertRaises(LostReply):
                engine.advance(lambda: ["normal"], lambda _: None)
            self.assertEqual(len(list(directory.glob("work-*"))), 0 if after else 1)
            successor = Dispatch(directory, {"normal": job})
            self.assertEqual(successor.advance(lambda: [], self.fail).state, "idle")
            self.assertEqual(successor.receipt("normal")["checkout"], "released")
            self.assertFalse(list(directory.glob("work-*")))
            self.assertEqual(git(directory / "current", "rev-parse", "HEAD"), engine.receipt("normal")["head"])
        self.assertEqual((root / "launches").read_text(), "normal\nnormal\n")

    def test_checkout_release_preserves_ignored_and_hidden_work_and_ownership(self):
        root = self.root
        job = lane(root).jobs["normal"]
        for reason in ("ignored", "hidden", "branch", "locked", "local"):
            with self.subTest(reason=reason):
                directory = root / reason
                engine = Dispatch(directory, {"normal": job})
                for phase in ("candidate", "installing"):
                    self.assertEqual(engine.step(lambda: ["normal"], lambda _: None).state, phase)
                work = next(directory.glob("work-*"))
                if reason == "ignored":
                    exclude = directory / "repository/.git/info/exclude"
                    exclude.write_text("private-draft\n")
                    (work / "private-draft").write_text("keep ignored")
                elif reason == "hidden":
                    git(work, "update-index", "--assume-unchanged", "message.txt")
                    (work / "message.txt").write_text("keep hidden")
                elif reason == "branch":
                    git(work, "checkout", "-qb", "keep-work")
                elif reason == "locked":
                    git(work, "worktree", "lock", "--reason", "under review", str(work))
                else:
                    (work / "local-file").write_text("keep local")
                self.assertEqual(engine.advance(lambda: ["normal"], self.fail).state, "delivered")
                self.assertEqual(engine.status()["tasks"][0]["checkout"], "retained")
                self.assertTrue(work.is_dir())
                self.assertTrue((directory / "current/app.py").is_file())
                self.assertEqual(engine.advance(lambda: [], self.fail).state, "idle")
                if reason == "hidden":
                    self.assertEqual((work / "message.txt").read_text(), "keep hidden")
                elif reason == "ignored":
                    self.assertEqual((work / "private-draft").read_text(), "keep ignored")
                elif reason == "local":
                    self.assertEqual((work / "local-file").read_text(), "keep local")

    def test_failed_worker_keeps_staged_and_untracked_work_without_default_retry(self):
        root = self.root
        (root / "return-early").write_text("75")
        for _ in range(2):
            result = lane(root).advance(lambda: ["urgent"], lambda _: None)
            self.assertEqual(result.state, "blocked")
        self.assertEqual((root / "launches").read_text(), "urgent\n")
        self.assertIsNone(lane(root).receipt("urgent"))
        archived = git(root / "lane/repository", "for-each-ref", "--format=%(refname)", "refs/firstmate/archive")
        self.assertEqual(len(archived.splitlines()), 1)
        work = next((root / "lane").glob("work-*"))
        self.assertEqual(git(work, "show", ":message.txt"), "staged")
        self.assertEqual((work / "draft.txt").read_bytes(), b"one-time draft\x00")

    def test_success_without_a_result_keeps_the_draft(self):
        root = self.root
        (root / "return-early").write_text("0")
        result = lane(root).advance(lambda: ["urgent"], lambda _: None)
        self.assertEqual(result.state, "blocked")
        self.assertTrue(git(root / "lane/repository", "for-each-ref", "--format=%(refname)", "refs/firstmate/archive"))
        self.assertFalse(os.path.lexists(root / "lane/current"))

    def test_opted_in_temporary_exit_recovers_after_restart_and_new_admission(self):
        root = self.root
        (root / "return-early").write_text("75")
        def open_lane():
            job = replace(lane(root).jobs["urgent"], retry_exit=75)
            return Dispatch(root / "lane", {"urgent": job})
        first = open_lane().step(lambda: ["urgent"], lambda _: None)
        self.assertEqual(first.state, "retrying")
        refused = open_lane().advance(lambda: ["urgent"], lambda _: Denial("cpu", "occupied"))
        self.assertEqual(refused.state, "waiting")
        self.assertEqual((root / "launches").read_text(), "urgent\n")
        engine = open_lane()
        result = engine.advance(lambda: ["urgent"], lambda _: None)
        self.assertEqual(result.state, "delivered", result)
        self.assertEqual(engine.receipt("urgent")["attempt"], 2)
        self.assertEqual((root / "launches").read_text(), "urgent\nurgent\n")
        self.assertEqual((root / "lane/current/draft.txt").read_bytes(), b"one-time draft\x00")

    def test_failed_commit_is_neither_installed_nor_run_again(self):
        root = self.root
        (root / "failure-after-commit").touch()
        job = replace(lane(root).jobs["normal"], retry_exit=75)
        for _ in range(2):
            engine = Dispatch(root / "lane", {"normal": job})
            result = engine.advance(lambda: ["normal"], lambda _: None)
            self.assertEqual(result.state, "blocked")
        self.assertIsNone(engine.receipt("normal"))
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertTrue(git(root / "lane/repository", "for-each-ref", "--format=%(refname)", "refs/firstmate/archive"))

    def test_changing_the_retry_policy_is_not_a_resume(self):
        root = self.root
        initial = lane(root).jobs["urgent"]
        for value in (True, -1, 0, 256):
            with self.assertRaises(ValueError):
                replace(initial, retry_exit=value)
        (root / "return-early").write_text("75")
        enabled = Dispatch(root / "lane", {"urgent": replace(initial, retry_exit=75)})
        self.assertEqual(enabled.step(lambda: ["urgent"], lambda _: None).state, "retrying")
        declined = lane(root).advance(lambda: ["urgent"], lambda _: None)
        self.assertEqual(declined.state, "blocked")
        self.assertIn("binding", declined.detail)
        self.assertEqual((root / "launches").read_text(), "urgent\n")

    def test_worker_timeout_retains_a_verified_checkpoint(self):
        root = self.root
        child = """import fcntl, pathlib, sys, time
root = pathlib.Path(sys.argv[1])
with (root / 'child-lock').open('a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    (root / 'child-started').touch()
    time.sleep(15)
"""
        script = """import time, pathlib, subprocess, sys
pathlib.Path('draft').write_text('original')
subprocess.Popen([sys.executable, '-c', sys.argv[1], sys.argv[2]])
time.sleep(30)
"""
        job = replace(lane(root).jobs["normal"], worker=(sys.executable, "-c", script, child, str(root)), timeout=5)
        engine = Dispatch(root / "lane", {"normal": job})
        result = engine.advance(lambda: ["normal"], lambda _: None)
        self.assertEqual(result.state, "blocked")
        self.assertIn("timed out", result.detail)
        self.assertTrue((root / "child-started").is_file())
        with (root / "child-lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertIsNone(engine.receipt("normal"))
        self.assertEqual(next((root / "lane").glob("work-*/draft")).read_text(), "original")
        self.assertTrue(git(root / "lane/repository", "for-each-ref", "--format=%(refname)", "refs/firstmate/archive"))

    def test_unverified_installation_is_rolled_back_and_stays_blocked(self):
        root = self.root
        (root / "reject").touch()
        for _ in range(2):
            result = lane(root).advance(lambda: ["normal"], lambda task: None)
            self.assertEqual(result.state, "blocked")
            self.assertFalse(os.path.lexists(root / "lane/current"))
            self.assertIsNone(lane(root).receipt("normal"))
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_recheck_permission_and_binding_before_delivery(self):
        root = self.root
        d = lane(root)
        self.assertEqual(d.step(lambda: ["normal"], lambda task: None).state, "candidate")
        self.assertEqual(d.step(lambda: [], lambda task: None).state, "idle")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        other = replace(d.jobs["normal"], check=("false",))
        self.assertEqual(Dispatch(root / "lane", {"normal": other}).step(
            lambda: ["normal"], lambda task: None).state, "blocked")
        self.assertEqual(d.step(lambda: ["normal"], lambda task: None).state, "installing")
        self.assertEqual(d.step(lambda: [], lambda task: None).state, "held")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        self.assertEqual(run(root).state, "delivered")

    def test_governed_driver_keeps_the_same_grant_and_counts_a_nested_test_once(self):
        root = self.root
        home, _ = self.native_home()
        self.assertEqual(self.one_core(), home)
        (home / "config/lane-capacity").write_text("1\n")
        # Exercise the real local command, including the native exemptions
        # and both launch checks. Its child runs a separately governed test.
        check = r"""
import sys, os, time, json
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_governor as gov
pool = gov.governor_dir()
assert pool == Path(sys.argv[2]) / "pool"
units = {item["id"]: item for item in gov.live_unit_records(pool, time.time())}
test = units[os.environ["FM_GOVERNOR_UNIT"]]
assert test["kind"] == "test" and len(units) == 2
parent = units[test["parent"]]
assert parent["kind"] == "job" and parent["owner"] == "normal"
assert os.nice(0) >= gov.PROFILES["dedicated"]["nice"]
sample = dict(available=6*gov.GIB, outside=0.0, runnable=0.5, swapin=0, psi_some=None, psi_full=None, pressure_level=1)
ok, reason, values = gov.evaluate("dedicated", list(units.values()), {"id":"third","kind":"job"},
                                  sample, {}, "ok", gov.hardware_cached())
assert not ok and values["committed_cpu"] == 1, (ok, reason, values)
with (Path(sys.argv[2]) / "checks").open("a") as log:
    print(parent["id"], file=log)
"""
        job = lane(root).jobs["normal"]
        command = [sys.executable, "-B", str(BIN / "fm-governor.py"), "run", "test", "--",
                   sys.executable, "-B", "-c", check, str(BIN), str(root)]
        manifest = root / "governed.json"
        manifest.write_text(json.dumps({"normal": dict(source=str(job.source), project="example",
            base=job.base, attempts=1, timeout=25, worker=job.worker, check=command)}))
        self.driver(home, "register", manifest)
        with governed(root).reserve("other") as other:
            self.assertFalse(isinstance(other, Denial))
            self.assertEqual(self.driver(home, "run", manifest, code=75)[0]["state"], "waiting")
            status = self.driver(home, "status")[0]
            self.assertEqual(status["tasks"][0]["attempt"], 0)
            self.assertEqual(status["waits"][0]["owner"], "governor")
            self.assertIn("CPU", status["waits"][0]["detail"])
            self.assertFalse((root / "launches").exists())
        self.assertEqual([r["state"] for r in self.driver(home, "run", manifest)], ["delivered", "idle"])
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(len(set((root / "checks").read_text().splitlines())), 2)
        self.assertEqual(gov.units(), [])

    def test_governed_slot_lives_through_controller_loss_and_releases_before_retry(self):
        root = self.root
        self.one_core()
        (root / "hold-worker").touch()
        first = subprocess.Popen([sys.executable, "-B", __file__, "governed", root],
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        other = replace(lane(root).jobs["normal"], project="other")
        def successor():
            return Dispatch(root / "second", {"other": other}, wait_seconds=15)
        order = lambda: ["other"]
        try:
            until = time.monotonic() + 25
            while True:
                if first.poll() is not None:
                    self.fail(first.stdout.read())
                records = gov.units()
                if (root / "launches").exists() and len(records) == 1 and records[0].get("pid"):
                    break
                self.assertLess(time.monotonic(), until, records)
                time.sleep(.05)
            first.kill()
            first.wait(timeout=10)
            current, = gov.units()
            self.assertEqual((current["kind"], current["owner"], current["state"]), ("job", "normal", "active"))
            self.assertNotEqual(current["holder"], first.pid)
            self.assertEqual(current["id"], records[0]["id"])
            for at in (1, 16, 17):
                denied = successor().step(order, governed(root), now=at)
                self.assertEqual((denied.state, denied.task), ("waiting", "other"))
            wait, = successor().waits()
            self.assertEqual((wait["since"], wait["owner"], wait["trigger"]), (1, "governor", "capacity-change"))
            self.assertEqual(len(successor().notices()), 1)
            self.assertEqual(successor().status()["tasks"][0]["attempt"], 0)
            self.assertEqual((root / "launches").read_text(), "normal\n")
            self.assertEqual(len(gov.units()), 1)
        finally:
            (root / "hold-worker").unlink(missing_ok=True)
            first.communicate(timeout=30)
        recovered = after_child_exit(lambda: lane(root).advance(lambda: ["normal"], governed(root)))
        self.assertEqual(recovered.state, "delivered", recovered)
        self.assertEqual(successor().advance(order, governed(root)).state, "delivered")
        self.assertEqual(successor().receipt("other")["attempt"], 1)
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal", "normal"])
        self.assertEqual(gov.units(), [])

    def test_governed_wait_does_not_consume_an_attempt_or_switch_before_readback(self):
        root = self.root
        home = self.one_core()
        controls = governed(root)
        engine = lane(root)
        order = lambda: ["normal"]
        engine.register()
        self.assertEqual(engine.step(order, controls).state, "candidate")
        self.assertEqual(gov.units(), [])
        for phase, target in [("candidate", "installing"), ("installing", "delivered")]:
            with controls.reserve("other") as other:
                self.assertFalse(isinstance(other, Denial))
                self.assertEqual(engine.step(order, controls).state, "waiting")
                row, = [r for r in engine.status()["tasks"] if r["task"] == "normal"]
                self.assertEqual((row["phase"], row["attempt"]), (phase, 1))
                self.assertFalse(os.path.lexists(root / "lane/current"))
            self.assertEqual(engine.step(order, controls).state, target)
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(gov.units(), [])
        self.assertEqual(gov.profile_source(isolated_home=home)[0], "dedicated")

    def test_governed_last_confirmation_can_still_revoke_the_slot(self):
        root = self.root
        home = self.one_core()
        def revoke(task):
            active, = gov.units()
            self.assertEqual(active["owner"], task)
            return Denial("selection", "refresh order", "work", "order-refresh")
        policy = replace(governed(root), confirm=revoke)
        engine = lane(root)
        self.assertEqual(engine.step(lambda: ["normal"], policy).state, "waiting")
        self.assertEqual(gov.units(), [])
        self.assertEqual(engine.status()["tasks"][0]["attempt"], 0)
        self.assertFalse((root / "launches").exists())
        (home / "config/usage-profile").write_text("off\n")
        with policy.reserve("other") as disabled:
            self.assertIsNone(disabled)
        self.assertEqual(engine.advance(lambda: ["normal"], governed(root)).state, "delivered")
        self.assertEqual(gov.units(), [])

    def test_governed_timeout_leaves_no_holder_or_late_writer(self):
        self.one_core()
        root = self.root
        (root / "hold-worker").touch()
        (root / "short-timeout").touch()
        try:
            result = lane(root).advance(lambda: ["normal"], governed(root))
        finally:
            (root / "hold-worker").unlink()
        self.assertEqual((result.state, result.detail), ("blocked", "worker timed out"))
        self.assertTrue(lane(root).status()["tasks"][0]["checkpoint"])
        self.assertFalse(list((root / "pool/units").glob("*")))
        self.assertFalse(os.path.lexists(root / "lane/current"))

    def test_capacity_does_not_block_delivery_of_a_finished_worker(self):
        engine = lane(self.root)
        self.assertEqual(engine.step(lambda: ["normal"], lambda task: None).state, "candidate")
        self.assertEqual(engine.advance(lambda: ["normal"], lambda task: Denial("full", "0 slots")).state,
                         "delivered")

    def test_full_host_finishes_existing_work_behind_a_new_priority(self):
        root = self.root
        first = lane(root)
        grants = first.register()
        self.assertEqual(first.step(lambda: ["normal"], lambda _: None).state, "candidate")
        probes = []
        def full(task):
            probes.append(task)
            return Denial("capacity", "occupied")
        order = lambda: ["urgent", "held", "normal"]
        engine = lane(root)
        self.assertEqual(engine.register(), grants)
        # Wait through the deadline, then restore the earlier owner's authority.
        claim = Denial("claimed", "another worker", "normal", "worker-release", task_only=True)
        guarded = Admission(lambda task: claim if task == "normal" else None, full)
        self.assertEqual(engine.step(order, guarded, now=1).state, "waiting")
        self.assertEqual(engine.step(order, guarded, now=16).state, "waiting")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        probes.clear()
        self.assertEqual(engine.step(order, full, now=17).state, "installing")
        self.assertEqual(engine.step(order, full, now=18).state, "delivered")
        self.assertEqual(probes, ["urgent"])
        self.assertEqual(engine.step(order, full, now=19).state, "waiting")
        self.assertEqual(engine.receipt("normal")["attempt"], 1)
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual([(w["task"], w["since"], w["owner"]) for w in engine.waits()],
                         [("held", 1, "urgent"), ("urgent", 1, "admission")])
        self.assertEqual([n["code"] for n in engine.notices()
                          if n["task"] == "urgent" and n["code"] == "capacity"], ["capacity"])

    def test_full_host_secures_an_interrupted_draft_but_never_starts_a_retry(self):
        root = self.root
        (root / "return-early").write_text("19")
        jobs = lane(root).jobs
        jobs["normal"] = replace(jobs["normal"], project="other")
        before = Dispatch(root / "lane", jobs)
        before.register()
        self.assertEqual(before.step(lambda: ["urgent"], lambda _: None).state, "retrying")
        next_order = lambda: ["normal", "urgent"]
        after = Dispatch(root / "lane", jobs)
        def full(task):
            self.assertEqual(task, "normal")
            return Denial("capacity", "occupied")
        self.assertEqual(after.advance(next_order, full).state, "waiting")
        row, = [row for row in after.status()["tasks"] if row["task"] == "urgent"]
        self.assertEqual((row["phase"], row["attempt"]), ("ready", 1))
        self.assertTrue(row["checkpoint"])
        self.assertEqual((root / "launches").read_text(), "urgent\n")
        # Restored capacity still belongs to the new head of the queue.
        self.assertEqual(after.advance(next_order, lambda _: None).task, "normal")
        self.assertEqual(after.advance(next_order, lambda _: None).state, "delivered")
        self.assertEqual((root / "launches").read_text().splitlines(), ["urgent", "normal", "urgent"])
        self.assertEqual(after.receipt("urgent")["attempt"], 2)

    def test_native_claim_after_launch_defers_verification_and_installation(self):
        root = self.root
        engine = lane(root)
        home = root / "home"
        state = home / "state"
        state.mkdir(parents=True)
        brief = home / "data/normal/brief.md"
        brief.parent.mkdir(parents=True)
        brief.write_text("Deliver once.\n")
        controls = HomeControls(home)
        order = lambda: ["normal"]
        self.assertEqual(engine.step(order, lambda _: None).state, "candidate")
        owner = state / "normal.meta"
        owner.write_text("kind=ship\n")
        self.assertEqual(engine.step(order, controls.admission).state, "waiting")
        self.assertEqual(engine.waits()[0]["trigger"], "worker-release")
        self.assertIsNone(engine.receipt("normal"))
        owner.unlink()
        # The private home has no capacity provider. Resuming an existing
        # delivery never consumes a new worker grant.
        self.assertEqual(engine.step(order, controls.admission).state, "installing")
        parked = state / "normal.parked"
        parked.write_text("park_phase=parked\n")
        replacement = lane(root)
        self.assertEqual(replacement.step(order, controls.admission).state, "waiting")
        self.assertEqual(replacement.waits()[0]["code"], "claimed")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        parked.unlink()
        brief.unlink()
        self.assertEqual(replacement.step(order, controls.admission).state, "waiting")
        self.assertEqual(replacement.waits()[0]["code"], "brief")
        self.assertFalse(os.path.lexists(root / "lane/current"))
        brief.write_text("Deliver once.\n")
        self.assertEqual(replacement.advance(order, controls.admission).state, "delivered")
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(replacement.waits(), [])

    def test_existing_owner_does_not_occupy_a_second_lane(self):
        root = self.root
        owner = root / "home/state/urgent.parked"
        owner.parent.mkdir(parents=True)
        owner.write_text("park_phase=parked\n")
        controls = HomeControls(root / "home")
        engine = lane(root)
        order = lambda: ["urgent", "normal"]
        def admit(task):
            if task == "urgent":
                return controls.admission(task)
        result = engine.advance(order, admit)
        self.assertEqual((result.state, result.task), ("delivered", "normal"))
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertEqual(engine.step(order, admit).state, "waiting")
        self.assertEqual([(w["task"], w["owner"], w["trigger"]) for w in engine.waits()],
                         [("urgent", "urgent", "worker-release")])
        self.assertIsNone(engine.receipt("urgent"))

    def test_global_denial_does_not_probe_every_queued_task(self):
        engine = lane(self.root)
        probes = []
        def admit(task):
            probes.append(task)
            return Denial("quota", "no budget", "quota", "refill")
        result = engine.step(lambda: ["urgent", "normal"], admit, now=1)
        self.assertEqual((result.state, result.due), ("waiting", 16))
        self.assertEqual(probes, ["urgent"])
        self.assertFalse((self.root / "launches").exists())

    def test_claimed_install_keeps_its_project_reserved_only(self):
        root = self.root
        jobs = lane(root).jobs
        one = replace(jobs["normal"], project="one")
        two = replace(jobs["normal"], project="two")
        engine = Dispatch(root / "lane", {"first": one, "later": one, "unrelated": two})
        for phase in ("candidate", "installing"):
            self.assertEqual(engine.step(lambda: ["first"], lambda _: None).state, phase)
        probes = []
        claim = Denial("claimed", "another worker", "first", "worker-release", task_only=True)
        checks = Admission(lambda task: claim if task == "first" else None, probes.append)
        result = engine.advance(lambda: ["first", "later", "unrelated"], checks)
        self.assertEqual((result.state, result.task), ("delivered", "unrelated"))
        self.assertEqual(probes, ["unrelated", "unrelated"])
        self.assertFalse(os.path.lexists(root / "lane/project-one/current"))
        self.assertTrue((root / "lane/project-two/current/app.py").exists())
        self.assertEqual({w["task"]: w["trigger"] for w in engine.waits()},
                         {"first": "worker-release", "later": "installation-release"})
        self.assertIsNone(engine.receipt("later"))
        self.assertEqual(engine.advance(lambda: ["first"], lambda _: None).state, "delivered")
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal", "normal"])

    def test_one_lane_keeps_independent_project_installations(self):
        root = self.root
        source = root / "second source"
        git(root, "clone", "-q", "--no-local", str(root / "source"), str(source))
        (source / "second.txt").write_text("second project")
        git(source, "add", "second.txt")
        git(source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "commit", "-qm", "Separate repository")
        one = replace(lane(root).jobs["normal"], project="one")
        two = replace(one, source=source, base=git(source, "rev-parse", "HEAD"), project="two")
        jobs = {"first": one, "later": one, "second": two}
        engine = Dispatch(root / "lane", jobs)
        self.assertEqual(engine.step(lambda: ["first"], lambda _: None).state, "candidate")
        self.assertEqual(engine.step(lambda: ["first"], lambda _: None).state, "installing")
        # The next controller has no authority to finish the first switch.
        replacement = Dispatch(root / "lane", {"later": one, "second": two})
        result = replacement.advance(lambda: ["later", "second"], lambda _: None)
        self.assertEqual((result.state, result.task), ("delivered", "second"))
        first = root / "lane/project-one/current"
        second = root / "lane/project-two/current"
        self.assertFalse(os.path.lexists(first))
        self.assertEqual((second / "second.txt").read_text(), "second project")
        self.assertEqual(git(second, "rev-parse", "HEAD"), engine.receipt("second")["head"])
        original = second.lstat()
        self.assertEqual(replacement.step(lambda: ["later"], lambda _: None).state, "held")
        self.assertEqual([(w["task"], w["owner"], w["trigger"]) for w in engine.waits()],
                         [("later", "first", "installation-release")])
        self.assertIsNone(engine.receipt("later"))
        self.assertEqual(engine.advance(lambda: ["first"], lambda _: None).state, "delivered")
        self.assertEqual(git(first, "rev-parse", "HEAD"), engine.receipt("first")["head"])
        self.assertFalse((first / "second.txt").exists())
        self.assertEqual(second.lstat().st_ino, original.st_ino)
        self.assertEqual((root / "launches").read_text().splitlines(), ["normal", "normal"])
        self.assertEqual(engine.receipt("first")["project"], "one")
        self.assertEqual(engine.receipt("second")["project"], "two")

    def test_previous_lane_resumes_without_repeating_the_worker(self):
        root = self.root
        engine = lane(root)
        self.assertEqual(engine.step(lambda: ["normal"], lambda _: None).state, "candidate")
        db = sqlite3.connect(root / "lane/dispatch.sqlite3")
        try:
            db.executescript("""
                ALTER TABLE runs RENAME TO current_runs;
                CREATE TABLE runs AS SELECT task, binding, token, phase, attempt, checkpoint,
                    head, prior, detail FROM current_runs;
                DROP TABLE current_runs;
            """)
        finally:
            db.close()
        self.assertEqual(run(root).state, "delivered")
        self.assertEqual(lane(root).receipt("normal")["project"], "")
        self.assertEqual(lane(root).receipt("normal")["checkout"], "released")
        self.assertTrue((root / "lane/current/app.py").is_file())
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_project_target_cannot_alias_another_installation(self):
        root = self.root
        job = lane(root).jobs["normal"]
        with self.assertRaises(ValueError):
            replace(job, project="../other")
        (root / "lane/project-copy").symlink_to(root / "source", target_is_directory=True)
        engine = Dispatch(root / "lane", {"normal": replace(job, project="copy")})
        self.assertEqual(engine.step(lambda: ["normal"], lambda _: None).state, "blocked")
        self.assertFalse((root / "source/repository").exists())
        self.assertFalse((root / "launches").exists())

    def test_denial_expires_on_pause_and_duplicate_events_are_harmless(self):
        engine = lane(self.root)
        def denied(task):
            return Denial("full", "0 slots")
        engine.step(lambda: ["normal"], denied, now=1)
        engine.step(lambda: [], denied, now=30)
        self.assertEqual(engine.step(lambda: ["normal"], denied, now=31).due, 46)
        for i in range(500):
            engine.step(lambda: ["normal"], denied, now=46 + i)
        self.assertEqual(len(engine.notices()), 1)
        self.assertFalse((self.root / "launches").exists())
        self.assertFalse((self.root / "lane/repository").exists())

    def test_unchanged_idle_and_blocked_inputs_do_not_touch_disk(self):
        engine = lane(self.root)
        journal = self.root / "lane/dispatch.sqlite3"
        for items in ([], ["urgent"], []):
            def tick():
                return engine.step(lambda: items, lambda _: Denial("capacity", "occupied"), now=42)
            tick()
            os.utime(journal, (1000, 1000))
            for _ in range(10):
                self.assertEqual(tick().state, "waiting" if items else "idle")
            self.assertEqual(journal.stat().st_mtime, 1000)
        self.assertFalse((self.root / "lane/repository").exists())

    def test_lower_priority_wait_keeps_age_when_promoted(self):
        root = self.root
        engine = lane(root)
        def deny(task):
            return Denial("quota", "waiting for the scheduled refill", "quota", "refill")
        engine.step(lambda: ["normal", "urgent"], deny, now=1)
        second = lane(root).step(lambda: ["urgent", "normal"], deny, now=14)
        self.assertEqual(second.due, 16)
        engine.step(lambda: ["urgent", "normal"], deny, now=16)
        self.assertEqual({n["task"] for n in engine.notices()}, {"urgent", "normal"})
        pending = {row["task"]: row for row in lane(root).waits()}
        self.assertEqual((pending["urgent"]["owner"], pending["urgent"]["trigger"]), ("quota", "refill"))
        self.assertEqual((pending["normal"]["owner"], pending["normal"]["since"]), ("urgent", 1))
        engine.step(lambda: ["urgent"], deny, now=20)
        self.assertEqual([w["task"] for w in engine.waits()], ["urgent"])

    def test_queue_turn_changes_update_the_owner_without_repeating_the_page(self):
        root = self.root
        def step(first, reading, at):
            return lane(root).step(lambda: [first, "normal"],
                                   lambda _: Denial("capacity", reading), now=at)
        step("urgent", "high contention", 1)
        step("urgent", "critical contention", 16)
        step("held", "critical contention", 17)
        step("held", "high contention", 18)
        engine = lane(root)
        pages = [r for r in engine.notices() if r["task"] == "normal"]
        self.assertEqual([r["code"] for r in pages], ["order"])
        waits = {r["task"]: r for r in engine.waits()}
        self.assertEqual((waits["normal"]["owner"], waits["normal"]["since"]), ("held", 1))
        self.assertEqual(waits["held"]["detail"], "high contention")
        engine.step(lambda: ["normal"], lambda _: Denial("memory", "restore headroom"), now=19)
        self.assertEqual([r["code"] for r in engine.notices() if r["task"] == "normal"],
                         ["order", "memory"])

    def test_older_release_stays_active_on_a_failed_upgrade(self):
        root = self.root
        self.assertEqual(run(root).state, "delivered")
        old = lane(root).receipt("normal")["head"]
        job = replace(lane(root).jobs["normal"], base=old,
                      worker=(sys.executable, "-c", """import subprocess
from pathlib import Path
Path("extra.txt").write_text("upgrade")
subprocess.run(["git", "add", "extra.txt"], check=True)
subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "commit", "-qm", "New release"], check=True)
"""))
        (root / "reject").touch()
        engine = Dispatch(root / "lane", {"upgrade": job})
        self.assertEqual(engine.advance(lambda: ["upgrade"], lambda task: None).state, "blocked")
        self.assertEqual(git(root / "lane/current", "rev-parse", "HEAD"), old)
        self.assertFalse((root / "lane/current/extra.txt").exists())
        self.assertIsNone(engine.receipt("upgrade"))

    def test_verifier_cannot_change_candidate(self):
        root = self.root
        check = (sys.executable, "-c", "open('app.py','w').write('bad')")
        job = replace(lane(root).jobs["normal"], check=check)
        result = Dispatch(root / "lane", {"normal": job}).advance(lambda: ["normal"], lambda task: None)
        self.assertEqual(result.state, "blocked")
        self.assertFalse(os.path.lexists(root / "lane/current"))

    def test_revocation_during_preparation_prevents_launch(self):
        root = self.root
        snapshots = iter([["normal"], []])
        result = lane(root).advance(lambda: next(snapshots), lambda task: None)
        self.assertEqual(result.state, "idle")
        self.assertFalse((root / "launches").exists())
        self.assertEqual(run(root).state, "delivered")

    def test_claim_during_preparation_does_not_consume_an_attempt(self):
        root = self.root
        (root / "one-try").touch()
        def admission(task):
            if next((root / "lane").glob("work-*"), None):
                return Denial("claimed", "another worker", task, "worker-release")
        result = lane(root).step(lambda: ["normal"], admission, now=42)
        self.assertEqual((result.state, result.due), ("waiting", 57))
        self.assertFalse((root / "launches").exists())
        self.assertEqual(lane(root).waits()[0]["trigger"], "worker-release")
        self.assertEqual(run(root).state, "delivered")
        self.assertEqual(lane(root).receipt("normal")["attempt"], 1)
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_admission_flapping_does_not_restart_the_wait_clock(self):
        engine = lane(self.root)
        denied = Denial("capacity", "insufficient room")
        self.assertEqual(engine.step(lambda: ["normal"], lambda _: denied, now=10).due, 25)
        for now in (18, 25, 30):
            grants = iter((None, denied))
            decision = engine.step(lambda: ["normal"], lambda _: next(grants), now=now)
            self.assertEqual(decision.state, "waiting")
        self.assertEqual([item["since"] for item in engine.notices()], [10])
        self.assertFalse((self.root / "launches").exists())

    def test_reorder_during_a_step_does_not_start_a_second_worker(self):
        root = self.root
        snapshots = iter([["normal", "urgent"], ["normal", "urgent"], ["urgent", "normal"]])
        result = lane(root).advance(lambda: next(snapshots), lambda task: None)
        self.assertEqual((result.state, result.task), ("reordered", "urgent"))
        self.assertEqual((root / "launches").read_text(), "normal\n")
        self.assertFalse(os.path.lexists(root / "lane/current"))

    def test_scan_polls_only_the_active_literal_controls(self):
        from unittest.mock import patch
        root = self.root
        control = root / "order"
        deferred = root / "cold"
        deferred.mkdir()
        files = [DirSpec(root, lambda _: True, literals=["order"], poll_literals=True),
                 DirSpec(deferred, lambda _: True, literals=["brief"])]
        with patch.object(os, "scandir", side_effect=AssertionError("unexpected directory walk")):
            scan = ScanAdapter(files)
            control.write_text('["urgent"]')
            (deferred / "brief").touch()
            self.assertEqual([event[1] for event in scan.cycle()], ["order"])
            self.assertEqual(scan.cycle(), [])
            self.assertEqual([event[1] for event in scan.scan_all()], ["brief"])
            scan.close()

    def test_new_work_is_accounted_for_while_the_only_worker_is_busy(self):
        root = self.root
        (root / "order").write_text('["normal"]')
        (root / "available").touch()
        (root / "hold-worker").touch()
        engine = lane(root)
        with (root / "service.log").open("ab") as log:
            service = subprocess.Popen([sys.executable, "-B", __file__, "serve", root],
                                       stdout=log, stderr=log)
            def wait_for(check):
                for _ in range(260):
                    if check():
                        return
                    self.assertIsNone(service.poll(), (root / "service.log").read_text())
                    time.sleep(.05)
                self.fail("the busy lane did not account for new work")
            try:
                wait_for(lambda: (root / "launches").is_file())
                new = root / "next-order"
                new.write_text('["normal", "urgent"]')
                new.replace(root / "order")
                wait_for(lambda: engine.notices())
                self.assertEqual([n["task"] for n in engine.notices()], ["urgent"])
                self.assertEqual([(w["owner"], w["trigger"]) for w in engine.waits()],
                                 [("normal", "lane-release")])
                self.assertIsNone(engine.receipt("normal"))
                self.assertEqual((root / "launches").read_text(), "normal\n")
                self.assertEqual(engine.step(lambda: ["urgent"], lambda _: None).state, "busy")
                (root / "order").write_text('["normal"]')
                wait_for(lambda: not engine.waits())
            finally:
                (root / "stop").touch()
                (root / "hold-worker").unlink()
                service.wait(timeout=35)
            self.assertEqual(service.returncode, 0, (root / "service.log").read_text())
        self.assertEqual(run(root).state, "delivered")
        self.assertEqual((root / "launches").read_text(), "normal\n")

    def test_host_exit_releases_event_ownership(self):
        root = self.root
        (root / "order").write_text("[]")
        host = subprocess.Popen([sys.executable, "-B", __file__, "serve", root])
        try:
            for _ in range(400):
                if (root / "events").exists():
                    break
                self.assertIsNone(host.poll())
                time.sleep(.05)
            self.assertTrue((root / "events").exists())
            host.terminate()
            host.wait(timeout=10)
            with (root / "lane/events.lock").open("a") as owner:
                for _ in range(200):
                    try:
                        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        time.sleep(.05)
                else:
                    self.fail("event owner survived its host")
            self.assertFalse((root / "launches").exists())
        finally:
            (root / "stop").touch()
            host.wait(timeout=35)

    def test_one_start_survives_controller_losses_and_deadline(self):
        root = self.root
        (root / "order").write_text('["normal"]')
        (root / "crash-after-switch").touch()
        (root / "release").touch()
        engine = lane(root)
        with (root / "service.log").open("ab") as log:
            service = subprocess.Popen([sys.executable, "-B", __file__, "serve", root],
                                       stdout=log, stderr=log)

            def wait_for(predicate):
                deadline = time.monotonic() + 50
                while not predicate():
                    if service.poll() is not None or time.monotonic() > deadline:
                        self.fail((root / "service.log").read_text())
                    time.sleep(.05)
            try:
                wait_for(lambda: (root / "events").exists() and
                         "waiting normal" in (root / "events").read_text())
                updated = root / "incoming"
                updated.write_text(json.dumps(["urgent"]))
                updated.replace(root / "order")
                wait_for(lambda: any(n["task"] == "urgent" for n in engine.notices()))
                self.assertFalse((root / "launches").exists())
                (root / "available").touch()
                wait_for(lambda: engine.receipt("urgent") is not None)
                self.assertEqual((root / "launches").read_text().splitlines(), ["urgent", "urgent"])
                self.assertEqual(len([n for n in engine.notices() if n["task"] == "urgent"]), 1)
                self.assertEqual(engine.receipt("urgent")["head"], git(root / "lane/current", "rev-parse", "HEAD"))
                wait_for(lambda: "delivered urgent" in (root / "events").read_text())
            finally:
                (root / "stop").touch()
                service.wait(timeout=35)
            self.assertEqual(service.returncode, 0, (root / "service.log").read_text())

    def test_retry_budget_retains_the_only_copy_of_uncommitted_work(self):
        root = self.root
        (root / "release").touch()
        (root / "order").write_text(json.dumps(["urgent"]))
        (root / "one-try").touch()
        self.interrupt()
        result = run(root)
        self.assertEqual(result.state, "blocked")
        self.assertIn("budget", result.detail)
        self.assertEqual((root / "launches").read_text(), "urgent\n")
        self.assertEqual(next((root/"lane").glob("work-*/draft.txt")).read_bytes(), b"one-time draft\x00")
        self.assertEqual(len(git(root/"lane/repository", "for-each-ref", "--format=%(refname)",
                                 "refs/firstmate/archive").splitlines()), 1)


if __name__ == "__main__":
    if sys.argv[1:2] == ["serve"]:
        listen(Path(sys.argv[2]))
    elif sys.argv[1:2] == ["drive"]:
        # Background test shells can start with SIGINT ignored.
        signal.signal(signal.SIGINT, signal.default_int_handler)
        (Path(sys.argv[2]) / "controller.pid").write_text(str(os.getpid()))
        print(run(Path(sys.argv[2])))
    elif sys.argv[1:2] == ["governed"]:
        base = Path(sys.argv[2])
        print(lane(base).advance(lambda: ["normal"], governed(base)))
    else:
        unittest.main(verbosity=2)
PYCASES
python3 -B "$tmp/cases.py" "$@"
