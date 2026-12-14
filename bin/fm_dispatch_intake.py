"""File original instructions before releasing trusted work to the local dispatcher."""
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from typing import Optional, Tuple

from fm_dispatch import Denial, Dispatch, home_environment
from fm_dispatch_evidence import digest, read_regular


TOOLS = Path(__file__).resolve().parent
ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}")


def render(home, intent):
    """Use the same original line numbering and heading parser as the close gate."""
    if not isinstance(intent, str) or not intent.strip() or "\0" in intent:
        raise ValueError("provide the original intent")
    intent = intent.replace("\r\n", "\n").rstrip("\n")
    if "\r" in intent:
        raise ValueError("invalid intent line ending")
    before = "# Task\n## Captain's intent\n" + intent + "\n\n## Captain's requirements\n"
    after = ("\n## Requested steps\n- none beyond the requirements above\n\n## Firstmate spec\n"
             "Run the registered local request and verify the candidate and installed result.\n")
    script = """
        . "$1" || exit 1
        fm_brief_task_content_valid "$2" || exit 1
        if fm_brief_task_placeholders_present "$2" || fm_brief_intent_address_line "$2"; then exit 1; fi
        fm_brief_task_heading_body "$2" "## Captain's intent" || exit 1
        printf '\\0'
        fm_brief_requirements "$2"
    """
    with tempfile.NamedTemporaryFile() as draft:
        draft.write((before + after).encode())
        draft.flush()
        found = subprocess.run(["bash", "-c", script, "_", TOOLS / "fm-dod-lib.sh", draft.name],
                               env=home_environment(home), timeout=30, capture_output=True)
    original, marker, numbered = found.stdout.decode().partition("\0")
    if found.returncode or not marker or original.rstrip("\n") != intent or not numbered.strip():
        raise ValueError("intent must survive the native brief parser in full")
    return (before + numbered + after).encode()


@dataclass(frozen=True)
class Intake:
    title: str
    brief: bytes
    priority: Optional[int]
    blocked_by: Tuple[str, ...]
    existing: bool

    @classmethod
    def parse(cls, home, value):
        if not isinstance(value, dict) or set(value) - {"title", "intent", "priority", "blocked_by", "existing"}:
            raise ValueError("invalid intake fields")
        title = value.get("title")
        if (not isinstance(title, str) or not title or title.startswith("-") or title.strip() != title
                or any(c in title for c in "\0\r\n")):
            raise ValueError("provide a single native task title")
        priority = value.get("priority")
        if priority is not None and (type(priority) is not int or priority not in range(5)):
            raise ValueError("expected priority 0 through 4")
        dependencies = value.get("blocked_by", [])
        if (not isinstance(dependencies, list) or not all(isinstance(k, str) and ID.fullmatch(k) for k in dependencies)
                or len(set(dependencies)) != len(dependencies)):
            raise ValueError("expected distinct prerequisite task IDs")
        existing = value.get("existing", False)
        if type(existing) is not bool or (existing and ("priority" in value or "blocked_by" in value)):
            raise ValueError("existing tasks retain their own priority and dependencies")
        return cls(title, render(home, value.get("intent")), priority, tuple(dependencies), existing)

    @property
    def grant(self):
        return {"title": self.title, "brief": digest(self.brief), "priority": self.priority,
                "blocked_by": self.blocked_by, "existing": self.existing}

    def matches(self, row, project):
        return (row.get("state") == "queued" and row.get("title") == self.title
                and row.get("kind") == "ship" and row.get("repo") == project)

    def current(self, home, key, project, *, rows=None):
        # Native controls may reorder or hold the task, but they do not
        # transfer this grant to another project or a different brief.
        folder = home / "data" / key
        try:
            if rows is None:
                rows = _inventory(home, history=False)
            return (not folder.parent.is_symlink() and not folder.is_symlink()
                    and read_regular(folder / "brief.md") == self.brief
                    and self.matches(rows.get(key, {}), project))
        except (OSError, ValueError, subprocess.SubprocessError):
            return False


def current_rows(home):
    """Read the board once per selection, regardless of the number of eligible jobs."""
    try:
        return _inventory(home, history=False)
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}


def _inventory(home, *, history=True):
    from fm_delivery import canonical_read, read_text
    try:
        config = canonical_read({"config": read_text(home, ".tasks.toml", 65536)})
    except FileNotFoundError:
        config = {}
    if config.get("backend", "markdown") != "markdown":
        raise ValueError("local intake needs a readable Markdown queue and archive")
    options = config.get("markdown") or {}
    if options.get("path", "data/backlog.md") != "data/backlog.md":
        raise ValueError("expected this home's local backlog")
    entries = {}
    for archive, path in ((False, "data/backlog.md"), (True, options.get("archive") or "data/done-archive.md")):
        if archive and not history:
            break
        try:
            content = read_text(home, path)
        except FileNotFoundError:
            if archive:
                continue
            raise
        for row in canonical_read({"text": content, "archive": archive}):
            if not archive and row["id"] in entries:
                raise ValueError("ambiguous current task")
            entries.setdefault(row["id"], row)
    return entries


