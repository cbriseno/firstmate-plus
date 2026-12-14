#!/usr/bin/env python3
"""Task scratch recovery and cleanup for fm-cleanup.sh (Python 3.9+).

The parked phase comes from fm-control. Teardown captures the closing record
before worktree return and seals it only after native retirement. A task
provides reproduction.md with its steps
and durable input references before parking or closing. The recovery record
pins that file, the brief, the park note when present and a Git commit
reachable from the separate project.
Unproven or older records stay in place. The worktree and native session ledger
are still owned by their lifecycle commands.

--materialize TASK DURABLE_FILE copies one file from data/TASK into the task's
native temp root and returns its new path. The durable receipt binds the
copy to this home, task, root inode and SHA-256. The producer never adopts a
path that already exists. Existing scratch, caches, installations, and browser
profiles have no such receipt. The source and its history stay in data/TASK.
Apply requires a fresh recovery and copy check, then isolates each candidate
under its original parent and verifies again before unlinking it.
"""

import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid


TASK_ID = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
COPY_NAME = re.compile(r"\.fm-copy-[0-9a-f]{32}")
RECOVERY = "scratch-recovery.json"
REPRODUCTION = "reproduction.md"
RECEIPTS = "scratch-copies"
DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW
READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
ERRORS = (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError)


def physical(path):
    path = Path(path)
    if not path.is_absolute() or ".." in path.parts or any(ord(char) < 32 for char in str(path)):
        raise ValueError("invalid-path")
    # macOS supplies aliases for the standard temp roots.
    if platform.system() == "Darwin" and path.parts[1:2] in (("tmp",), ("var",)):
        alias = Path("/", path.parts[1])
        native = Path("/private", alias.name)
        if alias.is_symlink() and alias.resolve(strict=True) == native:
            path = native.joinpath(*path.parts[2:])
    if path.resolve(strict=True) != path:
        raise ValueError("symlink-path")
    return path


def directory(path, private=False):
    path = physical(path)
    info = path.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise ValueError("unowned-directory")
    if private and info.st_mode & 0o077:
        raise ValueError("non-private-scratch")
    return path


def identity(info):
    return [info.st_dev, info.st_ino]


def fingerprint(info):
    return identity(info) + [info.st_size, info.st_mtime_ns, info.st_mode, info.st_nlink]


def regular(info):
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
        raise ValueError("unsafe-file")
    return info


def file_read(path):
    path = physical(path)
    stream = os.fdopen(os.open(path, READ), "rb")
    try:
        regular(os.fstat(stream.fileno()))
    except ValueError:
        stream.close()
        raise
    return stream


def file_hash(path, copy=None):
    digest = hashlib.sha256()
    with file_read(path) as stream:
        before = os.fstat(stream.fileno())
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
            if copy is not None:
                copy.write(chunk)
        after = regular(os.fstat(stream.fileno()))
        current = regular(path.lstat())
        if fingerprint(before) != fingerprint(after) or fingerprint(after) != fingerprint(current):
            raise ValueError("file-changed")
    return digest.hexdigest(), current


def read_file(path):
    with file_read(path) as stream:
        value = stream.read(256 * 1024 + 1)
    if len(value) > 256 * 1024:
        raise ValueError("oversize-record")
    return value.decode()


def read_json(path):
    record = json.loads(read_file(path))
    if not isinstance(record, dict):
        raise ValueError("invalid-record")
    return record


