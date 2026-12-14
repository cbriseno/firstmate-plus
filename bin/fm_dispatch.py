"""Event-driven dispatch pilot. Nothing in a running home starts this module.

One private local directory owns one lane. A trusted caller supplies immutable
task bindings, a fresh ordered eligibility view and a per-task admission check.
Call step on a change, a returned immediate transition or a due deadline. There
is no background loop. An idle or waiting decision starts no children here.
Only foreground, workspace-only executors that retain the lane descriptor can
use this protocol. Remote sessions require a different liveness contract.
"""
import fcntl
import json
import os
import re
import subprocess
from contextlib import closing, contextmanager, ExitStack
from dataclasses import dataclass
from pathlib import Path
import sqlite3
import time
from typing import Callable, Optional
from uuid import uuid4


@dataclass(frozen=True)
class Denial:
    code: str  # Stable constraint, independent of fluctuating readings.
    detail: str
    owner: str = "admission"
    trigger: str = "capacity-change"
    task_only: bool = False


@dataclass(frozen=True)
class Admission:
    """Check task authority at every effect and resource capacity only at launch."""
    authority: Callable[[str], Optional[Denial]]
    capacity: Callable[[str], Optional[Denial]]
    confirm: Optional[Callable[[str], Optional[Denial]]] = None
    reserve: Optional[Callable] = None

    def restriction(self, task):
        reason = self.authority(task)
        if reason is not None and (not isinstance(reason, Denial) or not reason.task_only):
            raise ValueError("invalid task authority result")
        return reason

    def __call__(self, task):
        denied = self.restriction(task)
        return self.capacity(task) if denied is None else denied


@dataclass(frozen=True)
class WorkerFailure:
    """A returned failure is distinct from a lost response after a commit."""
    detail: str
    retry: bool = False


@dataclass(frozen=True)
class Decision:
    state: str
    task: Optional[str] = None
    due: Optional[int] = None
    detail: str = ""


WORK_BUSY = Denial("busy", "work owner is busy", "work", "owner-release")
WORK_UNAVAILABLE = Denial("unavailable", "work snapshot unavailable", "work", "owner-recovery")
RETURN_PENDING = Denial("return", "waiting for the reviewed bundle", "sender", "bundle-arrival", task_only=True)
SCOPE_CHANGED = Denial("scope", "registered task or project changed", "registrar", "scope-restored", task_only=True)
INPUT_PENDING = Denial("request", "restore the submitted request or submit the same grant again",
                       "registrar", "request-restored", task_only=True)


class WorkUnavailable(subprocess.SubprocessError):
    """The native owner did not supply a usable dispatch decision."""
    reason = WORK_UNAVAILABLE


class WorkBusy(WorkUnavailable):
    """The work owner explicitly refused a shared read during a mutation."""
    reason = WORK_BUSY


class CommandInterrupted(Exception):
    """Reacquire exclusive custody before inspecting an interrupted command."""


def order_from(continuations, *, paused):
    """Preserve the work owner's order. Only queued ship rows can enter the pilot."""
    return [row["id"] for row in continuations["tasks"]
            if row["state"] == "queued" and row["kind"] == "ship" and row["id"] not in paused]


def pool_environment():
    # Capacity and command ownership must consult the same machine pool.
    env = {k: str(Path(os.environ[k]).resolve()) for k in ("FM_GOVERNOR_DIR", "FM_TEST_LOCK_DIR")
           if os.environ.get(k)}
    if "FM_GOVERNOR_DIR" in env:
        import fm_governor
        if not fm_governor.shared_pool(Path(env["FM_GOVERNOR_DIR"])):
            for key in ("FM_GOVERNOR_FIXTURE", "FM_GOVERNOR_TIME_SCALE"):
                if os.environ.get(key):
                    env[key] = os.environ[key]
    return env


def home_environment(home):
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "TMPDIR") if k in os.environ}
    env.update(FM_HOME=str(home), HOME=str(home), FM_LIVE="0", FM_DIAGNOSTICS="0",
               PYTHONDONTWRITEBYTECODE="1")
    env.update(pool_environment())
    return env


def capture_order(home):
    return capture_selection(home)[0]


def capture_selection(home):
    """Take a snapshot at a control change in an isolated Firstmate home.

    Use the existing work owner's priority, dependencies and holds. Apply
    course exemptions in a single call to the native pause owner. No worker
    authority is gained by appearing in a snapshot.
    """
    root = Path(home).resolve(strict=True)
    tools = Path(__file__).resolve().parent
    env = home_environment(root)
    response = subprocess.run(
        ["bash", tools / "fm-tasks-axi.sh", "work", "continuations", "--poll"],
        env=env, stdout=subprocess.PIPE, text=True, timeout=60)
    try:
        view = json.loads(response.stdout)
    except json.JSONDecodeError:
        response.check_returncode()
        raise
    if isinstance(view, dict) and view.get("state") == "rejected" and view.get("code") == "busy":
        raise WorkBusy()
    response.check_returncode()
    if (not isinstance(view, dict) or not isinstance(view.get("tasks"), list)
            or not isinstance(view.get("dispatch_revision"), str)
            or not re.fullmatch("[0-9a-f]{64}", view["dispatch_revision"])
            or any(not isinstance(row, dict) or row.get("state") not in ("queued", "in_flight")
                   or not isinstance(row.get("id"), str) or not isinstance(row.get("kind"), str)
                   for row in view["tasks"])):
        raise WorkUnavailable()
    tasks = order_from(view, paused=())
    return unpaused(root, tasks), view["dispatch_revision"]