def _save(path, content):
    """A lost reply may replay identical bytes, never replace someone else's."""
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".intake-") as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
        try:
            os.link(stream.name, path)
        except FileExistsError:
            if read_regular(path) != content:
                raise ValueError("existing intake record differs")
    descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _add(home, fd, key, job):
    entry = job.intake
    args = ["bash", TOOLS / "fm-tasks-axi.sh", "add", key, entry.title, "--kind", "ship",
            "--repo", job.project, "--json"]
    if entry.priority is not None:
        args.extend(["--priority", str(entry.priority)])
    for prerequisite in entry.blocked_by:
        args.extend(["--blocked-by", prerequisite])
    result = subprocess.run(args, env=dict(home_environment(home), FM_WORK_OWNER_FD=str(fd)),
                            timeout=60, capture_output=True, pass_fds=(fd,))
    if result.returncode:
        raise ValueError(f"native filing failed for {key}. Retry the same submission")
    reply = json.loads(result.stdout)
    row = reply["task"]
    deps = {d["id"] for d in row.get("deps", []) if d.get("type") == "blocked-by"}
    if (reply.get("ok") is not True or reply.get("action") != "add" or row.get("id") != key
            or not entry.matches(row, job.project) or deps != set(entry.blocked_by)
            or (entry.priority is not None and row.get("priority") != entry.priority)):
        raise ValueError(f"native filing differs from the submitted request for {key}")


def submit(home, engine, path, fingerprint, *, recovering=False):
    """Serialize native creation, then make the entire batch executable at once."""
    from fm_work_lock import acquire
    data = home / "data"
    fd = acquire(data, wait_seconds=0 if recovering else 5)
    try:
        if os.path.lexists(home / "state/.lock"):
            raise ValueError("a primary owns this home")
        phases = engine.check_registration(fingerprint)
        if recovering and not any(state == "filing" for state in phases.values()):
            return
        requested = {key: job for key, job in engine.jobs.items() if job.intake
                     and phases.get(key) not in ("delivered", "blocked")}
        if len({key.casefold() for key in requested}) != len(requested):
            raise ValueError("ambiguous local task names")
        board = _inventory(home) if requested else {}
        for key, job in requested.items():
            entry = job.intake
            folder = data / key
            brief = folder / "brief.md"
            claimed = key in phases
            if (folder.is_symlink() or any(os.path.lexists(home / "state" / (key + suffix))
                                           for suffix in (".meta", ".parked"))):
                raise ValueError(f"task is already owned or aliased: {key}")
            if key in board:
                if not (claimed or entry.existing) or not entry.matches(board[key], job.project):
                    raise ValueError(f"task already exists or differs: {key}")
                if not entry.existing and phases.get(key) == "filing":
                    deps = {d["id"] for d in board[key].get("deps", []) if d.get("type") == "blocked-by"}
                    if deps != set(entry.blocked_by):
                        raise ValueError(f"dependencies changed while filing {key}")
            elif entry.existing or phases.get(key) not in (None, "filing") or (os.path.lexists(folder) and not claimed):
                raise ValueError(f"unexpected task identity: {key}")
            if os.path.lexists(brief) and (not claimed or read_regular(brief) != entry.brief):
                raise ValueError(f"cannot replace an existing brief: {key}")
            if any(dep not in board and dep not in requested for dep in entry.blocked_by):
                raise ValueError(f"unknown dependency for {key}")
        # Resolve all edges before publishing any part of a cyclic request.
        ordered = []
        remaining = dict(requested)
        while remaining:
            ready = [key for key, job in remaining.items() if not remaining.keys() & set(job.intake.blocked_by)]
            if not ready:
                raise ValueError("cyclic intake dependencies")
            for key in ready:
                ordered.append((key, remaining.pop(key)))
        engine.begin_intake(path, fingerprint)
        for key, job in ordered:
            folder = data / key
            folder.mkdir(mode=0o700, exist_ok=True)
            _save(folder / "brief.md", job.intake.brief)
            if key not in board:
                _add(home, fd, key, job)
        engine.submit(path, fingerprint, filed=True)
    finally:
        os.close(fd)


def recover(home, engine, load):
    """Complete interrupted native filings before loading executable grants."""
    groups = {}
    for key, row in engine.unfinished().items():
        groups.setdefault((row["path"], row["digest"]), {})[key] = row["binding"]
    pending = {}
    for (name, fingerprint), expected in groups.items():
        path = Path(name)
        reason = Denial("filing", "restore original intake and verification files",
                        "registrar", "request-restored", task_only=True)
        try:
            jobs = dict(load(path, fingerprint, list(expected)))
            if {key: job.binding for key, job in jobs.items()} == expected:
                reason = Denial("filing", "native intake pending", "intake", "filing-retry", task_only=True)
                submit(home, Dispatch(engine.root, jobs), path, fingerprint, recovering=True)
                continue
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            pass
        pending.update(dict.fromkeys(expected, reason))
    engine.filings = pending
