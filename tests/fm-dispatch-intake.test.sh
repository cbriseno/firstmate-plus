#!/usr/bin/env bash
# Single-source task filing through fm-dispatch-local.py and fm_dispatch_intake.py.
set -eu
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
tmp=$(fm_test_tmproot fm-intake)
export FM_LIVE=0 FM_GOVERNOR_DIR="$tmp/pool" PYTHONDONTWRITEBYTECODE=1
python3 -B - "$ROOT/bin" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

BIN = Path(sys.argv.pop(1)).resolve()
sys.path.insert(0, str(BIN))
import fm_dispatch_intake as intake
from fm_dispatch import Dispatch, home_environment
from fm_dispatch_evidence import Evidence
from fm_local_run import LocalRun

WORKER = r"""
from pathlib import Path
import subprocess, sys
with Path(sys.argv[1]).open("a") as out:
    print(sys.argv[2], file=out)
Path("result").write_text(sys.argv[2])
subprocess.run(["git", "add", "result"], check=True)
subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=fixture@example.invalid",
                "commit", "-qm", "Prepare report"], check=True)
"""
CHECK = r"""#!/usr/bin/env python3
import json, os
from pathlib import Path
task = os.environ["FM_CHECK_TASK"]
assert Path("result").read_text() == task
if os.environ["FM_CHECK_PHASE"] == "installed":
    assert Path.cwd() == (Path.home() / "current").resolve()
    rows = [dict(text='Install the "$5" report.', status="fulfilled", evidence="Read back the installed report."),
            dict(text="Preserve the task ID.", status="fulfilled", evidence="Matched every character of " + task)]
    report = dict(task=task, head=os.environ["FM_CHECK_HEAD"], requirements=rows)
    Path(os.environ["FM_CHECK_REPORT"]).write_text(json.dumps(report))
"""