def dispatch_pauses(root, tasks):
    """Read the native global and per-task course controls in a single call."""
    tasks = tuple(tasks)
    tools = Path(__file__).resolve().parent
    if not all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", task) for task in tasks):
        raise ValueError("invalid task identity")
    script = """
        set -eu
        . "$1"
        state=$FM_HOME/state
        if fm_autodispatch_paused "$state"; then printf 'automatic\\n'; exit 0; fi
        while IFS= read -r task; do
            if fm_general_pause_applies "$state" "$task"; then
                printf 'general %s\\n' "$task"
            else
                printf 'clear %s\\n' "$task"
            fi
        done
    """
    reply = subprocess.run(["bash", "-c", script, "_", tools / "fm-autodispatch-pause-lib.sh"],
                           input="".join(task + "\n" for task in tasks), stdout=subprocess.PIPE,
                           check=True, text=True, env=home_environment(root), timeout=10)
    if reply.stdout == "automatic\n":
        return dict.fromkeys(tasks, "automatic")
    lines = reply.stdout.splitlines()
    if len(lines) != len(tasks):
        raise ValueError("incomplete native pause response")
    paused = {}
    for expected, line in zip(tasks, lines):
        kind, _, task = line.partition(" ")
        if kind not in ("general", "clear") or task != expected:
            raise ValueError("unexpected native pause response")
        if kind != "clear":
            paused[task] = kind
    return paused


def unpaused(root, tasks):
    tasks = tuple(tasks)
    paused = dispatch_pauses(root, tasks)
    return [task for task in tasks if task not in paused]