def write_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        stage = Path(stream.name)
        try:
            json.dump(value, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
            stage.replace(path)
        finally:
            stage.unlink(missing_ok=True)


def metadata(path):
    fields = {}
    for line in read_file(path).splitlines():
        key, sep, value = line.partition("=")
        if sep and key in ("kind", "spawn_gen", "tasktmp", "project", "worktree", "park_phase"):
            fields.setdefault(key, []).append(value)
    return {key: values[-1] if key == "park_phase" or len(values) == 1 else ""
            for key, values in fields.items()}


def git(repo, *args):
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1", GIT_OPTIONAL_LOCKS="0")
    return subprocess.check_output(["git", "-c", "core.fsmonitor=false", "-C", str(repo), *args], env=env,
                                   stderr=subprocess.DEVNULL, timeout=15, text=True).strip()


def inside(path, root):
    return path == root or root in path.parents


def git_source(project, head, scratch):
    if not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", head):
        raise ValueError("invalid-commit")
    if inside(project, scratch):
        raise ValueError("project-in-scratch")
    if git(project, "rev-parse", "--show-toplevel") != str(project):
        raise ValueError("project-unverified")
    objects = physical(git(project, "rev-parse", "--path-format=absolute", "--git-path", "objects"))
    if inside(objects, scratch) or os.path.lexists(objects / "info" / "alternates"):
        raise ValueError("git-object-storage-unverified")
    if git(project, "rev-parse", "--verify", head + "^{commit}") != head:
        raise ValueError("commit-unavailable")
    if not git(project, "for-each-ref", "--count=1", "--contains", head, "--format=%(refname)",
               "refs/heads", "refs/tags", "refs/remotes"):
        raise ValueError("commit-unanchored")


def scratch_root(task, value):
    root = directory(value, private=True)
    if root.name != "fm-" + task:
        raise ValueError("non-native-scratch")
    return root


def basename(value):
    if not isinstance(value, str) or value in ("", ".", "..", RECOVERY, RECEIPTS) \
            or Path(value).name != value or any(ord(char) < 32 for char in value):
        raise ValueError("invalid-durable-filename")
    return value


class Task:
    def __init__(self, name):
        if not TASK_ID.fullmatch(name):
            raise ValueError("invalid-task-id")
        self.name = name
        self.home = physical(os.environ["FM_HOME"])
        self.data = directory(Path(os.environ["FM_DATA_OVERRIDE"]) / name)
        self.state = directory(os.environ["FM_STATE_OVERRIDE"])
        self.meta = self.state / (name + ".meta")
        self.parked = self.state / (name + ".parked")
        self.receipts = self.data / RECEIPTS
        self.recovery = self.data / RECOVERY
        self.owner = [str(self.home), str(self.state), str(self.data), name]

    def checkpoint(self, phase):
        # A failed or incomplete new checkpoint must never reuse an old proof.
        self.recovery.unlink(missing_ok=True)
        if phase == "retain":
            return
        meta = metadata(self.meta)
        if (not meta.get("tasktmp") or not os.path.lexists(meta["tasktmp"]) or
                not os.path.lexists(self.data / REPRODUCTION)):
            return
        if not meta.get("spawn_gen") or meta.get("kind") not in ("ship", "scout"):
            raise ValueError("native-incarnation-unverified")
        root = self.scratch(meta["tasktmp"])
        if inside(self.data, root) or inside(self.state, root):
            raise ValueError("durable-root-in-scratch")
        project = directory(meta["project"])
        worktree = directory(meta["worktree"])
        if inside(worktree, root) or git(worktree, "rev-parse", "--show-toplevel") != str(worktree):
            raise ValueError("worktree-unverified")
        if git(worktree, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"):
            raise ValueError("worktree-has-local-changes")
        head = git(worktree, "rev-parse", "HEAD")
        git_source(project, head, root)
        # A durable job can outlive parking or await retirement after close.
        # Its state gates removal in candidate(), independently of recovery.
        files = {name: self.context_hash(name) for name in ("brief.md", REPRODUCTION)}
        if phase == "parked":
            files["park-note.md"] = self.context_hash("park-note.md")
        record = dict(schema="fm-scratch-recovery.v1", owner=self.owner,
                      phase="closing" if phase == "closed" else phase,
                      generation=meta["spawn_gen"], root=str(root), root_id=identity(root.stat()),
                      project=str(project), worktree=str(worktree), head=head,
                      branch=git(worktree, "rev-parse", "--abbrev-ref", "HEAD"), files=files)
        write_json(self.recovery, record)

    def seal_closed(self):
        self.require_lock(".meta-")
        if not self.recovery.exists():
            return
        record = read_json(self.recovery)
        if (record["owner"] != self.owner or record["phase"] != "closing" or
                os.path.lexists(self.meta) or os.path.lexists(self.parked)):
            raise ValueError("closure-unconfirmed")
        record["phase"] = "closed"
        write_json(self.recovery, record)

    def context_hash(self, name):
        digest, info = file_hash(self.data / name)
        if not info.st_size:
            raise ValueError("empty-recovery-context")
        return digest

    def scratch(self, value):
        root = scratch_root(self.name, value)
        if (self.home / ".fm-lab-home").is_file() and self.home not in root.parents:
            raise ValueError("scratch-outside-lab")
        scope = os.environ.get("FM_TEST_HOME_SCOPE")
        if scope and Path(scope).resolve() not in root.parents and not any(
                (parent / ".fm-test-fixture").is_file() for parent in root.parents):
            raise ValueError("scratch-outside-test")
        return root

    def verify_recovery(self):
        try:
            record = read_json(self.recovery)
        except FileNotFoundError:
            raise ValueError("recovery-not-recorded") from None
        if record["schema"] != "fm-scratch-recovery.v1" or record["owner"] != self.owner:
            raise ValueError("recovery-owner-unverified")
        phase = record["phase"]
        files = ["brief.md", REPRODUCTION]
        if phase == "parked":
            files.append("park-note.md")
            meta, parked = metadata(self.meta), metadata(self.parked)
            if (parked.get("park_phase") != "parked" or not record["generation"] or
                    any(fields.get("spawn_gen") != record["generation"] for fields in (meta, parked))):
                raise ValueError("parking-unconfirmed")
            worktree = directory(record["worktree"])
            if any(physical(fields["worktree"]) != worktree for fields in (meta, parked)):
                raise ValueError("parked-worktree-changed")
            if (git(worktree, "rev-parse", "HEAD") != record["head"] or
                    git(worktree, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none")):
                raise ValueError("parked-head-changed")
        elif phase != "closed" or os.path.lexists(self.meta) or os.path.lexists(self.parked):
            raise ValueError("closure-unconfirmed")
        if record["files"] != {name: self.context_hash(name) for name in files}:
            raise ValueError("recovery-context-changed")
        git_source(directory(record["project"]), record["head"], Path(record["root"]))
        return record

    def materialize(self, name):
        self.require_locks()
        meta = metadata(self.meta)
        if not meta.get("spawn_gen") or os.path.lexists(self.parked):
            raise ValueError("active-incarnation-required")
        source = self.data / basename(name)
        root = self.scratch(meta["tasktmp"])
        self.receipts.mkdir(mode=0o700, exist_ok=True)
        directory(self.receipts, private=True)
        path = root / (".fm-copy-" + uuid.uuid4().hex)
        # O_EXCL protects other scratch even across homes with the same task id.
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as stream:
            digest, _ = file_hash(source, stream)
        actual, info = file_hash(path)
        if digest != actual:
            raise ValueError("materialization-changed")
        record = dict(schema="fm-scratch-copy.v1", owner=self.owner, root=str(root),
                      root_id=identity(root.stat()), name=path.name, source=name,
                      fingerprint=fingerprint(info), digest=digest)
        write_json(self.receipts / (path.name + ".json"), record)
        print(path)

    def require_locks(self):
        for lock in (".control-", ".meta-"):
            self.require_lock(lock)

    def require_lock(self, lock):
        path = self.state / (lock + self.name + ".lock")
        owner = directory(os.readlink(path), private=True)
        if (owner.parent != self.state or not owner.name.startswith(path.name + ".owner.") or
                read_file(owner / "pid").strip() != str(os.getppid())):
            raise ValueError("native-task-lock-required")

    def candidate(self, receipt, recovery, path=None, original=None):
        copy = read_json(receipt)
        name = receipt.stem
        if (copy["schema"] != "fm-scratch-copy.v1" or copy["owner"] != self.owner or
                not COPY_NAME.fullmatch(name) or copy["name"] != name):
            raise ValueError("copy-owner-unverified")
        root = self.scratch(recovery["root"])
        if str(root) != copy["root"] or identity(root.stat()) != recovery["root_id"] \
                or copy["root_id"] != recovery["root_id"]:
            raise ValueError("scratch-root-changed")
        path = path if path is not None else root / name
        regular(path.lstat())
        self.verify_jobs()
        check_scratch_cwd(root)
        for target in (root, path):
            check_holders(target)
        digest, info = file_hash(path)
        if (fingerprint(info) != copy["fingerprint"] or digest != copy["digest"] or
                digest != file_hash(self.data / basename(copy["source"]))[0]):
            raise ValueError("copy-or-source-changed")
        if original is not None and os.path.lexists(original):
            raise ValueError("scratch-name-reoccupied")
        return root, path, info

    def verify_jobs(self):
        jobs = self.state / (self.name + ".jobs")
        if not os.path.lexists(jobs):
            return
        for job in directory(jobs).glob("*.json"):
            if read_json(job)["state"] not in ("done", "failed"):
                raise ValueError("task-job-active-or-unverified")

    def clean(self, receipt, recovery):
        root, path, info = self.candidate(receipt, recovery)
        # Lifecycle commands share the shell lock. The directory descriptor
        # anchors both renames and unlink against outside path substitution.
        root_fd = os.open(root, DIRECTORY)
        try:
            if identity(os.fstat(root_fd)) != recovery["root_id"]:
                raise ValueError("scratch-root-changed")
            quarantine = root / (".fm-cleanup-" + uuid.uuid4().hex)
            os.mkdir(quarantine.name, mode=0o700, dir_fd=root_fd)
            quarantine_fd = os.open(quarantine.name, DIRECTORY, dir_fd=root_fd)
            quarantine_id = identity(os.fstat(quarantine_fd))
            stage = quarantine / path.name
            isolated = False
            try:
                os.rename(path.name, stage.name, src_dir_fd=root_fd, dst_dir_fd=quarantine_fd)
                isolated = True
                current = self.verify_recovery()
                if current != recovery:
                    raise ValueError("recovery-changed-during-apply")
                _, _, after = self.candidate(receipt, current, stage, path)
                self.require_locks()
                at_unlink = os.stat(stage.name, dir_fd=quarantine_fd, follow_symlinks=False)
                if (fingerprint(after) != fingerprint(info) or fingerprint(at_unlink) != fingerprint(after)
                        or at_unlink.st_ctime_ns != after.st_ctime_ns):
                    raise ValueError("candidate-changed-during-apply")
                os.unlink(stage.name, dir_fd=quarantine_fd)
                isolated = False
            finally:
                if isolated:
                    # Never overwrite a path that another process recreated.
                    try:
                        os.link(stage.name, path.name, src_dir_fd=quarantine_fd,
                                dst_dir_fd=root_fd, follow_symlinks=False)
                        os.unlink(stage.name, dir_fd=quarantine_fd)
                        isolated = False
                    except OSError:
                        print("retain quarantined", stage, flush=True)
                os.close(quarantine_fd)
                if not isolated:
                    try:
                        current = os.stat(quarantine.name, dir_fd=root_fd, follow_symlinks=False)
                        if identity(current) == quarantine_id:
                            os.rmdir(quarantine.name, dir_fd=root_fd)
                    except OSError:
                        print("retain staging-directory", quarantine, flush=True)
        finally:
            os.close(root_fd)
        return (info.st_blocks + 1) // 2

    def inventory(self, apply):
        total = 0
        if apply:
            self.require_locks()
        try:
            recovery = self.verify_recovery()
            try:
                receipts = sorted(directory(self.receipts, private=True).glob("*.json"))
            except FileNotFoundError:
                receipts = []
        except ERRORS as error:
            print("retain recovery-unverified", self.name, reason(error))
            return 0
        print("retain unregistered-scratch-and-durable-data", self.name, recovery["root"])
        for receipt in receipts:
            try:
                if apply:
                    size = self.clean(receipt, recovery)
                    print("apply verified-durable-copy", self.name, receipt.stem, size)
                else:
                    _, path, info = self.candidate(receipt, recovery)
                    size = (info.st_blocks + 1) // 2
                    print("safe verified-durable-copy", self.name, size, path)
            except FileNotFoundError:
                continue
            except ERRORS as error:
                print("retain", self.name, receipt.stem, reason(error))
                continue
            total += size
        return total


def check_holders(path):
    # Same lsof exit contract as fm_lock_lsof_holder in fm-lock-lib.sh.
    # Scope the query to this inode and the private root. lsof is optional.
    if platform.system() not in ("Linux", "Darwin") or not shutil.which("lsof"):
        raise ValueError("process-use-unknown")
    probe = subprocess.run(["lsof", "-t", "--", str(path)], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=8, text=True)
    pids = probe.stdout.split()
    if probe.stderr or any(not pid.isdecimal() for pid in pids) or \
            not ((probe.returncode == 0 and pids) or (probe.returncode == 1 and not pids)):
        raise ValueError("process-use-unknown")
    if any(int(pid) != os.getpid() for pid in pids):
        raise ValueError("active-process")


def check_scratch_cwd(root):
    if platform.system() not in ("Linux", "Darwin") or not shutil.which("lsof"):
        raise ValueError("process-use-unknown")
    probe = subprocess.run(["lsof", "-a", "-u", str(os.getuid()), "-d", "cwd", "-F0pn"], stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=8)
    if probe.returncode != 0 or probe.stderr or not probe.stdout:
        raise ValueError("process-use-unknown")
    prefix = os.fsencode(root)
    pid = None
    for raw in probe.stdout.split(b"\0"):
        field = raw.lstrip(b"\n")
        if field[:1] == b"p" and field[1:].isdigit():
            pid = int(field[1:])
        elif field[:1] == b"n" and pid is not None:
            cwd = field[1:]
            if cwd.startswith(b"/proc/") and b"/cwd (readlink:" in cwd:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    continue
                raise ValueError("process-use-unknown")
            if pid != os.getpid() and (cwd == prefix or cwd.startswith(prefix + b"/")):
                raise ValueError("active-process")
        elif field and field != b"fcwd":
            raise ValueError("process-use-unknown")


def reason(error):
    if isinstance(error, ValueError) and re.fullmatch(r"[a-z0-9-]+", str(error)):
        return str(error)
    return type(error).__name__


def volume():
    # POSIX 1-KiB output on the GNU and BSD userlands.
    if platform.system() in ("Linux", "Darwin"):
        try:
            result = subprocess.check_output(["df", "-Pk", os.environ["FM_HOME"]], timeout=8,
                                             stderr=subprocess.DEVNULL, text=True)
            print(result, end="", flush=True)
            return
        except ERRORS:
            pass
    print("volume_kib unknown", flush=True)


def inventory(name, apply=False):
    try:
        total = Task(name).inventory(apply)
    except ERRORS as error:
        print("retain task-unverified", name, reason(error))
        total = 0
    print("removed_kib" if apply else "reclaimable_kib", total)


def main(args):
    verb, *rest = args
    if verb == "--volume":
        volume()
    elif verb == "--dry-run":
        volume()
        inventory(*rest)
    elif verb == "--apply-one":
        inventory(*rest, apply=True)
    elif verb in ("parked", "closed", "retain"):
        Task(rest[0]).checkpoint(verb)
    elif verb == "seal-closed":
        Task(rest[0]).seal_closed()
    elif verb == "--verify-recovery":
        print(json.dumps(Task(rest[0]).verify_recovery(), sort_keys=True))
    elif verb == "--materialize":
        Task(rest[0]).materialize(rest[1])
    else:
        raise ValueError("invalid-operation")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except ERRORS as error:
        print("retain scratch:", reason(error), file=sys.stderr)
        sys.exit(1)
