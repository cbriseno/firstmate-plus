"""Local, opt-in Git adapter for fm_dispatch. Python 3.9+, Git and POSIX only.

Use trusted foreground argv in a disposable lane, never a live Firstmate home.
The worker commits in a detached checkout. The check must be repeatable and
read-only. The lane installs only into its private clone and current symlink.
No commands come from a backlog, user prompt or saved worker output.
An ordinary nonzero worker exit stops the job after capturing the workspace.
A trusted caller may bind one temporary exit status to a bounded retry. A
reported failure after a commit always needs review before another launch.
Optional workspace-only steps end at explicit safe points before the final
worker command. Each leaves its edits uncommitted for the next checkout.
Completed tasks may instead supply reviewed Git bundles. The host pins each
head, parent and changed path before import and owns the integration identity.
"""
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
from typing import Optional, Tuple, Union

from fm_dispatch import CommandInterrupted, WorkerFailure, pool_environment
from fm_dispatch_command import execute
from fm_dispatch_evidence import Evidence
from fm_dispatch_intake import Intake


CUSTODY = Path(__file__).resolve().with_name("fm-worktree-custody.py")


@dataclass(frozen=True)
class ReturnedCommit:
    """A trusted, already reviewed result. The sender supplies no executable."""
    bundle: Path
    head: str
    paths: Tuple[str, ...]

    def __post_init__(self):
        if not self.bundle.is_absolute() or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", self.head):
            raise ValueError("pin an absolute bundle and a full return commit")
        if not isinstance(self.paths, tuple) or not self.paths or len(set(self.paths)) != len(self.paths):
            raise ValueError("pin the changed files")
        for path in self.paths:
            if (not isinstance(path, str) or not path or "\0" in path or path.startswith("/")
                    or any(p in ("", ".", "..") for p in path.split("/"))):
                raise ValueError("expected a repository-relative file")

    @property
    def parts(self):
        return (self,)

    @property
    def grant(self):
        return {"return": self.head, "paths": sorted(self.paths)}


@dataclass(frozen=True)
class CombinedReturn:
    """Sibling changes authorized together in the order of their Git parents."""
    parts: Tuple[ReturnedCommit, ...]
    name: str
    email: str

    def __post_init__(self):
        from fm_return import validate
        if not isinstance(self.parts, tuple) or not all(isinstance(p, ReturnedCommit) for p in self.parts):
            raise ValueError("expected reviewed contributions")
        if len({p.bundle for p in self.parts}) != len(self.parts):
            raise ValueError("choose one bundle per contribution")
        validate(self.parts, self.name, self.email)

    @property
    def grant(self):
        return {"parts": [part.grant for part in self.parts], "name": self.name, "email": self.email}


@dataclass(frozen=True)
class LocalRun:
    source: Path
    base: str
    worker: Tuple[str, ...]
    check: Tuple[str, ...]
    attempts: int = 2
    timeout: int = 120
    project: str = ""
    retry_exit: Optional[int] = None
    steps: Tuple[Tuple[str, ...], ...] = ()
    returned: Optional[Union[ReturnedCommit, CombinedReturn]] = None
    evidence: Optional[Evidence] = None
    intake: Optional[Intake] = None

    def __post_init__(self):
        if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", self.base):
            raise ValueError("pin the full base commit")
        if self.returned is not None:
            if self.worker or self.steps or self.retry_exit is not None:
                raise ValueError("a returned commit cannot launch a worker")
        elif not self.worker:
            raise ValueError("missing worker")
        if not self.check or self.attempts < 1 or self.timeout < 1:
            raise ValueError("worker, check and positive bounds required")
        if not isinstance(self.steps, tuple) or any(
                not isinstance(argv, tuple) or not argv or not argv[0]
                or not all(isinstance(arg, str) for arg in argv) for argv in self.steps):
            raise ValueError("each safe point requires an immutable command")
        if self.retry_exit is not None and (type(self.retry_exit) is not int or not 1 <= self.retry_exit <= 255):
            raise ValueError("choose a nonzero worker exit status")
        # One spelling on both case-sensitive and case-insensitive volumes.
        if self.project != "" and not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,95}", self.project):
            raise ValueError("invalid project identifier")

    @property
    def binding(self):
        fields = [str(self.source.resolve()), self.base, self.worker, self.check, self.attempts, self.timeout]
        if self.project:
            fields.append(self.project)
        if self.retry_exit is not None:
            fields.append({"retry_exit": self.retry_exit})
        if self.steps:
            fields.append({"steps": self.steps})
        if self.returned is not None:
            fields.append(self.returned.grant)
        if self.evidence is not None:
            fields.append({"evidence": self.evidence.grant})
        if self.intake is not None:
            fields.append({"intake": self.intake.grant})
        return hashlib.sha256(json.dumps(fields).encode()).hexdigest()

    def open(self, root, fd, token, *, existing=False):
        # Keep the original single-project directory and binding intact.
        if self.project:
            root = root / ("project-" + self.project)
            if root.is_symlink():
                raise RuntimeError("project directory is an alias")
            if not existing:
                root.mkdir(mode=0o700, exist_ok=True)
        if existing and not (root / "repository").is_dir():
            raise RuntimeError("missing delivery repository")
        return _Runner(self, root, fd, token)


