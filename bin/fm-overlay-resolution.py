#!/usr/bin/env python3
"""Guarded Git transaction for fm-merge-local.sh --apply-overlay-resolution."""

from bisect import bisect_left
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unicodedata


class Refused(Exception):
    pass


def git(project, *args, check=True):
    return subprocess.run(
        ["git", "-C", project, *args], stdout=subprocess.PIPE, check=check,
        env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"},
    )


def output(project, *args):
    return git(project, *args).stdout.rstrip(b"\n")


def tree(project, commit):
    entries = git(project, "ls-tree", "-rz", "--full-tree", commit).stdout
    return dict(entry.split(b"\t", 1)[::-1] for entry in entries.split(b"\0") if entry)


def verify_preservation(project, base, old, new):
    if git(project, "merge-base", "--is-ancestor", base, new, check=False).returncode:
        raise Refused("prepared head does not descend from the reviewed default")
    common = output(project, "merge-base", "--all", base, old).splitlines()
    if len(common) != 1:
        raise Refused("cannot prove preservation without a unique common base")
    # Require exact preservation of each locally changed entry (including
    # removals and modes) and exact default content everywhere else. A merge
    # computed with repository merge drivers is not proof of preservation.
    common_tree, local_tree, default_tree, prepared = (
        tree(project, commit) for commit in (common[0].decode(), old, base, new)
    )
    for path in sorted(common_tree.keys() | local_tree.keys() | default_tree.keys() | prepared.keys()):
        local_entry = local_tree.get(path)
        expected = local_entry if local_entry != common_tree.get(path) else default_tree.get(path)
        if expected != prepared.get(path):
            raise Refused(f"cannot prove installed content is preserved at {os.fsdecode(path)!r}")


def verify_checkout(project, overlay):
    current = git(project, "symbolic-ref", "-q", "HEAD", check=False)
    if current.returncode not in (0, 1):
        raise Refused("cannot determine whether the integration checkout is active")
    active = current.stdout.rstrip(b"\n") == os.fsencode(overlay)
    worktrees = git(project, "worktree", "list", "--porcelain", "-z").stdout
    users = worktrees.split(b"\0").count(b"branch " + os.fsencode(overlay))
    if users != int(active):
        raise Refused("the integration branch is checked out in another worktree")
    if active:
        git_dir = Path(os.fsdecode(output(project, "rev-parse", "--absolute-git-dir")))
        if any(os.path.lexists(git_dir / name) for name in (
            "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply",
            "rebase-merge", "sequencer", "BISECT_START",
        )):
            raise Refused("the integration checkout has a Git operation in progress")
        sparse = git(project, "config", "--type=bool", "--get", "core.sparseCheckout", check=False)
        if sparse.returncode not in (0, 1) or sparse.stdout == b"true\n":
            raise Refused("the integration checkout must use a full index and working tree")
        entries = git(project, "ls-files", "-v", "-z").stdout.split(b"\0")
        if any(entry[:1] == b"S" or entry[:1].islower() for entry in entries):
            raise Refused("the integration index has hidden tracked entries")
        if git(project, "status", "--porcelain", "-z", "--untracked-files=all",
               "--ignore-submodules=none").stdout:
            raise Refused("the integration checkout must be clean")
    return active


def update_checkout(project, old, new):
    changes = git(project, "diff-tree", "-r", "--raw", "-z", "--no-renames", old, new).stdout
    records = changes.rstrip(b"\0").split(b"\0") if changes else []
    if any(b"160000" in entry[1:].split(b" ", 2)[:2] for entry in records[::2]):
        raise Refused("the resolution changes a submodule in the active checkout")

    # read-tree can overwrite ignored files. Compare every changed entry with
    # untracked data, including ignored files and directory/file collisions.
    ignore_case = git(project, "config", "--type=bool", "--get", "core.ignoreCase", check=False)
    if ignore_case.returncode not in (0, 1):
        raise Refused("cannot determine the checkout's path comparison mode")

    def key(path):
        name = os.fsdecode(path).rstrip("/")
        return unicodedata.normalize("NFD", name).casefold() if ignore_case.stdout == b"true\n" else name

    untracked = git(project, "ls-files", "--others", "-z").stdout.split(b"\0")
    untracked_names = {key(path) for path in untracked if path}
    ordered_names = sorted(untracked_names)
    for path in records[1::2]:
        name = key(path)
        parent = name
        while parent:
            if parent in untracked_names:
                raise Refused(f"the resolution would overwrite untracked data at {os.fsdecode(path)!r}")
            parent = parent.rpartition("/")[0]
        prefix = name + "/"
        position = bisect_left(ordered_names, prefix)
        if position < len(ordered_names) and ordered_names[position].startswith(prefix):
            raise Refused(f"the resolution would overwrite untracked data under {os.fsdecode(path)!r}")

    git(project, "read-tree", "-m", "-u", old, new)