class Dispatch:
    """Each step runs at most one worker, verification or installation action.

    Persist intent before an external effect. After a crash, consult the exact
    workspace or installation before deciding whether any action is still due.
    Each task ID denotes one immutable request within this lane.
    """

    def __init__(self, directory, jobs, *, wait_seconds=900, completion=None):
        self.root = Path(directory).resolve()
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.jobs = dict(jobs)
        self.additions = {}
        self.missing = {}
        self.filings = {}
        self.completion = completion
        if not 0 <= wait_seconds <= 900:
            raise ValueError("wait deadline must be within 15 minutes")
        self.wait_seconds = wait_seconds
        with self._db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS runs (
                    task TEXT PRIMARY KEY, binding TEXT NOT NULL, token TEXT UNIQUE NOT NULL,
                    project TEXT NOT NULL DEFAULT '',
                    phase TEXT NOT NULL, attempt INTEGER NOT NULL DEFAULT 0,
                    checkpoint TEXT, head TEXT, prior TEXT, detail TEXT NOT NULL DEFAULT '', checkout TEXT);
                CREATE TABLE IF NOT EXISTS submissions (
                    task TEXT PRIMARY KEY, path TEXT NOT NULL, digest TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS filings (
                    task TEXT PRIMARY KEY, binding TEXT NOT NULL, path TEXT NOT NULL, digest TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS verification (
                    task TEXT PRIMARY KEY, binding TEXT NOT NULL, head TEXT NOT NULL, report TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS waits (
                    task TEXT PRIMARY KEY, since INTEGER NOT NULL, code TEXT NOT NULL,
                    notified INTEGER NOT NULL DEFAULT 0, detail TEXT NOT NULL,
                    owner TEXT NOT NULL, trigger TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS owner_wait (
                    singleton INTEGER PRIMARY KEY CHECK (singleton=1),
                    since INTEGER NOT NULL, notified INTEGER NOT NULL);
                -- The previous installation inserts three positional values.
                -- Keep its clock writable and clear the new detail on rollback.
                CREATE TABLE IF NOT EXISTS owner_failure (
                    singleton INTEGER PRIMARY KEY CHECK (singleton=1), code TEXT, detail TEXT, trigger TEXT);
                CREATE TRIGGER IF NOT EXISTS clear_owner_failure AFTER DELETE ON owner_wait
                    BEGIN DELETE FROM owner_failure WHERE singleton=OLD.singleton; END;
                CREATE TABLE IF NOT EXISTS notices (
                    id INTEGER PRIMARY KEY, task TEXT, since INTEGER, code TEXT, detail TEXT,
                    owner TEXT, trigger TEXT);
                CREATE INDEX IF NOT EXISTS notices_by_wait ON notices(task, since);
                CREATE TABLE IF NOT EXISTS checkpoints (
                    task TEXT NOT NULL, step INTEGER NOT NULL, attempt INTEGER NOT NULL,
                    revision TEXT NOT NULL, PRIMARY KEY(task, step), UNIQUE(task, attempt));
            """)
            fields = {row["name"] for row in db.execute("PRAGMA table_info(runs)")}
            if "project" not in fields:
                db.execute("ALTER TABLE runs ADD COLUMN project TEXT NOT NULL DEFAULT ''")
            if "checkout" not in fields:
                db.execute("ALTER TABLE runs ADD COLUMN checkout TEXT")
            recorded = {row["name"] for row in db.execute("PRAGMA table_info(notices)")}
            for name in ("owner", "trigger"):
                if name not in recorded:
                    db.execute(f"ALTER TABLE notices ADD COLUMN {name} TEXT")
            # Upgrade the first pilot's single wait without restarting its clock.
            columns = {row["name"] for row in db.execute("PRAGMA table_info(waits)")}
            for name, value in (("detail", ""), ("owner", "admission"), ("trigger", "capacity-change")):
                if name not in columns:
                    db.execute(f"ALTER TABLE waits ADD COLUMN {name} TEXT NOT NULL DEFAULT '{value}'")

    @contextmanager
    def _db(self):
        with closing(sqlite3.connect(self.root / "dispatch.sqlite3")) as db:
            db.row_factory = sqlite3.Row
            with db:
                yield db

    def receipt(self, task):
        with self._db() as db:
            row = db.execute("SELECT * FROM runs WHERE task=? AND phase='delivered'", (task,)).fetchone()
            return dict(row) if row else None

    def _register(self, db, task, *, filing=None):
        job = self.jobs[task]
        reserved = db.execute("SELECT binding, digest FROM filings WHERE task=?", (task,)).fetchone()
        if reserved and (reserved["binding"] != job.binding or reserved["digest"] != filing):
            raise ValueError(f"task belongs to an unfinished submission: {task}")
        db.execute("INSERT INTO runs(task,binding,project,token,phase) "
                   "SELECT ?,?,?,?,'ready' WHERE NOT EXISTS (SELECT 1 FROM runs WHERE task=?)",
                   (task, job.binding, getattr(job, "project", ""), uuid4().hex, task))
        row = db.execute("SELECT * FROM runs WHERE task=?", (task,)).fetchone()
        if not row or row["binding"] != job.binding:
            raise ValueError(f"request binding changed for {task}")
        return row

    def check_registration(self, fingerprint):
        """Reject a changed grant before filing any new native request."""
        with self._db() as db:
            phases = {}
            for task, job in self.jobs.items():
                row = db.execute("SELECT binding,phase FROM runs WHERE task=?", (task,)).fetchone()
                if row:
                    if row["binding"] != job.binding:
                        raise ValueError(f"request binding changed for {task}")
                    phases[task] = row["phase"]
                    continue
                reserved = db.execute("SELECT binding,digest FROM filings WHERE task=?", (task,)).fetchone()
                if reserved:
                    if (reserved["binding"], reserved["digest"]) != (job.binding, fingerprint):
                        raise ValueError(f"unfinished submission differs for {task}")
                    phases[task] = "filing"
            return phases

    def begin_intake(self, path, fingerprint):
        """Reserve the entire batch before publishing any native effect."""
        with self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            for task, job in self.jobs.items():
                prior = db.execute("SELECT binding FROM runs WHERE task=?", (task,)).fetchone()
                if prior:
                    if prior["binding"] != job.binding:
                        raise ValueError(f"request binding changed for {task}")
                    continue
                db.execute("INSERT INTO filings(task,binding,path,digest) VALUES(?,?,?,?) "
                           "ON CONFLICT(task) DO UPDATE SET path=excluded.path "
                           "WHERE binding=excluded.binding AND digest=excluded.digest",
                           (task, job.binding, str(path), fingerprint))
                if not db.execute("SELECT changes()").fetchone()[0]:
                    raise ValueError(f"unfinished submission differs for {task}")
                db.execute("INSERT OR IGNORE INTO waits(task,since,code,notified,detail,owner,trigger) "
                           "VALUES(?,?,'filing',0,'native intake pending','intake','filing-retry')",
                           (task, int(time.time())))

    def unfinished(self):
        with self._db() as db:
            return {row["task"]: dict(row) for row in db.execute("SELECT * FROM filings ORDER BY rowid")}

    def register(self):
        """Pin the trusted work set before ordering, even with no capacity.

        Registration conveys no permission to bypass live admission. Repeating
        the same delegation returns the same tokens after controller changes.
        """
        with self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            return {task: self._register(db, task)["token"] for task in self.jobs}

    @property
    def submission_event(self):
        return self.root / "submissions.changed"

    def submit(self, path, digest, *, filed=False):
        """Publish one read-only reference and its grants in a single transaction."""
        if not path.is_absolute() or not re.fullmatch("[0-9a-f]{64}", digest):
            raise ValueError("expected an absolute request file and a digest")
        with self._db() as db:
            db.execute("BEGIN IMMEDIATE")
            for key in self.jobs:
                row = self._register(db, key, filing=digest if filed else None)
                if filed:
                    db.execute("DELETE FROM filings WHERE task=? AND digest=?", (key, digest))
                    db.execute("DELETE FROM waits WHERE task=? AND code='filing'", (key,))
                if row["phase"] not in ("delivered", "blocked"):
                    db.execute("INSERT OR REPLACE INTO submissions(task,path,digest) VALUES(?,?,?)",
                               (key, str(path), digest))
        # The marker is an empty wake hint. A crash after commit is covered
        # by the next timed read and the receiver's startup reconciliation.
        marker = self.root / (".submission-" + uuid4().hex)
        marker.touch(mode=0o600, exist_ok=False)
        try:
            marker.replace(self.submission_event)
        finally:
            marker.unlink(missing_ok=True)

    def refresh_submitted(self, load):
        """Load only explicitly submitted bindings, never commands from the board."""
        with self._db() as db:
            pending = {row["task"]: row for row in db.execute("""
                SELECT task, binding, path, digest FROM submissions JOIN runs USING(task)
                WHERE phase NOT IN ('delivered','blocked') OR (phase='delivered' AND checkout IS NULL)
            """)}
        before = self.additions.copy(), self.missing.copy()
        for task in list(self.additions):
            row = pending.get(task)
            if row is None or self.additions[task] != (row["path"], row["digest"]):
                self.jobs.pop(task)
                self.additions.pop(task)
        files = {}
        self.missing = {}
        for task, row in pending.items():
            if task not in self.jobs:
                files.setdefault((row["path"], row["digest"]), []).append(task)
                self.missing[task] = Path(row["path"])
        for (path, digest), keys in files.items():
            try:
                for task, job in load(Path(path), digest, keys):
                    if task in keys and job.binding == pending[task]["binding"]:
                        self.jobs[task] = job
                        self.additions[task] = (path, digest)
                        del self.missing[task]
            except (OSError, ValueError, TypeError, KeyError):
                continue
        return before != (self.additions, self.missing)

    def require_registered(self, *, include_submitted=False):
        """A restart must present the same grants for all outstanding work."""
        with self._db() as db:
            records = {row["task"]: row for row in db.execute(
                "SELECT task,binding,phase,digest FROM runs LEFT JOIN submissions USING(task)")}
        for task, job in self.jobs.items():
            if task not in records or records[task]["binding"] != job.binding:
                raise ValueError(f"unregistered or changed request: {task}")
        for task, row in records.items():
            if (row["phase"] not in ("delivered", "blocked") and task not in self.jobs
                    and not (include_submitted and row["digest"])):
                raise ValueError(f"missing outstanding request: {task}")

    def status(self, *, after=None):
        """One consistent read of progress without commands or private lease tokens."""
        with self._db() as db:
            db.execute("BEGIN")
            tasks = [dict(row) for row in db.execute("""
                SELECT task, project, phase, attempt, head, checkpoint, detail, checkout,
                       (SELECT COUNT(*) FROM checkpoints c WHERE c.task=r.task) AS completed_steps
                FROM runs r ORDER BY rowid
            """)]
            result = {"tasks": tasks, "waits": self._wait_rows(db)}
            if after is not None:
                result["notices"] = [dict(row) for row in db.execute(
                    "SELECT * FROM notices WHERE id > ? ORDER BY id LIMIT 100", (after,))]
            return result

    def checkpoints(self, task):
        """Return verified safe points in execution order, including while paused."""
        with self._db() as db:
            return [dict(row) for row in db.execute(
                "SELECT * FROM checkpoints WHERE task=? ORDER BY step", (task,))]

    def notices(self):
        """Durable events in receipt order. A consumer can checkpoint the last ID."""
        with self._db() as db:
            return [dict(row) for row in db.execute("SELECT * FROM notices ORDER BY id")]

    def waits(self):
        """Return current ownership and deadlines without changing the queue."""
        with self._db() as db:
            return self._wait_rows(db)

    def _wait_rows(self, db):
        reason = WORK_BUSY
        return [dict(row, deadline=row["since"] + self.wait_seconds) for row in db.execute("""
            SELECT task, since, code, notified, detail, owner, trigger FROM waits
            UNION ALL
            SELECT NULL, since, COALESCE(code, ?), notified, COALESCE(detail, ?), ?, COALESCE(trigger, ?)
            FROM owner_wait LEFT JOIN owner_failure USING(singleton)
            ORDER BY since, task
        """, (reason.code, reason.detail, reason.owner, reason.trigger))]

    def _owner_wait(self, db, now, reason):
        # Eligibility is unknown without a snapshot. Keep the previous task
        # clocks intact and track one wait for the whole board, without
        # treating held requests as eligible or naming a fictitious task.
        row = db.execute("SELECT since, notified, code FROM owner_wait "
                         "LEFT JOIN owner_failure USING(singleton)").fetchone()
        if row is None:
            db.execute("INSERT INTO owner_wait VALUES (1, ?, 0)", (now,))
        # Busy and failed reads have one owner and one continuous clock.
        failed = bool(row and row["code"])
        if reason == WORK_BUSY and failed:
            db.execute("DELETE FROM owner_failure")
        elif reason != WORK_BUSY and not failed:
            db.execute("INSERT INTO owner_failure VALUES (1, ?, ?, ?)",
                       (reason.code, reason.detail, reason.trigger))
        since, notified = (row["since"], row["notified"]) if row else (now, 0)
        due = since + self.wait_seconds
        if not notified and now >= due:
            db.execute("INSERT INTO notices(task,since,code,detail,owner,trigger) VALUES(NULL,?,?,?,?,?)",
                       (since, reason.code, reason.detail, reason.owner, reason.trigger))
            db.execute("UPDATE owner_wait SET notified=1")
            notified = 1
        return Decision("waiting", due=None if notified else due, detail=reason.detail)

    def _waits(self, db, reasons, now):
        # Eligibility, not the current head position, owns each clock.
        # Write only changes. SQLite journals even an empty table-wide DELETE.
        old = {row["task"]: row for row in db.execute("SELECT * FROM waits")}
        # A filing can have started while a long command was running.
        # Its native task may not exist yet. Preserve its original clock.
        for key, wait in old.items():
            if wait["code"] == "filing" and key not in reasons and db.execute(
                    "SELECT 1 FROM filings WHERE task=?", (key,)).fetchone():
                reasons[key] = Denial("filing", wait["detail"], wait["owner"], wait["trigger"], task_only=True)
        for task in old.keys() - reasons.keys():
            db.execute("DELETE FROM waits WHERE task=?", (task,))
        next_due = None
        for task, reason in reasons.items():
            wait = old.get(task)
            since = wait["since"] if wait else now
            # The task in front can change as the lane drains. Keep its
            # current identity for diagnosis without paging again for the
            # same queue turn. Other handoffs still change responsibility.
            queued = reason.code == "order" and reason.trigger == "lane-release"
            same_action = (wait and wait["code"] == reason.code and wait["trigger"] == reason.trigger
                           and (queued or wait["owner"] == reason.owner))
            notified = bool(same_action and wait["notified"])
            due = since + self.wait_seconds
            if not notified and now >= due:
                # Returning from a short installation can expose the same
                # capacity wait again. Keep its live owner current, but page
                # each distinct action only once per continuous wait.
                seen = wait and not same_action and db.execute(
                    "SELECT 1 FROM notices WHERE task=? AND since=? AND code=? AND trigger=? "
                    "AND (owner=? OR ?) LIMIT 1",
                    (task, since, reason.code, reason.trigger, reason.owner, queued)).fetchone()
                if not seen:
                    db.execute("INSERT INTO notices(task,since,code,detail,owner,trigger) VALUES(?,?,?,?,?,?)",
                               (task, since, reason.code, reason.detail, reason.owner, reason.trigger))
                notified = True
            if not notified:
                next_due = due if next_due is None else min(next_due, due)
            if (not same_action or notified != wait["notified"] or wait["owner"] != reason.owner
                    or wait["detail"] != reason.detail):
                db.execute("INSERT OR REPLACE INTO waits(task,since,code,notified,detail,owner,trigger) "
                           "VALUES(?,?,?,?,?,?,?)", (task, since, reason.code, int(notified),
                                                      reason.detail, reason.owner, reason.trigger))
        return next_due

    def advance(self, order, admission, *, foreground=None):
        """Finish one request or yield. An event owner can observe waits during an effect."""
        selected = None
        while True:
            result = self._advance(order, admission, selected, None, foreground)
            if result.state not in ("ready", "candidate", "installing", "installed", "interrupted", "saving", "retrying"):
                return result
            selected = result.task

    def step(self, order, admission, *, now=None):
        """Read policy inside the lease. None admits, Denial defers, errors never admit."""
        return self._advance(order, admission, None, now)

    def _advance(self, order, admission, selected, now, foreground=None):
        with (self.root / "owner.lock").open("a") as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return Decision("busy")
            # Closing the last descriptor releases the lease, including after
            # an abrupt parent exit. Never explicitly unlock it for a live child.
            with self._db() as db, ExitStack() as resources:
                observed = int(time.time()) if now is None else now
                try:
                    result = self._step(db, lease.fileno(), order, admission, selected, observed, foreground, resources)
                except WorkUnavailable as failure:
                    return self._owner_wait(db, observed, failure.reason)
                if result.state == "idle":
                    self._clear_owner_wait(db)
                if result.state in ("delivered", "idle"):
                    # Seal the receipt before releasing any bytes. An idle
                    # successor can finish an interrupted release without
                    # repeating the worker, installation or native closure.
                    db.commit()
                    self._release_checkouts(db, lease.fileno(), admission, result.task)
                return result

    @staticmethod
    def _clear_owner_wait(db):
        if db.execute("SELECT 1 FROM owner_wait").fetchone():
            db.execute("DELETE FROM owner_wait WHERE singleton=1")

    def resume_checks(self, order, admission):
        """Allow an explicit replay to recover older controllers' empty verifier receipts."""
        with self._db() as db:
            rows = [row for row in db.execute(
                "SELECT * FROM runs WHERE phase='blocked' AND head IS NOT NULL "
                "AND detail='unconfirmed command outcome'") if row["task"] in self.jobs]
            if not rows:
                return
            with (self.root / "owner.lock").open("a") as lease:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
                eligible = set(order())
                for row in rows:
                    key = row["task"]
                    job = self.jobs[key]
                    if key not in eligible or job.binding != row["binding"] or admission.restriction(key):
                        continue
                    if db.execute("SELECT 1 FROM runs WHERE project=? AND phase IN ('installed','installing')",
                                  (row["project"],)).fetchone():
                        continue
                    if job.intake and (not self.completion or
                                       not job.intake.current(self.completion.home, key, job.project)):
                        continue
                    if job.evidence and not job.evidence.current():
                        continue
                    try:
                        runner = job.open(self.root, lease.fileno(), row["token"], existing=True)
                        phase = runner.interrupted_verification(row["attempt"], row["head"], row["prior"])
                    except (OSError, RuntimeError):
                        # A lost or edited copy remains blocked. Other
                        # registered projects must still be able to run.
                        continue
                    if phase:
                        db.execute("UPDATE runs SET phase=?,detail='' WHERE task=? AND phase='blocked' "
                                   "AND binding=? AND head=?", (phase, key, row["binding"], row["head"]))

    def reclaim(self, admission):
        """Retry retained final copies only, under the normal ownership lease."""
        self.require_registered()
        with (self.root / "owner.lock").open("a") as lease:
            fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self._db() as db:
                self._release_checkouts(db, lease.fileno(), admission, None, retry=True)
                return {row["task"]: row["checkout"] for row in db.execute(
                    "SELECT task, checkout FROM runs WHERE phase='delivered'") if row["task"] in self.jobs}

    def _release_checkouts(self, db, fd, admission, task, *, retry=False):
        rows = db.execute("SELECT * FROM runs WHERE phase='delivered' AND "
                          "(checkout IS NULL OR (? AND checkout='retained')) "
                          "AND (? IS NULL OR task=?)", (retry, task, task)).fetchall()
        for row in rows:
            key = row["task"]
            job = self.jobs.get(key)
            if job is None or job.binding != row["binding"]:
                continue
            if self.completion is not None:
                if isinstance(admission, Admission) and admission.restriction(key):
                    continue
                if task is None and not self.completion.confirmed(key, row["project"], row["head"]):
                    continue
            try:
                runner = job.open(self.root, fd, row["token"], existing=True)
                runner.release_checkout(row["attempt"], row["head"])
                state = "released"
            except (OSError, RuntimeError):
                # Preserve ambiguous data. This housekeeping result must not
                # invalidate an installation or trigger another worker.
                state = "retained"
            db.execute("UPDATE runs SET checkout=? WHERE task=?", (state, key))
            db.execute("DELETE FROM submissions WHERE task=?", (key,))
            db.commit()

    def _select(self, db, eligible, admission, reasons, pending):
        for row in pending.values():
            task = row["task"]
            if task in eligible and task not in reasons and self.jobs[task].binding == row["binding"]:
                return Decision("selected", task)
        blocked = None
        for task in eligible:
            if task in reasons:
                continue
            job = self.jobs[task]
            row = db.execute("SELECT * FROM runs WHERE task=?", (task,)).fetchone()
            if row and row["binding"] != job.binding:
                blocked = blocked or Decision("blocked", task, detail="request binding changed")
                continue
            if row and row["phase"] == "blocked":
                blocked = blocked or Decision("blocked", task, detail=row["detail"])
            elif not row or row["phase"] != "delivered":
                # Probe capacity only at launch. A second grant to verify or install
                # an existing result can deadlock.
                if not row or row["phase"] == "ready":
                    returned = getattr(job, "returned", None)
                    if returned is not None and any(not os.path.lexists(p.bundle) for p in returned.parts):
                        reasons[task] = RETURN_PENDING
                        continue
                    reason = admission(task)
                    if reason is not None:
                        if not isinstance(reason, Denial):
                            raise ValueError("invalid admission result")
                        reasons[task] = reason
                        if reason.task_only:
                            continue
                        # A full host rules out all new launches, including
                        # retries. A higher priority arrival must not strand
                        # a completed command or its only recoverable draft.
                        # Read outstanding effects once without probing any
                        # other queued task for capacity.
                        active = dict(db.execute(
                            "SELECT task,binding FROM runs WHERE phase IN "
                            "('running','checkpointing','saving','retrying','candidate')"))
                        for key in eligible:
                            if key in active and key not in reasons and active[key] == self.jobs[key].binding:
                                return Decision("selected", key)
                        return Decision("waiting", task, detail=reason.detail)
                return Decision("selected", task)
        if pending and all(reason.code == "installation" for reason in reasons.values()):
            return blocked or Decision("held", next(iter(pending.values()))["task"],
                                       detail="installation awaiting authorization")
        if reasons:
            task = next(iter(reasons))
            return Decision("waiting", task, detail=reasons[task].detail)
        return blocked or Decision("idle")

    def _step(self, db, fd, order, admission, selected, now, foreground, resources):
        # A pending installation reserves its project until the next durable
        # transition. This lease prevents any other step from changing it.
        pending = {row["project"]: row for row in db.execute(
            "SELECT * FROM runs WHERE phase IN ('installing','installed') ORDER BY rowid")}

        # A completed immutable registration cannot become eligible again.
        # Replaying it while someone edits an unrelated task must neither
        # start the native readers nor create an artificial board wait.
        if self.jobs and not self.missing and not self.filings and not pending and selected is None:
            for key, job in self.jobs.items():
                done = db.execute("SELECT binding FROM runs WHERE task=? AND phase='delivered'", (key,)).fetchone()
                if done is None or done["binding"] != job.binding:
                    break
            else:
                return Decision("idle")

        def restrictions(tasks):
            reasons = dict(self.filings)
            rows = None
            for task in tasks:
                if task in self.missing:
                    reasons[task] = INPUT_PENDING
                    continue
                job = self.jobs[task]
                returned = getattr(job, "returned", None)
                prior = pending.get(getattr(job, "project", ""))
                intake = getattr(job, "intake", None)
                if not prior and not isinstance(admission, Admission) and not returned and not intake:
                    continue
                row = db.execute("SELECT phase,binding,token,attempt FROM runs WHERE task=?", (task,)).fetchone()
                if row and row["phase"] in ("blocked", "delivered"):
                    continue
                if intake:
                    if self.completion and rows is None:
                        from fm_dispatch_intake import current_rows
                        rows = current_rows(self.completion.home)
                    if not self.completion or not intake.current(self.completion.home, task, job.project, rows=rows):
                        reasons[task] = SCOPE_CHANGED
                        continue
                if not intake and getattr(job, "evidence", None) and not job.evidence.current():
                    reasons[task] = Denial("brief", "registered requirements changed",
                                           "registrar", "brief-restored", task_only=True)
                    continue
                if prior and prior["task"] != task:
                    reasons[task] = Denial("installation", "earlier installation awaiting authorization",
                                           prior["task"], "installation-release", task_only=True)
                elif row and row["phase"] != "ready" and isinstance(admission, Admission):
                    reason = admission.restriction(task)
                    if reason is not None:
                        reasons[task] = reason
                if (returned and task not in reasons and row and row["phase"] == "running"
                        and any(not os.path.lexists(p.bundle) for p in returned.parts)
                        and job.binding == row["binding"]):
                    try:
                        receiver = job.open(self.root, fd, row["token"], existing=True)
                        if receiver.missing_return(row["attempt"]):
                            reasons[task] = RETURN_PENDING
                    except (OSError, RuntimeError) as exc:
                        reasons[task] = Denial("target", str(exc), "delivery", "target-restored", task_only=True)
            return reasons

        def queued_behind(tasks, owner, reasons):
            for other in tasks:
                if other == owner or other in reasons:
                    continue
                known = db.execute("SELECT phase FROM runs WHERE task=?", (other,)).fetchone()
                if not known or known["phase"] not in ("blocked", "delivered"):
                    reasons[other] = Denial("order", f"waiting behind {owner}", owner, "lane-release")
            return reasons

        slot = None

        def choose(*, launching=None):
            nonlocal slot
            tasks = [key for key in order() if key in self.jobs or key in self.missing]
            self._clear_owner_wait(db)
            reasons = restrictions(tasks)
            # A lost close reply removes the task from the native order. Only
            # a matching receipt can finish it without another installation.
            if launching is None and self.completion is not None:
                for item in pending.values():
                    key = item["task"]
                    if item["phase"] != "installed" or key in reasons:
                        continue
                    if key in self.missing:
                        # The native close can remove a task from the order
                        # before the driver records the acknowledgement.
                        if self.completion.confirmed(key, item["project"], item["head"]):
                            reasons[key] = INPUT_PENDING
                        continue
                    if key not in self.jobs or self.jobs[key].binding != item["binding"]:
                        continue
                    if key not in tasks:
                        if not self.completion.confirmed(key, item["project"], item["head"]):
                            continue
                    else:
                        try:
                            target = self.jobs[key].open(self.root, fd, item["token"])
                            target.check_current(item["head"])
                        except (OSError, RuntimeError) as error:
                            reasons[key] = Denial("target", str(error), "delivery", "target-restored", task_only=True)
                            continue
                        proof = ()
                        evidence = getattr(self.jobs[key], "evidence", None)
                        if evidence:
                            verified = db.execute("SELECT report FROM verification WHERE task=? AND binding=? AND head=?",
                                                  (key, item["binding"], item["head"])).fetchone()
                            if verified is None:
                                reasons[key] = Denial("evidence", "installed verification report missing",
                                                      "delivery", "evidence-restored", task_only=True)
                                continue
                            proof = (evidence, verified["report"])
                        intake = getattr(self.jobs[key], "intake", None)
                        if intake:
                            proof = (*proof, intake) if proof else (None, None, intake)
                        reason = self.completion.publish(key, item["project"], item["head"], *proof)
                        if reason is not None:
                            reasons[key] = reason
                            continue
                    db.execute("UPDATE runs SET phase='delivered' WHERE task=?", (key,))
                    db.execute("DELETE FROM waits WHERE task=?", (key,))
                    return Decision("delivered", key)
            choice = self._select(db, tasks, admission, reasons, pending)
            if choice.state in ("idle", "held"):
                return Decision(choice.state, choice.task, self._waits(db, reasons, now), choice.detail)
            if choice.state not in ("waiting", "selected"):
                return choice
            task = choice.task
            if choice.state == "selected" and launching is not None and launching != task:
                # The replacement still needs its own preparation and final
                # grant. Reordering cannot clear its pending deadline.
                return Decision("reordered", task)
            needs_job = launching == task and not getattr(self.jobs.get(task), "returned", None)
            if choice.state == "selected" and launching is None:
                phase = db.execute("SELECT phase FROM runs WHERE task=?", (task,)).fetchone()
                if not phase or phase["phase"] == "ready":
                    return choice
                needs_job = phase["phase"] in ("candidate", "installing")
            if (needs_job and choice.state == "selected" and isinstance(admission, Admission)
                    and admission.reserve and (selected is None or selected == task)):
                # A job is committed only for the command about to run. A
                # refusal preserves the original clock and does not consume
                # an attempt. Verifiers use CPU but never a second agent.
                slot = resources.enter_context(admission.reserve(task))
                if isinstance(slot, Denial):
                    reasons[task] = slot
                    choice = Decision("waiting", task, detail=slot.detail)
            # A successful capacity probe can itself take long enough for a
            # different task to move ahead or another owner to claim this one.
            # Preserve the original wait clock through this final check.
            if launching == task and choice.state == "selected" and isinstance(admission, Admission):
                reason = admission.confirm(task) if admission.confirm else None
                if reason is None:
                    reason = admission.restriction(task)
                if reason is None and getattr(self.jobs[task], "intake", None):
                    job = self.jobs[task]
                    if not job.intake.current(self.completion.home, task, job.project):
                        reason = SCOPE_CHANGED
                if reason is not None:
                    if not isinstance(reason, Denial):
                        raise ValueError("invalid launch confirmation")
                    reasons[task] = reason
                    choice = Decision("waiting", task, detail=reason.detail)
            due = self._waits(db, queued_behind(tasks, task, reasons), now)
            return Decision(choice.state, task, due, choice.detail)

        choice = choose()
        if choice.state != "selected":
            # A failed installed check can outlive its controller. Even if
            # the machine is full, return to the previous release immediately.
            if isinstance(slot, Denial):
                job = self.jobs[choice.task]
                item = pending.get(getattr(job, "project", ""))
                if item and item["task"] == choice.task and item["phase"] == "installing":
                    try:
                        target = job.open(self.root, fd, item["token"], existing=True)
                        failure = target.rollback_rejected(item["head"], item["prior"])
                    except (OSError, RuntimeError) as error:
                        failure = str(error)
                    if failure:
                        db.execute("UPDATE runs SET phase='blocked', detail=? WHERE task=?", (failure, choice.task))
                        db.execute("DELETE FROM waits WHERE task=?", (choice.task,))
                        return Decision("blocked", choice.task, detail=failure)
            return choice
        task = choice.task
        if selected is not None and task != selected:
            return Decision("reordered", task)
        job = self.jobs[task]
        row = db.execute("SELECT * FROM runs WHERE task=?", (task,)).fetchone()
        if not row:
            row = self._register(db, task)
        db.commit()

        def observe():
            # The same lease covers the whole effect. The observer cannot
            # admit another task, close the current one or take another slot.
            try:
                tasks = [key for key in order() if key in self.jobs or key in self.missing]
            except WorkUnavailable as failure:
                due = self._owner_wait(db, int(time.time()), failure.reason).due
            else:
                self._clear_owner_wait(db)
                reasons = queued_behind(tasks, task, restrictions([key for key in tasks if key != task]))
                due = self._waits(db, reasons, int(time.time()))
            db.commit()
            return due

        def effect(call):
            if slot is not None:
                runner.slot = slot
            if foreground is None:
                return call()
            return foreground(call, observe, choice.due)

        def record(phase, **values):
            columns = ", ".join(["phase=?"] + [name + "=?" for name in values])
            db.execute("UPDATE runs SET " + columns + " WHERE task=?", (phase, *values.values(), task))
            db.commit()
            return Decision(phase, task, detail=values.get("detail", ""))

        try:
            runner = job.open(self.root, fd, row["token"])
            attempt = row["attempt"]
            steps = getattr(job, "steps", ())
            step = db.execute("SELECT COUNT(*) FROM checkpoints WHERE task=?", (task,)).fetchone()[0]

            def finish_step():
                # Keep the lease until Git has verified the index, tracked and
                # untracked edits. Publish progress and the resume phase in
                # one transaction. Recovery can reuse the archived revision.
                revision = runner.preserve(attempt)
                if not runner.at_base(attempt):
                    return record("blocked", checkpoint=revision, detail="intermediate step committed")
                db.execute("INSERT INTO checkpoints(task, step, attempt, revision) VALUES(?,?,?,?)",
                           (task, step + 1, attempt, revision))
                return record("ready", checkpoint=revision, detail="")

            def settle_worker(outcome):
                if isinstance(outcome, WorkerFailure):
                    return record("retrying" if outcome.retry else "saving", detail=outcome.detail)
                if not outcome:
                    return Decision("interrupted", task)
                if step < len(steps):
                    record("checkpointing")
                    return finish_step()
                try:
                    head = runner.result(attempt)
                except (OSError, RuntimeError) as exc:
                    return record("saving", detail=str(exc))
                if not head:
                    return record("saving", detail="worker returned without a clean committed result")
                return record("candidate", head=head)

            if row["phase"] == "checkpointing":
                return finish_step()
            if row["phase"] in ("running", "saving", "retrying"):
                # A supervisor can report a timeout or failure after the
                # controller died, even if the worker already made a commit.
                if row["phase"] == "running":
                    # Resume the same import after a partial transfer. Verified
                    # objects belong to this grant, never to a new attempt.
                    if getattr(job, "returned", None) and runner.at_base(attempt):
                        return settle_worker(effect(lambda: runner.resume_return(attempt)))
                    outcome = runner.worker_outcome(attempt)
                    if outcome is not None:
                        return settle_worker(outcome)
                # Legacy launches and reviewed Git imports have no command
                # receipt. Reconcile their exact worktree as before.
                if row["phase"] == "running" and step == len(steps):
                    try:
                        head = runner.result(attempt)
                    except (OSError, RuntimeError) as exc:
                        return record("saving", detail=str(exc))
                    if head:
                        return record("candidate", head=head)
                checkpoint = runner.preserve(attempt)
                if row["phase"] == "saving":
                    return record("blocked", checkpoint=checkpoint, detail=row["detail"])
                if not runner.at_base(attempt):
                    return record("blocked", checkpoint=checkpoint, detail=row["detail"] or "intermediate step committed")
                # A safe point advances the workspace number without using
                # any of the request's bounded failure retries.
                if attempt - step >= job.attempts:
                    return record("blocked", checkpoint=checkpoint, detail="attempt budget exhausted")
                return record("ready", checkpoint=checkpoint, detail="")
            if row["phase"] == "ready":
                attempt += 1
                runner.prepare(attempt, row["checkpoint"])
                # A provisional grant lets us prepare, but cannot clear a
                # wait clock. Another worker can claim the task mid-clone.
                choice = choose(launching=task)
                if choice.state != "selected":
                    return choice
                record("running", attempt=attempt)
                outcome = effect(lambda: runner.start(attempt, step) if steps else runner.start(attempt))
                return settle_worker(outcome)
            if row["phase"] == "candidate":
                prior = effect(lambda: runner.verify(attempt, row["head"]))
                return record("installing", prior=prior)
            if row["phase"] == "installing":
                effect(lambda: runner.install(row["head"], row["prior"]))
                if getattr(job, "evidence", None):
                    # Seal verified evidence in the same transaction as
                    # installed state, before attempting the native close.
                    db.execute("INSERT INTO verification(task,binding,head,report) VALUES(?,?,?,?)",
                               (task, row["binding"], row["head"], runner.report))
                return record("installed" if self.completion is not None else "delivered")
            raise ValueError("unrecognized dispatch phase")
        except CommandInterrupted:
            return Decision("interrupted", task)
        except (OSError, RuntimeError) as exc:
            return record("blocked", detail=str(exc))