class _Runner:
    def __init__(self, job, root, fd, token):
        self.job, self.root, self.fd, self.token = job, root, fd, token
        self.approved = None
        self.slot = None
        self.report = None
        self.repo = root / "repository"
        self.current = root / "current"
        self.env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL", "TMPDIR") if k in os.environ}
        self.env.update(HOME=str(root), GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                        GIT_TERMINAL_PROMPT="0", FM_LIVE="0", PYTHONDONTWRITEBYTECODE="1")
        source = str(job.source.resolve(strict=True))
        if not self.repo.exists():
            self._git(root, "clone", "-q", "--no-local", "--no-checkout", "--", source, str(self.repo))
        if self._git(self.repo, "config", "remote.origin.url") != source:
            raise RuntimeError("lane belongs to another project")

    def _capture(self, path, command, *, env=None):
        # Short Git and custody operations have no delegated side effects.
        # Avoid starting a separate Python process for every metadata read.
        try:
            output = execute(command, self.fd, self.job.timeout, cwd=path,
                             env=self.env if env is None else {**self.env, **env}, stdout=subprocess.PIPE)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
            raise RuntimeError(f"{Path(command[0]).name} failed: {getattr(exc, 'returncode', 'timeout')}") from exc
        return os.fsdecode(output).rstrip("\n")

    def _git(self, path, *args, env=None):
        return self._capture(path, ("git", "-c", "core.hooksPath=/dev/null", *args), env=env)

    def _custody(self, action, path, ref):
        return self._capture(self.root, (sys.executable, "-B", str(CUSTODY), action, str(path), ref))

    def _receipt(self, operation):
        identity = hashlib.sha256(f"{self.token}:{self.job.binding}:{operation}".encode()).hexdigest()
        return self.root / ("command-" + identity)

    def _outcome(self, operation):
        path = self._receipt(operation)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return None
        except OSError:
            return WorkerFailure("unreadable command receipt")
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
                return WorkerFailure("unexpected command receipt")
            data = os.read(fd, 128)
        finally:
            os.close(fd)
        # An incomplete record is never a success. In particular, a worker
        # with an unknown outcome cannot receive another launch.
        identity = path.name[len("command-"):].encode()
        match = re.fullmatch(identity + rb" (timeout|unavailable|0|-?[1-9][0-9]{0,2})\n", data)
        if not match:
            return WorkerFailure("unconfirmed command outcome")
        result = match[1]
        label = "worker" if operation.startswith("worker:") else "verification"
        if result == b"timeout":
            return WorkerFailure(label + " timed out")
        if result == b"unavailable":
            return WorkerFailure(label + " could not start")
        status = int(result)
        if status == 0:
            return True
        return WorkerFailure(f"{label} exited with status {status}",
                             retry=status < 0 or status == self.job.retry_exit)

    def _bounded(self, path, command, operation, *, extra_env=None):
        # The direct parent of a trusted command owns its timeout and the
        # result descriptor even if the dispatcher disappears. The lane
        # remains held until the result is written and the parent exits.
        receipt = self._receipt(operation)
        request = {"id": receipt.name[len("command-"):], "argv": command, "timeout": self.job.timeout}
        helper = Path(__file__).resolve().with_name("fm_dispatch_command.py")
        inherited = (self.fd,)
        env = self.env
        if self.slot:
            request["slot"] = self.slot.description
            inherited += (self.slot.lock.handle.fileno(),)
            env = {**env, **pool_environment()}
        if extra_env:
            env = {**env, **extra_env}
        fd = os.open(receipt, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            # subprocess.run would kill the deadline owner on KeyboardInterrupt.
            # Let it finish the command and its receipt after the caller exits.
            process = subprocess.Popen([sys.executable, "-I", "-B", helper, str(self.fd), str(fd)],
                                       cwd=path, env=env, stdin=subprocess.PIPE,
                                       stdout=2, start_new_session=True, pass_fds=(*inherited, fd))
            if self.slot:
                self.slot.transferred = True
            try:
                process.communicate(json.dumps(request).encode())
            finally:
                process.stdin.close()
        finally:
            os.close(fd)
        if process.returncode:
            # Its child may still own the lease. Reenter only after release.
            raise CommandInterrupted()
        return self._outcome(operation) or WorkerFailure("missing command receipt")

    def worker_outcome(self, attempt):
        if self.job.returned is not None:
            return None
        return self._outcome(f"worker:{attempt}")

    def _check_key(self, operation):
        # Only repeatable read-only checks can outlive an empty receipt.
        # Preserve it as evidence and give the retry its own exclusive key.
        if not operation.startswith(("installed:", "candidate:")):
            raise ValueError("expected a verification operation")
        try:
            info = self._receipt(operation).lstat()
        except FileNotFoundError:
            return operation
        if (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
                and info.st_nlink == 1 and info.st_size == 0):
            return "recheck-" + operation
        return operation

    def interrupted_verification(self, attempt, head, prior):
        """Recognize only a prior driver's rolled-back, unconfirmed check."""
        current = self._target()
        if current not in (None, "release-" + self.job.base):
            return None
        for action, phase in (("installed", "installing"), ("candidate", "candidate")):
            original = action + ":" + head
            retry = self._check_key(original)
            if original == retry or os.path.lexists(self._receipt(retry)):
                continue
            if phase == "installing":
                if current != prior or self._outcome(self._check_key("candidate:" + head)) is not True:
                    return None
            elif os.path.lexists(self._receipt("installed:" + head)):
                return None
            self._linked(self._work(attempt))
            self._custody("verify-clean-copy", self._work(attempt), head)
            if current:
                self._linked(self.root / current)
                self._clean(self.root / current, self.job.base)
            return phase
        return None

    def _check(self, path, operation):
        key = self._check_key(operation)
        if key != operation:
            head = operation.split(":", 1)[1]
            checkout = self.root / ("release-" + head) if path == self.current else path
            self._linked(checkout)
            self._custody("verify-clean-copy", checkout, head)
        operation = key
        previous = self._outcome(operation)
        if isinstance(previous, WorkerFailure):
            raise RuntimeError(previous.detail)
        if previous:
            if key.startswith("recheck-"):
                raise RuntimeError("verification retry needs review after reply loss")
            # A read-only check must still pass in the recovered installation.
            self._receipt(operation).unlink()
        if self.job.evidence:
            try:
                result, self.report = self.job.evidence.run(path, self.job.check, operation, self._bounded)
            except ValueError as exc:
                raise RuntimeError(str(exc)) from exc
        else:
            result = self._bounded(path, self.job.check, operation)
        if isinstance(result, WorkerFailure):
            raise RuntimeError(result.detail)

    def _work(self, attempt):
        return self.root / f"work-{self.token}-{attempt}"

    def _linked(self, path):
        """Require a private linked checkout with a matching Git back pointer."""
        if self.repo.is_symlink() or path.is_symlink() or not path.is_dir():
            raise RuntimeError("unexpected checkout alias")
        marker = path / ".git"
        if marker.is_symlink() or not marker.is_file():
            raise RuntimeError("missing linked checkout marker")
        admin = Path(self._git(path, "rev-parse", "--absolute-git-dir")).resolve()
        if admin.parent != self.repo / ".git/worktrees" or os.path.lexists(admin / "locked"):
            raise RuntimeError("locked or foreign checkout")
        pointer = admin / "gitdir"
        if (pointer.is_symlink() or not pointer.is_file()
                or (admin / os.fsdecode(pointer.read_bytes().rstrip(b"\n"))).resolve() != marker):
            raise RuntimeError("checkout registration moved")
        if Path(self._git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve() != self.repo / ".git":
            raise RuntimeError("unexpected checkout repository")

    def _checkout(self, path, head):
        if path.is_symlink():
            raise RuntimeError("unexpected checkout alias")
        if path.exists():
            self._linked(path)
        else:
            self._git(self.repo, "worktree", "add", "-q", "--detach", str(path), head)
        self._clean(path, head)

    def _clean(self, path, head):
        if self._git(path, "rev-parse", "HEAD") != head or self._git(
                path, "status", "--porcelain", env={"GIT_OPTIONAL_LOCKS": "0"}):
            raise RuntimeError("checkout differs from the pinned revision")

    def prepare(self, attempt, checkpoint):
        path = self._work(attempt)
        if not checkpoint:
            self._checkout(path, self.job.base)
            return
        # SQLite identifies the exact snapshot. The grant's private Git
        # reference must still keep it reachable, on the approved base.
        ref = f"refs/firstmate/archive/{self.token}/{attempt - 1}"
        if self._git(self.repo, "rev-list", "--parents", "-n", "1", ref) != checkpoint + " " + self.job.base:
            raise RuntimeError("saved checkpoint differs from the registered attempt")
        previous = self._work(attempt - 1)
        if os.path.lexists(previous):
            self._linked(previous)
            self._custody("verify", previous, checkpoint)
            if not os.path.lexists(path):
                # Keep one checkout across steps. Git moves the matching
                # index, staged and untracked files without resetting them.
                self._git(self.repo, "worktree", "move", str(previous), str(path))
                self._linked(path)
                self._custody("verify", path, checkpoint)
                return
        if os.path.lexists(path):
            self._linked(path)
            # A previous controller may have completed the move or restore
            # before final admission. Never replace subsequent local changes.
            try:
                self._custody("verify", path, checkpoint)
                return
            except RuntimeError:
                self._custody("verify-clean-copy", path, self.job.base)
        else:
            # The old slot was already returned. Restore from its durable
            # reference into a fresh checkout, independent of that path.
            self._checkout(path, self.job.base)
            self._linked(path)
        self._custody("restore", path, checkpoint)

    def start(self, attempt, step=0):
        if self.job.returned is not None:
            return self._receive(attempt)
        command = self.job.steps[step] if step < len(self.job.steps) else self.job.worker
        try:
            return self._bounded(self._work(attempt), command, f"worker:{attempt}")
        except OSError:
            return WorkerFailure("worker could not start")

    def _approved_head(self):
        expected = self.job.returned
        if isinstance(expected, CombinedReturn):
            from fm_return import combine
            def git(*args, **kwargs):
                return self._git(self.repo, *args, **kwargs)
            return combine(git, self.job.base, expected.parts, expected.name, expected.email)
        head = expected.head
        if self._git(self.repo, "rev-list", "--parents", "-n", "1", head) != (
                head + " " + self.job.base):
            raise RuntimeError("returned commit or parent differs from the grant")
        paths = self._git(self.repo, "diff", "--no-renames", "--name-only", "-z", self.job.base, head, "--")
        if set(paths.split("\0")[:-1]) != set(expected.paths):
            raise RuntimeError("returned paths differ from the grant")
        return head

    def _received(self):
        # Per-grant pins keep already transferred objects reachable through
        # a disconnect, even when the original sender is no longer available.
        prefix = f"refs/firstmate/returns/{self.token}/"
        names = set(self._git(self.repo, "for-each-ref", "--format=%(objectname) %(refname)", prefix).splitlines())
        return {part.head for part in self.job.returned.parts
                if f"{part.head} {prefix}{part.head}" in names}

    def missing_return(self, attempt):
        if not self.at_base(attempt):
            return False
        pinned = self._received()
        return any(p.head not in pinned and not os.path.lexists(p.bundle) for p in self.job.returned.parts)

    def _receive(self, attempt):
        pinned = self._received()
        for part in self.job.returned.parts:
            if part.head in pinned:
                continue
            if not os.path.lexists(part.bundle):
                raise CommandInterrupted()
            if not part.bundle.is_file() or part.bundle.is_symlink():
                raise RuntimeError("missing regular return bundle")
            try:
                heads = self._git(self.repo, "bundle", "unbundle", str(part.bundle))
            except RuntimeError:
                if not os.path.lexists(part.bundle):
                    raise CommandInterrupted()
                raise
            if heads != part.head + " HEAD":
                raise RuntimeError("unexpected return bundle heads")
            self._git(self.repo, "update-ref", f"refs/firstmate/returns/{self.token}/{part.head}",
                      part.head, "0" * len(part.head))
        # Only materialize the complete approved result. The private pins
        # alone never grant permission to install or to run a check.
        self.approved = self._approved_head()
        self._git(self._work(attempt), "checkout", "-q", "--no-overwrite-ignore", "--detach", self.approved)
        return True

    def resume_return(self, attempt):
        self._clean(self._work(attempt), self.job.base)
        return self._receive(attempt)

    def at_base(self, attempt):
        return self._git(self._work(attempt), "rev-parse", "HEAD") == self.job.base

    def result(self, attempt):
        path = self._work(attempt)
        head = self._git(path, "rev-parse", "HEAD")
        if head == self.job.base:
            return None
        if self.job.returned is not None and head != (self.approved or self._approved_head()):
            raise RuntimeError("received checkout differs from the approved result")
        self._git(path, "merge-base", "--is-ancestor", self.job.base, head)
        self._clean(path, head)
        return head

    def preserve(self, attempt):
        path = self._work(attempt)
        ref = f"refs/firstmate/archive/{self.token}/{attempt}"
        # A crash between Git and SQLite can leave a complete capture.
        if self._git(self.repo, "for-each-ref", "--format=%(refname)", ref) == ref:
            oid = self._git(self.repo, "rev-parse", ref)
        else:
            oid = self._custody("archive", path, ref)
        self._custody("verify", path, oid)
        return oid

    def verify(self, attempt, head):
        path = self._work(attempt)
        self._clean(path, head)
        self._check(path, "candidate:" + head)
        self._clean(path, head)

        prior = self._target()
        if prior:
            if prior != "release-" + self.job.base:
                raise RuntimeError("installation moved since admission")
            self._clean(self.current, self.job.base)
        return prior

    def _target(self):
        if self.current.is_symlink():
            return os.readlink(self.current)
        if self.current.exists():
            raise RuntimeError("unowned install target")
        return None

    def _switch(self, target):
        staged = self.root / ("switch-" + self.token)
        if not staged.is_symlink():
            staged.symlink_to(target)
        if os.readlink(staged) != target:
            raise RuntimeError("unexpected pending switch")
        os.replace(staged, self.current)

    def check_current(self, head):
        if self._target() != "release-" + head:
            raise RuntimeError("installation changed before completion")
        self._clean(self.current, head)

    def release_checkout(self, attempt, head):
        """Retire only the final detached copy. Keep every archive reference."""
        if (not re.fullmatch(r"[0-9a-f]{32}", self.token) or attempt < 1
                or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head)):
            raise RuntimeError("unrecognized delivery identity")
        work = self._work(attempt)
        release = self.root / ("release-" + head)
        if any(path.is_symlink() for path in (self.repo, work, release)):
            raise RuntimeError("unexpected checkout alias")
        self.check_current(head)
        if not os.path.lexists(work):
            return
        for path in (work, release):
            self._linked(path)
        self._custody("verify-clean-copy", work, head)
        # Git rechecks the linked checkout, lock and dirty state. Never force
        # removal, prune other worktrees or follow a supplied path.
        self._git(self.repo, "worktree", "remove", str(work))

    def _rollback(self, head, prior):
        if self._target() == "release-" + head:
            if prior:
                self._clean(self.root / prior, self.job.base)
                self._switch(prior)
            else:
                self.current.unlink()

    def rollback_rejected(self, head, prior):
        """Finish a recorded rejection without starting another verifier."""
        key = self._check_key("installed:" + head)
        failure = self._outcome(key)
        if key.startswith("recheck-") and failure is None:
            self._rollback(head, prior)
            return None
        if isinstance(failure, WorkerFailure):
            self._rollback(head, prior)
            return failure.detail
        return None

    def install(self, head, prior):
        release = self.root / ("release-" + head)
        current = self._target()
        if current != release.name:
            if current != prior:
                raise RuntimeError("installation changed after verification")
            denial = self._outcome(self._check_key("installed:" + head))
            if isinstance(denial, WorkerFailure):
                raise RuntimeError(denial.detail)
            self._checkout(release, head)
            self._switch(release.name)
        try:
            self._clean(self.current, head)
            self._check(self.current, "installed:" + head)
            self._clean(self.current, head)
            if self._target() != release.name:
                raise RuntimeError("installation changed during readback")
        except (OSError, RuntimeError):
            self._rollback(head, prior)
            raise
