#!/usr/bin/env bash
# Home index writes, read-only synchronization probes and recovery notices.
# Exercise bin/fm_dispatch_command.py, bin/fm-ff-lib.sh, bin/fm_owned_wait.py,
# bin/fm_wait_sources.py, bin/fm_autonomy.py and the real watcher page owner.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
scratch=$(fm_test_tmproot fm-home-git-index)
python3 -B - "$ROOT/bin" "$scratch" <<'PY'
import json
import os
from pathlib import Path
import re
import signal
import subprocess as sp
import sys
import time
import unittest

tools, root = map(Path, sys.argv[1:])
sys.path.insert(0, str(tools))
from fm_dispatch_command import execute


class Index(unittest.TestCase):
    def setUp(self):
        self.case = root / self._testMethodName
        self.home = self.case / "target home"
        self.home.mkdir(parents=True)
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.case), GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0", FM_LIVE="0", FM_TEST_REMOTE="0",
                        FM_HOME=str(self.home), FM_USAGE_PROFILE="off", FM_DIAGNOSTICS="0",
                        FM_GOVERNOR_DIR=str(self.case / "units"), FM_TEST_LOCK_DIR=str(self.case / "slots"),
                        FM_CONFIG_OVERRIDE=str(self.case / "config"), FM_DATA_OVERRIDE=str(self.case / "data"),
                        FM_STATE_OVERRIDE=str(self.case / "state"), FM_CLEANUP_AUTO="0", FM_BUDGETS="0")
        self.state = self.case / "state"
        for d in ("config", "data", "state", "slots"):
            (self.case / d).mkdir()
        self.queue = self.state / ".wake-queue"
        self.run_git("init", "-q")
        self.lock = self.home / ".git/index.lock"
        self.content = self.home / "draft"
        self.content.write_text("previous\n")
        self.run_git("add", "draft")
        self.run_git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                     "commit", "-qm", "Initial")
        self.content.write_text("uncommitted draft\n")

    def run_git(self, *args):
        return sp.check_output(["git", *args], cwd=self.home, env=self.env, timeout=10, text=True)

    def writer(self):
        (self.home / ".gitattributes").write_text("draft filter=pending\n")
        return ["git", "-c", "filter.pending.clean=echo reached > inside && exec sleep 30", "add", "draft"]

    def check_wait(self):
        sp.run(["bash", "-c", '. "$1/fm-watch.sh"; unset FM_GOVERNOR_DIR; owned_wait_poll', "_", tools],
               cwd=self.home, env=self.env, timeout=12, check=True)

    def explain(self):
        # The requested home can differ from the calling shell's home.
        (self.home / "state").mkdir(exist_ok=True)
        return json.loads(sp.check_output(
            [sys.executable, "-B", tools / "fm-dispatch-local.py", "--home", self.home, "status", "--explain"],
            env=dict(self.env, FM_HOME=str(self.case / "other")), cwd=self.case, text=True, timeout=10))

    def test_timeout_allows_git_to_retire_its_own_lock(self):
        with (self.case / "lease").open("w") as lease, self.assertRaises(sp.TimeoutExpired):
            execute(self.writer(), lease.fileno(), 2, cwd=self.home, env=self.env,
                    stdout=sp.DEVNULL, stderr=sp.DEVNULL)
        self.assertTrue((self.home / "inside").is_file())
        self.assertFalse(self.lock.exists(), "timed-out Git left its index lock")
        self.assertEqual(self.run_git("show", ":draft"), "previous\n")
        self.assertEqual(self.content.read_text(), "uncommitted draft\n")
        self.run_git("add", "draft")
        self.assertEqual(self.run_git("show", ":draft"), "uncommitted draft\n")

    def test_priority_wrapper_preserves_git_cleanup(self):
        # Run the real deadline owner in a separate process. A portable env
        # prefix stands in for ionice or taskpolicy on hosts without either.
        script = """
import subprocess, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_governor as governor
from fm_dispatch_command import reserve, run_job
priority = governor.priority_args
governor.priority_args = lambda profile: priority(profile) or ['env']
with reserve(Path.cwd(), 'index-test') as slot, open('lease', 'w') as lease:
    try:
        run_job(dict(argv=sys.argv[2:], timeout=2, slot=slot.description), lease.fileno())
    except subprocess.TimeoutExpired:
        sys.exit(0)
    raise AssertionError('slow filter did not time out')
"""
        fixture = self.case / "machine.json"
        fixture.write_text(json.dumps(dict(hardware=dict(cores=2, memory=8 << 30),
            sample=dict(outside=0, runnable=0, available=6 << 30, swapin=0, psi_some=None,
                        psi_full=None, pressure_level=1))))
        sp.run([sys.executable, "-B", "-c", script, tools, *self.writer()], cwd=self.home,
               env=dict(self.env, FM_GOVERNOR_FIXTURE=str(fixture)), check=True, timeout=15)
        self.assertTrue((self.home / "inside").is_file())
        self.assertFalse(self.lock.exists(), "priority wrapper hid the Git command")
        self.assertEqual(self.content.read_text(), "uncommitted draft\n")

    def test_killed_writer_pages_once_across_restarts_and_rearms(self):
        with sp.Popen(self.writer(), cwd=self.home, env=self.env, start_new_session=True) as child:
            try:
                end = time.monotonic() + 6
                while time.monotonic() < end and not (self.home / "inside").is_file():
                    time.sleep(0.025)
                self.assertTrue(self.lock.is_file())
                self.check_wait()
                self.assertIsNone(child.poll())
                self.assertTrue(self.lock.exists())
                self.assertFalse(self.queue.exists() and self.queue.stat().st_size)
            finally:
                if child.returncode is None:
                    os.killpg(child.pid, signal.SIGKILL)
                child.wait(timeout=5)
        self.assertTrue(self.lock.exists())
        past = time.time() - 650
        os.utime(self.lock, (past, past))
        before = self.lock.stat().st_ino, self.lock.read_bytes()
        self.check_wait()
        self.assertTrue(self.queue.exists(), "abandoned home index lock went unreported")
        original = self.queue.read_bytes()
        self.assertIn(b"index.lock", original)
        self.assertIn(b"owner=firstmate", original)
        self.check_wait()
        self.assertEqual(self.queue.read_bytes(), original)
        drain = ["bash", tools / "fm-wake-drain.sh"]
        result = sp.run(drain, env=self.env, cwd=self.home, text=True, capture_output=True, check=True, timeout=10)
        self.assertIn("index.lock", result.stdout)
        token = re.search(r"--recovery-generation ([A-Za-z0-9._-]+)", result.stderr)[1]
        sequence = original.decode().split("\t")[1]
        sp.run([*drain, "--ack", sequence, "--recovery-generation", token], cwd=self.home,
               env=self.env, capture_output=True, check=True, timeout=10)
        self.check_wait()
        self.assertEqual(self.queue.read_bytes(), b"")
        self.assertEqual(before, (self.lock.stat().st_ino, self.lock.read_bytes()))
        self.assertEqual(self.content.read_text(), "uncommitted draft\n")
        self.lock.rename(self.case / "kept")
        self.check_wait()
        self.assertNotIn("home_git_index", self.explain())
        self.assertFalse(list((self.state / "owned-waits/paged").glob("firstmate-fault:git-index:*")))
        self.lock.write_bytes(b"another unfinished index")
        os.utime(self.lock, (past, past))
        self.check_wait()
        self.assertIn(b"index.lock", self.queue.read_bytes())
        self.assertEqual(self.lock.read_bytes(), b"another unfinished index")

    def test_linked_home_uses_its_own_index_and_read_only_diagnostic(self):
        linked = self.case / "linked"
        self.run_git("worktree", "add", "-q", "--detach", linked, "HEAD")
        self.home = linked
        self.env["FM_HOME"] = str(linked)
        lock = linked / self.run_git("rev-parse", "--git-path", "index.lock").strip()
        def report():
            data = sp.check_output([sys.executable, "-B", tools / "fm-budgets.py", "autonomy"],
                                   cwd=linked, env=self.env, text=True, timeout=10)
            return json.loads(data)["invariants"]["home_git_index"]
        self.lock.touch()
        past = time.time() - 1200
        os.utime(self.lock, (past, past))
        self.assertEqual(report()["value"], 0)
        lock.touch()
        self.assertEqual(report()["status"], "ok")
        os.utime(lock, (past, past))
        self.assertEqual(report()["status"], "violated")
        self.assertTrue(self.explain()["home_git_index"]["overdue"])
        self.assertFalse(self.queue.exists())
        self.check_wait()
        self.assertTrue(report()["waits"][0]["paged"])
        self.assertTrue(self.lock.exists() and lock.exists())

    def test_home_status_does_not_refresh_the_index(self):
        self.content.write_text("previous\n")
        past = time.time() - 4000
        os.utime(self.content, (past, past))
        index = self.lock.with_name("index")
        before = index.read_bytes()
        for ignore in ("no", "yes"):
            observed = sp.check_output(["bash", "-c", '. "$1/fm-ff-lib.sh"; dirty_status "$FM_HOME" "$2"',
                                        "_", tools, ignore], cwd=self.home, env=self.env)
            self.assertFalse(observed)
            self.assertEqual(before, index.read_bytes(), "a read-only sync probe rewrote the index")


unittest.main(argv=["index"], verbosity=2)
PY