class Intake(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="direct intake ")
        self.addCleanup(tmp.cleanup)
        root = self.root = Path(tmp.name).resolve()
        self.home = root / "home"
        for name in ("config", "data", "state"):
            (self.home / name).mkdir(parents=True)
        self.env = home_environment(self.home)
        self.data = self.home / "data"
        self.board = self.data / "backlog.md"
        self.board.write_text("## In flight\n\n## Queued\n\n## Done\n")
        (self.data / "projects.md").write_text("- first [local-only] - First\n- next [local-only] - Next\n")
        (self.home / ".tasks.toml").write_text('backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n')
        (self.home / "config/usage-profile").write_text("off\n")
        (self.home / "config/lane-capacity").write_text("1\nmax-load1 100000\n")
        self.repo = root / "repo"
        self.repo.mkdir()
        self.run_command("git", "init", "-q", "-b", "main", self.repo)
        self.run_command("git", "-C", self.repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                         "commit", "--allow-empty", "-qm", "Base")
        self.base = self.run_command("git", "-C", self.repo, "rev-parse", "HEAD").strip()
        self.check = root / "approved"
        self.check.write_text(CHECK)
        self.check.chmod(0o700)
        self.log = root / "launches"
        self.file = root / "trusted requests.json"

    def run_command(self, *argv, rc=0):
        proc = subprocess.run(argv, env=self.env, text=True, timeout=90, capture_output=True)
        self.assertEqual(proc.returncode, rc, (proc.stdout, proc.stderr))
        return proc.stdout

    def driver(self, *args, rc=0):
        output = self.run_command(sys.executable, "-B", BIN / "fm-dispatch-local.py",
                                  "--home", self.home, *args, rc=rc)
        return [json.loads(line) for line in output.splitlines()]

    def tasks(self, *args):
        return self.run_command("bash", BIN / "fm-tasks-axi.sh", *args)

    def request(self, task, project="first", **intake_fields):
        fields = dict(title="Install the report", intent='Install the "$5" report.\n\nPreserve the task ID.')
        fields.update(intake_fields)
        return dict(project=project, source=str(self.repo), base=self.base, intake=fields,
                    worker=[sys.executable, "-B", "-c", WORKER, str(self.log), task],
                    check=dict(evidence_program=str(self.check)), attempts=1)

    def submit(self, specs, rc=0):
        self.file.write_text(json.dumps(specs))
        return self.driver("submit", self.file, rc=rc)

    def test_submit_one_intent_per_project_and_follow_native_dependencies(self):
        specs = {"later": self.request("later", "next", priority=0, blocked_by=["before"]),
                 "before": self.request("before", priority=3)}
        self.assertEqual(self.submit(specs), [{"submitted": ["before", "later"]}])
        before = self.board.read_bytes()
        self.assertEqual(self.submit(specs), [{"submitted": ["before", "later"]}])
        self.assertEqual(self.board.read_bytes(), before)
        self.assertFalse(self.log.exists())
        resolved = intake._inventory(self.home)
        self.assertEqual(resolved["later"]["deps"], [{"type": "blocked-by", "id": "before"}])
        self.assertEqual(resolved["later"]["priority"], 0)
        for name in specs:
            text = (self.data / name / "brief.md").read_text()
            self.assertIn('1. Install the "$5" report.\n2. Preserve the task ID.\n', text)
            self.assertNotIn("subprocess", text)
            self.assertNotIn(str(self.repo), text)
        results = self.driver("run", self.file)
        self.assertEqual([r["task"] for r in results if r["state"] == "delivered"], ["before", "later"])
        self.assertEqual(self.log.read_text().splitlines(), ["before", "later"])
        self.assertEqual(self.submit(specs), [{"submitted": ["before", "later"]}])
        self.assertEqual(self.driver("run", self.file)[0]["state"], "idle")
        for name in specs:
            evidence = json.loads((self.data / name / "acceptance.json").read_text())
            self.assertEqual(len(evidence["requirements"]), 2)
            self.assertEqual(self.board.read_text().count(evidence["head"]), 1)

    def test_existing_requires_explicit_matching_identity_and_keeps_the_hold(self):
        self.tasks("add", "waiting", "Install the report", "--repo", "first", "--kind", "ship", "--priority", "3")
        self.tasks("hold", "waiting", "--kind", "external", "--reason", "Keep current review")
        original = self.board.read_bytes()
        brief = self.data / "waiting/brief.md"
        for entry in (self.request("waiting"), self.request("waiting", "next", existing=True),
                      self.request("waiting", title="Other", existing=True)):
            self.submit({"waiting": entry}, rc=1)
            self.assertFalse(brief.exists())
        self.submit({"waiting": self.request("waiting", existing=True)})
        self.assertEqual(self.driver("run", self.file, rc=75)[0]["state"], "idle")
        self.assertTrue(brief.is_file())
        self.assertEqual(self.board.read_bytes(), original)
        self.assertFalse(self.log.exists())
        self.tasks("unhold", "waiting")
        self.tasks("update", "waiting", "--priority", "1")
        self.driver("submit", self.file)
        self.assertEqual(intake._inventory(self.home)["waiting"]["priority"], 1)
        self.assertEqual(self.driver("run", self.file)[0]["state"], "delivered")

    def test_partial_native_batch_cannot_run_and_the_same_submission_recovers(self):
        requests = {k: self.request(k, k) for k in ("first", "next")}
        self.file.write_text(json.dumps(requests))
        jobs = {}
        for task, spec in requests.items():
            entry = intake.Intake.parse(self.home, spec["intake"])
            proof = Evidence.pin(self.home, task, self.check, brief=entry.brief)
            jobs[task] = LocalRun(self.repo, self.base, tuple(spec["worker"]), (str(self.check),),
                                  project=task, intake=entry, evidence=proof, attempts=1)
        engine = Dispatch(self.home / "state/local-dispatch", jobs)
        fingerprint = hashlib.sha256(self.file.read_bytes()).hexdigest()
        original = intake._add
        def cut(home, fd, key, job):
            self.assertTrue((home / "data" / key / "brief.md").exists())
            if key == "next":
                raise SystemExit(41)
            original(home, fd, key, job)
        with patch.object(intake, "_add", cut), self.assertRaises(SystemExit):
            intake.submit(self.home, engine, self.file, fingerprint)
        self.assertEqual(engine.status()["tasks"], [])
        self.assertEqual(set(intake._inventory(self.home)), {"first"})
        self.assertEqual(len(engine.unfinished()), 2)
        self.assertEqual({w["code"] for w in engine.waits()}, {"filing"})
        subset = self.root / "subset.json"
        subset.write_text(json.dumps({"first": requests["first"]}))
        self.driver("submit", subset, rc=1)
        self.assertEqual(engine.status()["tasks"], [])
        self.assertFalse(self.log.exists())
        # A replacement driver gets only the home and its stop path.
        # Restore the original file after it has already recorded the wait.
        from time import monotonic, sleep
        offline = self.file.with_suffix(".offline")
        self.file.rename(offline)
        stop = self.root / "stop"
        events = self.root / "receiver.log"
        with events.open("w") as stream:
            child = subprocess.Popen([sys.executable, "-B", BIN / "fm-dispatch-local.py",
                                      "--home", self.home, "run", "--until", stop],
                                     env=self.env, stdout=stream, stderr=stream)
            def wait_for(predicate):
                limit = monotonic() + 70
                while not predicate(events.read_text()):
                    self.assertIsNone(child.poll(), events.read_text())
                    self.assertLess(monotonic(), limit, events.read_text())
                    sleep(.08)
            try:
                wait_for(lambda text: "restore original intake" in text)
                self.assertFalse(self.log.exists())
                self.assertEqual({w["owner"] for w in engine.waits()}, {"registrar"})
                offline.rename(self.file)
                wait_for(lambda text: text.count('"delivered"') == 2)
            finally:
                stop.touch()
                child.wait(timeout=50)
            self.assertEqual(child.returncode, 0, events.read_text())
        self.assertEqual(set(intake._inventory(self.home)), {"first", "next"})
        self.assertEqual(len(engine.status()["tasks"]), 2)
        self.assertEqual(engine.unfinished(), {})
        self.assertEqual(engine.waits(), [])
        self.assertEqual(sorted(self.log.read_text().splitlines()), ["first", "next"])
        self.assertTrue(all(row["attempt"] == 1 for row in engine.status()["tasks"]))

    def test_conflicts_cycles_and_ambiguous_intent_create_no_idle_rows(self):
        original = self.board.read_bytes()
        for request in (
            {"bad": self.request("bad", intent="")},
            {"bad": self.request("bad", intent="First\n## Other\nLost text")},
            {"bad": self.request("bad", intent="{TASK}")},
            {"bad": self.request("bad", blocked_by=["missing"])},
            {"bad": self.request("bad", priority=-1)},
            {"one": self.request("one", blocked_by=["two"]), "two": self.request("two", blocked_by=["one"])},
        ):
            self.submit(request, rc=1)
            self.assertEqual(self.board.read_bytes(), original)
        self.tasks("add", "other", "Install the report", "--kind", "ship", "--repo", "first")
        old = self.data / "other/brief.md"
        old.write_text("User's instructions\n")
        self.submit({"first": self.request("first"), "other": self.request("other", existing=True)}, rc=1)
        self.assertEqual(old.read_text(), "User's instructions\n")
        self.assertFalse((self.data / "first").exists())
        self.assertEqual(self.driver("status")[0]["tasks"], [])

    def test_changed_brief_suspends_the_original_grant_even_with_an_ordinary_check(self):
        job = dict(self.request("first"), check=["true"])
        self.submit({"first": job})
        brief = self.data / "first/brief.md"
        original = brief.read_bytes()
        brief.write_text("Changed requirement.\n")
        self.assertEqual(self.driver("run", self.file, rc=75)[0]["state"], "waiting")
        self.assertEqual(self.driver("status")[0]["waits"][0]["code"], "scope")
        self.assertFalse(self.log.exists())
        self.submit({"first": job}, rc=1)
        self.assertEqual(brief.read_text(), "Changed requirement.\n")
        brief.write_bytes(original)
        self.submit({"first": dict(job, worker=["false"])}, rc=1)
        self.assertFalse(self.log.exists())


unittest.main(verbosity=2)
PY