def install(project, default, overlay, base, old, new, receipt):
    active = verify_checkout(project, overlay)
    command = ["git", "-C", project, "update-ref", "--stdin", "--create-reflog", "-m", receipt]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as transaction:
        def send(commands, expected):
            transaction.stdin.write(commands.encode())
            transaction.stdin.flush()
            if transaction.stdout.readline() != expected:
                raise Refused("Git did not confirm the guarded ref transaction")

        updated_checkout = False
        committed = False
        try:
            send(
                f"start\noption no-deref\nverify {default} {base}\n"
                f"option no-deref\nupdate {overlay} {new} {old}\nprepare\n",
                b"start: ok\n",
            )
            if transaction.stdout.readline() != b"prepare: ok\n":
                raise Refused("the reviewed refs changed or Git refused the transaction")
            if verify_checkout(project, overlay) != active:
                raise Refused("the integration checkout changed while preparing the update")
            if active:
                update_checkout(project, old, new)
                updated_checkout = True
            send("commit\n", b"commit: ok\n")
            committed = True
        finally:
            try:
                transaction.stdin.close()
            except BrokenPipeError:
                pass
            transaction.wait()
            if updated_checkout and not committed:
                # The transaction may have completed just before losing its reply.
                current = output(project, "rev-parse", "--verify", overlay).decode()
                if current == old:
                    if output(project, "symbolic-ref", "HEAD") != os.fsencode(overlay):
                        raise Refused("the active branch changed after updating the checkout; inspect it before retrying")
                    update_checkout(project, new, old)
                elif current != new:
                    raise Refused("integration ref changed after updating the checkout; inspect it before retrying")


def apply(project, default, overlay, old, base, new, bundle, ref):
    if default == overlay:
        raise Refused("default and integration branches must be distinct")
    root = os.fsdecode(output(project, "rev-parse", "--show-toplevel"))
    git_dir = os.fsdecode(output(project, "rev-parse", "--absolute-git-dir"))
    dot_git = Path(project) / ".git"
    if (not os.path.samefile(project, root) or dot_git.is_symlink() or not dot_git.is_dir()
            or not os.path.samefile(dot_git, git_dir)):
        raise Refused("the project's primary checkout is required")
    for branch, expected in ((default, base), (overlay, old)):
        if git(project, "symbolic-ref", "-q", branch, check=False).returncode != 1:
            raise Refused(f"expected a direct branch ref at {branch}")
        if output(project, "rev-parse", "--verify", branch) != expected.encode():
            raise Refused(f"{branch} does not match its reviewed head")
    if new == old:
        raise Refused("the prepared resolution must change the installed head")
    verify_checkout(project, overlay)

    bundle = Path(bundle)
    if not bundle.is_file():
        raise Refused("the resolution bundle must be a local file")
    # Verify and import one immutable snapshot without moving any refs.
    with tempfile.TemporaryDirectory(prefix="fm-overlay-resolution-") as scratch:
        snapshot = Path(scratch) / "overlay.bundle"
        shutil.copyfile(bundle, snapshot)
        git(project, "bundle", "verify", snapshot)
        heads = git(project, "bundle", "list-heads", snapshot, ref).stdout.splitlines()
        if heads != [f"{new} {ref}".encode()]:
            raise Refused("the bundle does not advertise the exact reviewed commit on the requested ref")
        git(project, "bundle", "unbundle", snapshot)
        if git(project, "cat-file", "-t", new).stdout != b"commit\n":
            raise Refused("the reviewed bundle head is not a commit")
        checksum = hashlib.sha256()
        with snapshot.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                checksum.update(chunk)
        digest = checksum.hexdigest()

    verify_preservation(project, base, old, new)
    receipt = f"firstmate apply overlay resolution {old} -> {new} base={base} bundle-sha256={digest}"
    install(project, default, overlay, base, old, new, receipt)
    print(f"{overlay}: {receipt}")


if __name__ == "__main__":
    try:
        apply(*sys.argv[1:])
    except (Refused, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f"error: overlay resolution refused: {exc}")
