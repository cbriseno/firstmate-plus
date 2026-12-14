"""Form one local Git result from independent, explicitly reviewed changes."""
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import unicodedata


def validate(parts, name, email):
    """Reject ambiguous scopes before registering any work."""
    if (not isinstance(name, str) or not re.fullmatch(r"[^<>\x00-\x1f]+", name) or not name.strip()
            or not isinstance(email, str) or not re.fullmatch(r"[^<>\s@\x00]+@[^<>\s@\x00]+", email)):
        raise ValueError("choose an explicit integration name and email")
    if len(parts) < 2 or len({part.head for part in parts}) != len(parts):
        raise ValueError("expected distinct reviewed commits")
    paths = set()
    for part in parts:
        for path in part.paths:
            key = unicodedata.normalize("NFC", path).casefold()
            if key in paths:
                raise ValueError("overlapping contribution paths")
            paths.add(key)
    if any(str(parent) in paths for key in paths for parent in Path(key).parents):
        raise ValueError("contributions disagree on a directory")


def changes(git, base, target):
    """Keep path, mode and object identity, including deletions and both sides of moves."""
    raw = git("diff-tree", "-r", "--no-renames", "--raw", "-z", "--no-abbrev", base, target, "--")
    fields = raw.split("\0")
    if fields.pop() or len(fields) % 2:
        raise RuntimeError("incomplete contribution diff")
    return dict(zip(fields[1::2], fields[0::2]))


def combine(git, base, parts, name, email):
    """Check every parent and produce the same merge object after a lost reply.

    The caller supplies a bounded Git operation scoped to the private clone.
    No checkout, branch, merge driver or user index participates in assembly.
    """
    validate(parts, name, email)
    approved, parents, latest = {}, [], 0
    for part in parts:
        identity = git("show", "-s", "--format=%H %P %ct", part.head).split()
        if len(identity) != 3 or identity[:2] != [part.head, base]:
            raise RuntimeError("contributions must each be one commit above the common base")
        latest = max(latest, int(identity[2]))
        delta = changes(git, base, part.head)
        if set(delta) != set(part.paths):
            raise RuntimeError("returned paths differ from the grant")
        approved.update(delta)
        parents.extend(("-p", part.head))

    left = parts[0].head
    with TemporaryDirectory(prefix="fm-combine-") as scratch:
        for index, part in enumerate(parts[1:]):
            environment = {"GIT_INDEX_FILE": str(Path(scratch) / str(index))}
            # The scopes are disjoint. Resolve unchanged-vs-delete as deletion,
            # then compare every resulting object and mode with its owner.
            git("read-tree", "-i", "-m", "--aggressive", base, left, part.head, env=environment)
            left = git("write-tree", env=environment)
    if changes(git, base, left) != approved:
        raise RuntimeError("combined tree differs from the reviewed changes")

    date = f"@{latest} +0000"
    return git("-c", "user.name=" + name, "-c", "user.email=" + email,
               "commit-tree", left, *parents, "-m", "Combine reviewed contributions",
               env={"GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date})
