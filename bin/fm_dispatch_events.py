"""Foreground event source for a private local Dispatch lane.

The host supplies trusted, spawn-compatible callbacks. Inputs are *hints*;
the order and admission callbacks read current authority on every decision.
The dispatch process is the only actor. Its caller waits for exit and can
replace it after a crash, without running a second polling or model loop.
A stop file drains the current foreground effect and prevents new ones.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import fcntl
import json
import multiprocessing
import os
from pathlib import Path
import selectors
import signal
import subprocess
import time

from fm_dispatch import (Admission, Decision, Denial, SCOPE_CHANGED, WORK_BUSY, WORK_UNAVAILABLE, WorkUnavailable,
                         capture_selection, dispatch_pauses, home_environment, unpaused)
from fm_watchd_fs import DirSpec, ScanAdapter, open_adapter


class Changes:
    """Wait on exact input names, a decision deadline or a bounded rescan."""

    def __init__(self, paths):
        self.host = multiprocessing.parent_process()
        self.selector = selectors.DefaultSelector()
        self.finished, self.signal = os.pipe()
        self.selector.register(self.finished, selectors.EVENT_READ)
        if self.host:
            self.selector.register(self.host.sentinel, selectors.EVENT_READ)
        self.adapter = None
        self.watch(paths)

    def watch(self, paths):
        """Replace the literal subscriptions, keeping the process and effect pipes."""
        parents = {}
        for path in paths:
            path = Path(path).absolute()
            parents.setdefault(path.parent, set()).add(path.name)
        self.specs = [DirSpec(parent, names.__contains__, hot=names.__contains__,
                              literals=sorted(names), poll_literals=True) for parent, names in parents.items()]
        if self.adapter is not None:
            fd = self.adapter.fileno()
            if fd is not None:
                self.selector.unregister(fd)
            self.adapter.close()
        self.adapter, _ = open_adapter(self.specs)
        fd = self.adapter.fileno()
        if fd is not None:
            self.selector.register(fd, selectors.EVENT_READ)

    def close(self):
        self.selector.close()
        self.adapter.close()
        os.close(self.finished)
        os.close(self.signal)

    def wait(self, delay):
        until = time.monotonic() + max(0, delay)
        while True:
            timeout = until - time.monotonic()
            if timeout <= 0:
                return
            scan = self.adapter.timeout()
            if scan is not None:
                timeout = min(timeout, scan)
            ready = self.selector.select(timeout)
            if self.host and any(key.fd == self.host.sentinel for key, _ in ready):
                return
            if any(key.fd == self.finished for key, _ in ready):
                os.read(self.finished, 1)
                return True
            events = self.adapter.read()
            if events:
                if any(kind == "overflow" for _, _, kind in events):
                    # Keep watching after a dropped event or exhausted watches.
                    fd = self.adapter.fileno()
                    if fd is not None:
                        self.selector.unregister(fd)
                    self.adapter.close()
                    self.adapter = ScanAdapter(self.specs)
                return


class HomeControls:
    """Native policy for an isolated home already delegated to this lane.

    The trusted host binds each job to its repository and immutable base.
    A backlog entry, on its own, never creates executable work.
    """

    def __init__(self, home):
        self.home = Path(home).resolve(strict=True)
        self.revision = None
        self.admission = Admission(self._authority, self._capacity, self._confirm, self._reserve)

    def _reserve(self, task):
        from fm_dispatch_command import reserve
        return reserve(self.home, task)

    def inputs(self, tasks):
        for name in ("data/backlog.md", "data/work-structure.json", "data/projects.md",
                     "state/.pause-general", "state/.autodispatch-paused", "state/.lock",
                     "config/usage-profile", "config/lane-capacity"):
            yield self.home / name
        for task in tasks:
            yield self.home / "data" / task / "brief.md"
            yield self.home / "data" / task / "acceptance.json"
            yield self.home / "data" / task / "presentation.json"
            yield self.home / "state" / (task + ".meta")
            yield self.home / "state" / (task + ".parked")

    def order(self):
        self.revision = None
        if os.path.lexists(self.home / "state/.lock"):
            return []
        try:
            tasks, self.revision = capture_selection(self.home)
        except WorkUnavailable:
            raise
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            # A failed read is neither a new grant nor an empty queue.
            raise WorkUnavailable() from error
        return tasks

    def explain(self, tasks):
        """An on-demand board view. Never use a report as a launch decision."""
        try:
            return self._explain(tasks)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
            return {task: {"state": WORK_UNAVAILABLE.code, "reason": WORK_UNAVAILABLE.detail} for task in tasks}

    def _explain(self, tasks):
        if not tasks:
            return {}
        if os.path.lexists(self.home / "state/.lock"):
            return {task: {"state": "reserved", "reason": "primary owner record"} for task in tasks}
        result = subprocess.check_output(
            ["bash", Path(__file__).with_name("fm-tasks-axi.sh"), "work", "snapshot"],
            env=home_environment(self.home), text=True, timeout=60)
        snapshot = json.loads(result)
        if not isinstance(snapshot, dict):
            raise ValueError("invalid work snapshot")
        if snapshot.get("state") == "rejected" and snapshot.get("code") == "busy":
            return {task: {"state": WORK_BUSY.code, "reason": WORK_BUSY.detail} for task in tasks}
        if not isinstance(snapshot.get("tasks"), list) or not all(isinstance(row, dict) for row in snapshot["tasks"]):
            raise ValueError("invalid work snapshot task")
        rows = {row["key"]: row for row in snapshot["tasks"]}
        pauses = dispatch_pauses(self.home, tasks)
        view = {}
        for task in tasks:
            row = rows.get("task:" + task, {"state": "absent"})
            facts = {name: row.get(name) for name in ("state", "reason", "blocked_by", "pause")}
            facts["dispatch_pause"] = pauses.get(task)
            view[task] = facts
        return view

    def _confirm(self, task, fd=None):
        """Recheck the saved selection with the native owner after admission."""
        if not self.revision:
            return Denial("selection", "missing order revision", "work", "order-refresh")
        script = Path(__file__).with_name("fm-tasks-axi.sh")
        env = home_environment(self.home)
        if fd is not None:
            env["FM_WORK_OWNER_FD"] = str(fd)
        try:
            result = subprocess.run(
                ["bash", script, "work", "dispatch-check", "--task", task, "--order-revision", self.revision],
                env=env, pass_fds=() if fd is None else (fd,), timeout=60, capture_output=True, text=True)
            verdict = json.loads(result.stdout)
            if result.returncode or not isinstance(verdict, dict) or verdict.get("allowed") is not True:
                return Denial("selection", "refresh the native dispatch decision", "work", "order-refresh")
            if not unpaused(self.home, [task]):
                return Denial("pause", "pause changed during admission", "work", "pause-change")
        except (OSError, subprocess.SubprocessError, ValueError):
            return Denial("selection", "native dispatch check unavailable", "work", "order-refresh")
        return None

    @staticmethod
    def _note(project, head):
        return f"Installed and verified commit {head} in the isolated {project} deployment."

    def confirmed(self, task, project, head):
        from fm_delivery import retained_history
        records = retained_history(self.home, include_non_deliveries=True, dispatch_rows=True)["records"]
        return any(row["id"] == task and row.get("kind") == "ship" and row.get("state") == "done"
                   and self._note(project, head) in row.get("body", "").splitlines()
                   for row in records)

    def publish(self, task, project, head, evidence=None, report=None, intake=None):
        """Serialize eligibility and close through the same native work lock."""
        from fm_work_lock import acquire
        try:
            fd = acquire(self.home / "data")
        except BlockingIOError:
            return Denial("busy", "work owner is busy", "work", "owner-release", task_only=True)
        try:
            refusal = self._confirm(task, fd) or self._authority(task)
            if refusal:
                return refusal
            if intake and not intake.current(self.home, task, project):
                return SCOPE_CHANGED
            if evidence:
                try:
                    evidence.file(self.home, task, head, report)
                except (OSError, ValueError) as error:
                    return Denial("evidence", str(error), "reviewer", "acceptance-change", task_only=True)
            env = dict(home_environment(self.home), FM_WORK_OWNER_FD=str(fd))
            try:
                subprocess.run(["bash", Path(__file__).with_name("fm-tasks-axi.sh"),
                                "done", task, "--note", self._note(project, head)],
                               env=env, pass_fds=(fd,), timeout=90, capture_output=True)
            except (OSError, subprocess.SubprocessError):
                # The native owner may have closed the task before the reply was lost.
                pass
            # Even a zero exit is insufficient without the retained row.
            if not self.confirmed(task, project, head):
                return Denial("completion", "native close not confirmed", "work", "completion-check", task_only=True)
        finally:
            os.close(fd)
        return None

    def _authority(self, task):
        if os.path.lexists(self.home / "state/.lock"):
            return Denial("owner", "primary home is reserved", "primary", "owner-release", task_only=True)
        if any(os.path.lexists(self.home / "state" / (task + ext)) for ext in (".meta", ".parked")):
            return Denial("claimed", "existing worker owns this task", task, "worker-release", task_only=True)
        brief = self.home / "data" / task / "brief.md"
        if not brief.is_file():
            return Denial("brief", "waiting for a task brief", "primary", "brief-written", task_only=True)
        return None

    def _capacity(self, task):
        # The aggregate document denies *all* work during a general pause.
        # Ask the owner of admission about the exact exempt task instead.
        brief = self.home / "data" / task / "brief.md"
        script = Path(__file__).with_name("fm-capacity.sh")
        unavailable = Denial("unknown", "capacity unavailable", "admission", "probe-recovery")
        try:
            result = subprocess.run(["bash", script, "--admit", "--task-brief", brief],
                                    env=home_environment(self.home), timeout=90, capture_output=True, text=True)
        except (OSError, subprocess.SubprocessError, UnicodeError):
            return unavailable
        if result.returncode == 0:
            return None
        if result.returncode != 75:
            return unavailable
        reason = result.stderr.strip().partition("does not admit another lane: ")[2]
        reason = reason or "capacity deferred"
        return Denial(reason.partition(":")[0], reason[:300])


def _run(engine, order, admission, inputs, stop, notify, retry_limit, load_submitted):
    def paths():
        yield from inputs
        yield stop
        if load_submitted:
            yield engine.submission_event
            yield from engine.missing.values()
            yield from engine.completion.inputs((*engine.additions, *engine.missing))
        for job in engine.jobs.values():
            if getattr(job, "returned", None):
                for part in job.returned.parts:
                    yield part.bundle

    with (engine.root / "events.lock").open("a") as owner:
        fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with closing(Changes(paths())) as changes, ThreadPoolExecutor(max_workers=1) as effects:
            def stopped():
                return stop.exists() or not changes.host.is_alive()

            revision = None

            def refresh(*, reconcile=False):
                nonlocal revision
                if not load_submitted:
                    return
                try:
                    info = engine.submission_event.lstat()
                    marker = info.st_ino, info.st_mtime_ns, info.st_ctime_ns
                except FileNotFoundError:
                    marker = None
                if not reconcile and not engine.missing and revision == marker:
                    return
                revision = marker
                if reconcile:
                    from fm_dispatch_intake import recover
                    recover(engine.completion.home, engine, load_submitted)
                if engine.refresh_submitted(load_submitted):
                    changes.watch(paths())

            def current_order():
                if stopped():
                    return ()
                # Also recheck after checkout preparation and during a busy
                # command. A new priority participates in the next decision.
                refresh()
                return order() if engine.jobs or engine.missing else ()

            def foreground(call, observe, due):
                # Only the blocking command changes threads. Order, database
                # writes and admission remain on this event loop. The pipe
                # wakes it immediately on completion, even without file I/O.
                pending = effects.submit(call)
                pending.add_done_callback(lambda _: os.write(changes.signal, b"x"))
                try:
                    while not stopped():
                        delay = retry_limit if due is None else min(retry_limit, max(0, due - time.time()))
                        if changes.wait(delay) or stopped():
                            break
                        if not pending.done():
                            try:
                                due = observe()
                            except (OSError, json.JSONDecodeError, subprocess.SubprocessError):
                                # A failed observation cannot discard an
                                # existing wait or grant a new launch.
                                due = time.time() + min(5, retry_limit)
                        else:
                            due = None
                except BaseException:
                    # Do not release custody during an interrupted check.
                    pending.result()
                    raise
                return pending.result()

            previous = None
            delay = 0
            while not stopped():
                try:
                    # All the initial work can already be closed. Discover
                    # submissions before the no-work shortcut in that case.
                    refresh(reconcile=True)
                    result = engine.advance(current_order, admission, foreground=foreground)
                except subprocess.SubprocessError:
                    # A transient native policy failure grants no permission.
                    result = Decision("waiting", detail="policy read failed")
                if result != previous and notify is not None:
                    notify(result)
                changed = previous != result
                previous = result
                if stopped():
                    return
                if result.state in ("delivered", "reordered"):
                    # Pick the next eligible task even if its input was already
                    # present before the prior worker started.
                    delay = 0
                    continue
                if result.state == "blocked" and changed:
                    # One rescan allows independent work past a terminal failure.
                    delay = 0
                    continue
                if result.state == "busy":
                    # A surviving process still owns the effect descriptor.
                    delay = min(2, delay * 2 if delay else 0.1)
                elif result.state == "waiting":
                    delay = min(retry_limit, 1 if changed else max(1, delay * 2))
                else:
                    delay = retry_limit
                timeout = delay
                if result.due is not None:
                    timeout = min(timeout, max(0, result.due - time.time()))
                changes.wait(timeout)


def serve(engine, order, admission, inputs, stop, *, notify=None, restarts=2,
          retry_limit=60, load_submitted=None):
    """Run until stopped. Events are hints. Only a pinned submission adds work.

    Call from the main entry point. A restart only follows unexpected signal
    loss. Ordinary failures and deliberate stops propagate to the caller.
    """
    if not 0 < retry_limit <= 900 or restarts < 0:
        raise ValueError("invalid retry bounds")
    stop = Path(stop)
    args = (engine, order, admission, tuple(inputs), stop, notify, retry_limit, load_submitted)
    context = multiprocessing.get_context("spawn")
    for attempt in range(restarts + 1):
        if stop.exists():
            return
        with closing(context.Process(target=_run, args=args)) as process:
            process.start()
            try:
                process.join()
            except BaseException:
                process.terminate()
                process.join()
                raise
            code = process.exitcode
        if code == 0:
            return
        if code != -signal.SIGKILL or attempt == restarts:
            raise RuntimeError(f"dispatch exited {code} after {attempt} restarts")
