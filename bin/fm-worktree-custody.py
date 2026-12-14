#!/usr/bin/env python3
"""Capture and restore Git worktree custody without moving the task branch.

The caller owns the worktree and serializes lifecycle operations. The archive
commit has the original HEAD as parent. Its tree holds the original index,
keeps the staged and resolve-undo objects reachable, and preserves the raw
working bytes independently of Git's status, attributes, normalization and filters.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile


class Git:
    def __init__(self, worktree):
        self.worktree = Path(worktree).resolve()
        self.env = os.environ.copy()
        for key in ("GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES"):
            self.env.pop(key, None)
        self.env["GIT_OPTIONAL_LOCKS"] = "0"

    def run(self, *args, index=None, data=None, output=subprocess.PIPE, check=True):
        env = self.env
        if index is not None:
            env = dict(env, GIT_INDEX_FILE=str(index))
        return subprocess.run(
            ["git", "-C", self.worktree, "-c", "core.fsync=all",
             "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", *args],
            env=env, input=data, stdout=output, check=check,
        )

    def read(self, *args, index=None, data=None):
        return self.run(*args, index=index, data=data).stdout

    def oid(self, *args, index=None, data=None):
        return self.read(*args, index=index, data=data).strip().decode("ascii")

    def index_path(self):
        return self.git_path("index")

    def git_path(self, name):
        return Path(os.fsdecode(self.read(
            "rev-parse", "--path-format=absolute", "--git-path", name,
        ).rstrip(b"\n")))

    def status(self):
        return self.read("status", "--porcelain=v1", "-z", "--untracked-files=all",
                         "--no-renames", "--ignore-submodules=none")


def path_parts(name):
    parts = name.split("/")
    if any(part.casefold() in ("", ".", "..", ".git") for part in parts):
        raise ValueError(f"unsafe or nested Git path: {name!r}")
    return parts


def entry(root, name):
    """Read a path without traversing a symlink in any parent."""
    parts = path_parts(name)
    path = root
    try:
        for part in parts[:-1]:
            path /= part
            if not stat.S_ISDIR(path.lstat().st_mode):
                return None
        path /= parts[-1]
        return path, path.lstat().st_mode
    except FileNotFoundError:
        return None


def git_path_present(git, name):
    return os.path.lexists(git.git_path(name))


def last_used(git):
    """Include Git operations and the latest modification of local changes."""
    timestamps = [p.stat().st_mtime for p in (git.index_path(), git.git_path("logs/HEAD"))
                  if p.exists()]
    paths = {os.fsdecode(name) for name in git.read("ls-files", "-z", "--cached", "--others",
                                                   "--exclude-standard").split(b"\0") if name}
    paths.update(os.fsdecode(row[3:]) for row in git.status().split(b"\0") if row)
    for name in paths:
        name = name.rstrip("/")
        item = entry(git.worktree, name)
        while item is None and "/" in name:
            name = name.rsplit("/", 1)[0]
            item = entry(git.worktree, name)
        path = item[0] if item else git.worktree
        timestamps.append(path.lstat().st_mtime)
    return max(timestamps, default=0)


def tree_entry(mode, kind, oid, name):
    return f"{mode} {kind} {oid}\t{name}".encode("ascii") + b"\0"


def put_blob(git, data):
    return git.oid("hash-object", "-w", "--stdin", data=data)


def resolve_undo_tree(git, index):
    """Keep the conflict stages referenced by the index's resolve-undo extension."""
    blobs = set()
    for row in filter(None, git.read("ls-files", "--resolve-undo", "-z", index=index).split(b"\0")):
        mode, oid, _ = row.split(b"\t", 1)[0].split()
        if mode == b"160000":
            raise ValueError("resolve-undo contains a submodule that needs its own custody")
        blobs.add(oid.decode("ascii"))
    if not blobs:
        return None
    # mktree also verifies that every referenced blob exists and has the expected type.
    entries = b"".join(tree_entry("100644", "blob", oid, oid) for oid in sorted(blobs))
    result = git.run("mktree", "-z", data=entries, check=False)
    if result.returncode:
        raise ValueError("resolve-undo objects could not be kept in custody")
    return result.stdout.strip().decode("ascii")


def raw_file_oid(path, algorithm):
    with path.open("rb") as stream:
        digest = hashlib.new(algorithm)
        digest.update(f"blob {os.fstat(stream.fileno()).st_size}\0".encode("ascii"))
        for block in iter(lambda: stream.read(262144), b""):
            digest.update(block)
    return digest.hexdigest()


def require_visible_work(git):
    for marker in ("index.lock", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD",
                   "rebase-merge", "rebase-apply", "sequencer", "BISECT_START"):
        if git_path_present(git, marker):
            raise ValueError(f"Git operation in progress ({marker})")
    if any(line[:1] == b"S" or line[:1].islower()
           for line in git.read("ls-files", "-v", "-z").split(b"\0")):
        raise ValueError("the index hides paths from worktree status")
    if git.read("ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"):
        raise ValueError("ignored local data may need custody; leaving this copy intact")


def verify_clean_copy(git, revision):
    """Refuse to release a detached checkout with any local-only file bytes."""
    require_visible_work(git)
    if (git.run("symbolic-ref", "--quiet", "HEAD", check=False).returncode != 1
            or git.oid("rev-parse", "--verify", "HEAD^{commit}") != revision
            or git.status() or git.read("ls-files", "--resolve-undo", "-z")):
        raise ValueError("checkout is not a clean detached copy of the delivery")
    # Status can be clean after normalization or a clean filter. Compare raw
    # contents too, without writing blobs or letting filters hide local edits.
    algorithm = git.oid("rev-parse", "--show-object-format")
    for row in filter(None, git.read("ls-tree", "-r", "-z", revision).split(b"\0")):
        fields, name = row.split(b"\t", 1)
        mode, kind, oid = fields.split()
        item = entry(git.worktree, os.fsdecode(name))
        if not item or kind != b"blob":
            raise ValueError("unavailable path or submodule in delivery checkout")
        path, actual = item
        if stat.S_ISREG(actual) and mode in (b"100644", b"100755"):
            digest = raw_file_oid(path, algorithm)
        elif stat.S_ISLNK(actual) and mode == b"120000":
            target = os.fsencode(os.readlink(path))
            digest = hashlib.new(algorithm, f"blob {len(target)}\0".encode("ascii") + target).hexdigest()
        else:
            raise ValueError("unexpected file type in delivery checkout")
        if digest != oid.decode("ascii"):
            raise ValueError("working bytes differ from the delivered object")


def snapshot(git, saved_branch=None, version=None):
    require_visible_work(git)
    head = git.oid("rev-parse", "--verify", "HEAD^{commit}")
    if saved_branch is None:
        branch = git.run("symbolic-ref", "--quiet", "HEAD", check=False)
        if branch.returncode not in (0, 1):
            branch.check_returncode()
        saved_branch = os.fsdecode(branch.stdout.rstrip(b"\n"))
    with tempfile.TemporaryDirectory(prefix="fm-custody-index.") as temp:
        index = Path(temp) / "index"
        source = git.index_path()
        if source.exists():
            index.write_bytes(source.read_bytes())
        else:
            git.run("read-tree", "--empty", index=index)
        if git.read("rev-parse", "--shared-index-path"):
            git.run("update-index", "--no-split-index", index=index)
        raw_index = put_blob(git, index.read_bytes())
        undo = resolve_undo_tree(git, index)
        staged = git.oid("write-tree", index=index)
    if version is None:
        version = 3 if undo else 2

    names, known_blobs, submodules = set(), set(), set()
    for oid_field, listing in ((1, git.read("ls-files", "--stage", "-z")),
                               (2, git.read("ls-tree", "-r", "-z", head))):
        for row in filter(None, listing.split(b"\0")):
            fields, raw_name = row.split(b"\t", 1)
            name = os.fsdecode(raw_name)
            fields = fields.split()
            mode, oid = fields[0], fields[oid_field]
            if mode == b"160000":
                submodules.add(name)
            else:
                names.add(name)
                known_blobs.add(oid.decode("ascii"))
    changed = {os.fsdecode(row[3:]) for row in git.status().split(b"\0") if row}
    if submodules & changed or any(os.path.lexists(git.worktree / name / ".git") for name in submodules):
        raise ValueError("an initialized or changed submodule needs its own custody")
    paths = names | changed if version >= 2 else changed
    algorithm = git.oid("rev-parse", "--show-object-format")

    files = []
    content = []
    for name in sorted(paths):
        item = entry(git.worktree, name)
        if item is None or stat.S_ISDIR(item[1]):
            files.append([name, "absent", 0])
            continue
        path, mode = item
        if stat.S_ISLNK(mode):
            oid = put_blob(git, os.fsencode(os.readlink(path)))
            kind = "link"
        elif stat.S_ISREG(mode):
            oid = raw_file_oid(path, algorithm)
            if oid not in known_blobs:
                oid = git.oid("hash-object", "-w", "--no-filters", "--", path)
            kind = "file"
        else:
            raise ValueError(f"unsupported path type: {name!r}")
        content.append(tree_entry("100644", "blob", oid, f"file-{len(files)}"))
        files.append([name, kind, mode & 0o777])

    manifest = json.dumps({
        "version": version, "branch": saved_branch, "files": files,
    }).encode("ascii")
    index_entries = [
        tree_entry("100644", "blob", put_blob(git, manifest), "manifest"),
        tree_entry("100644", "blob", raw_index, "index"),
        # intent-to-add points to the empty blob, which write-tree omits.
        tree_entry("100644", "blob", put_blob(git, b""), "intent-to-add"),
        tree_entry("040000", "tree", staged, "staged"),
    ]
    if version >= 3 and undo:
        index_entries.append(tree_entry("040000", "tree", undo, "resolve-undo"))
    tree = git.oid("mktree", "-z", data=b"".join(index_entries + content))
    return head, tree


def archive(git, ref):
    git.run("check-ref-format", ref)
    if not ref.startswith("refs/firstmate/archive/"):
        raise ValueError("archive requires a Firstmate custody reference")
    head, tree = snapshot(git)
    oid = git.oid("-c", "user.name=Firstmate", "-c", "user.email=firstmate@local",
                  "commit-tree", tree, "-p", head, "-m", "Preserve worktree custody")
    git.run("update-ref", ref, oid, "0" * len(oid))
    print(oid)


def verify(git, oid, allow_detached=False):
    branch = None
    if allow_detached and git.run("symbolic-ref", "--quiet", "HEAD", check=False).returncode == 1:
        branch = json.loads(git.read("cat-file", "blob", f"{oid}:manifest"))["branch"]
    head, tree = snapshot(git, saved_branch=branch)
    if (head, tree) != (git.oid("rev-parse", f"{oid}^"),
                        git.oid("rev-parse", f"{oid}^{{tree}}")):
        raise ValueError("the worktree or index changed since capture")


def return_progress(git, oid):
    """An interrupted checkout may detach HEAD, but any data change needs custody."""
    verify(git, oid, allow_detached=True)


def detach(git, oid):
    head = git.oid("rev-parse", f"{oid}^")
    if git.oid("rev-parse", "HEAD") != head:
        raise ValueError("HEAD changed before return")
    branch = git.run("symbolic-ref", "--quiet", "HEAD", check=False)
    if branch.returncode == 0:
        git.run("checkout", "--quiet", "--detach", "--no-overwrite-ignore", head)
    elif branch.returncode != 1:
        branch.check_returncode()


def restore_index_paths(git, oid):
    index = git.index_path()
    oid = git.oid("rev-parse", "--verify", f"{oid}^{{commit}}")
    return index, index.with_name("index.lock"), index.with_name(f"fm-custody-index-{oid}")


def recover_index_lock(git, oid):
    """Retire an interrupted restore's lock, using its durable inode receipt."""
    _, lock, prepared = restore_index_paths(git, oid)
    if not os.path.lexists(prepared):
        return
    receipt = prepared.lstat()
    if not stat.S_ISREG(receipt.st_mode):
        raise ValueError("unsafe prepared archive index")
    if os.path.lexists(lock) and os.path.samestat(receipt, lock.lstat()):
        lock.unlink()
    prepared.unlink()


def install_index(git, oid):
    index, lock, prepared = restore_index_paths(git, oid)
    directory = os.open(index.parent, os.O_RDONLY)
    try:
        with prepared.open("xb") as output:
            try:
                git.run("cat-file", "blob", f"{oid}:index", output=output)
                output.flush()
                os.fsync(output.fileno())
                # The second hard link proves who owns the standard Git lock
                # even if the restoring process dies before rename.
                os.link(prepared, lock)
                os.fsync(directory)
                lock.replace(index)
                os.fsync(directory)
            finally:
                recover_index_lock(git, oid)
    finally:
        os.close(directory)


def restore(git, oid):
    manifest = json.loads(git.read("cat-file", "blob", f"{oid}:manifest"))
    version = manifest["version"]
    if version not in (1, 2, 3):
        raise ValueError("unsupported custody record version")
    # Older records can be restored while their unlinked index objects still exist.
    # Check before changing the destination, including for a legacy record.
    with tempfile.TemporaryDirectory(prefix="fm-custody-index.") as temp:
        index = Path(temp) / "index"
        index.write_bytes(git.read("cat-file", "blob", f"{oid}:index"))
        undo = resolve_undo_tree(git, index)
    if version == 3:
        linked = git.oid("rev-parse", "--verify", f"{oid}:resolve-undo")
        if undo != linked:
            raise ValueError("the archive's resolve-undo tree does not match the saved index")
    files = manifest["files"]
    leaves = {name for name, kind, _ in files if kind != "absent"}
    for name, kind, mode in files:
        parts = path_parts(name)
        if kind != "absent" and any("/".join(parts[:i]) in leaves for i in range(1, len(parts))):
            raise ValueError("a custody record leaf is also another entry's parent")
        if kind not in ("absent", "link", "file") or not 0 <= mode <= 0o777:
            raise ValueError("invalid custody record entry")
    if git.status():
        raise ValueError("the replacement worktree already has Git-visible changes")
    if git.read("ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"):
        raise ValueError("the replacement worktree contains ignored local data")
    head = git.oid("rev-parse", f"{oid}^{{commit}}^")
    fold_case = git.run("config", "--bool", "--get", "core.ignoreCase", check=False)
    if fold_case.stdout.strip() == b"true":
        names = set(leaves)
        names.update(os.fsdecode(name) for name in git.read("ls-tree", "-r", "--name-only", "-z", head).split(b"\0") if name)
        spellings = {}
        for name in names:
            parts = path_parts(name)
            for i in range(1, len(parts) + 1):
                spelling = "/".join(parts[:i])
                if spellings.setdefault(spelling.casefold(), spelling) != spelling:
                    raise ValueError("archived names collide in the replacement worktree")
    branch = manifest["branch"]
    if branch and not branch.startswith("refs/heads/"):
        raise ValueError("invalid archived task branch")
    branch_tip = git.run("rev-parse", "--verify", "--quiet", branch, check=False) if branch else None
    existing = git.read("worktree", "list", "--porcelain", "-z").split(b"\0")
    if branch_tip and branch_tip.returncode == 0 and branch_tip.stdout.strip().decode() == head \
            and b"branch " + os.fsencode(branch) not in existing:
        git.run("checkout", "--quiet", "--no-overwrite-ignore", branch.removeprefix("refs/heads/"))
        if git.oid("rev-parse", "HEAD") != head:
            raise ValueError("the task branch moved during restore")
    else:
        git.run("checkout", "--quiet", "--no-overwrite-ignore", "--detach", head)

    archive_blobs = {}
    for row in filter(None, git.read("ls-tree", "-z", oid).split(b"\0")):
        fields, name = row.split(b"\t", 1)
        archive_blobs[name] = fields.split()[2].decode("ascii")
    algorithm = git.oid("rev-parse", "--show-object-format")
    changes = []
    for i, (name, kind, mode) in enumerate(files):
        item = entry(git.worktree, name)
        if kind == "file" and item and stat.S_ISREG(item[1]) and item[1] & 0o777 == mode:
            blob = archive_blobs[f"file-{i}".encode()]
            if raw_file_oid(item[0], algorithm) == blob:
                continue
        changes.append((i, name, kind, mode))

    # A deleted file can be replaced by a directory (and vice versa). Remove
    # old leaf entries first. A nonempty directory can contain ignored files
    # seeded by Treehouse. Refuse to overwrite such files.
    for _, name, kind, _ in sorted(changes, key=lambda record: -record[1].count("/")):
        item = entry(git.worktree, name)
        if item is None:
            continue
        path, mode = item
        if stat.S_ISDIR(mode):
            if kind != "absent":
                path.rmdir()
        else:
            path.unlink()

    for i, name, kind, mode in changes:
        if kind == "absent":
            continue
        path = git.worktree / name
        parent = git.worktree
        for part in path_parts(name)[:-1]:
            parent /= part
            parent.mkdir(exist_ok=True)
            if not stat.S_ISDIR(parent.lstat().st_mode):
                raise ValueError(f"unsafe replacement path parent: {parent}")
        blob = f"{oid}:file-{i}"
        if kind == "link":
            path.symlink_to(os.fsdecode(git.read("cat-file", "blob", blob)))
        else:
            with path.open("xb") as output:
                git.run("cat-file", "blob", blob, output=output)
            path.chmod(mode)

    # The saved index is standalone, even when the original used split index.
    install_index(git, oid)
    restored_head, restored_tree = snapshot(git, saved_branch=branch, version=version)
    if restored_head != head or restored_tree != git.oid("rev-parse", f"{oid}^{{tree}}"):
        raise ValueError("restored files or index do not match the archive")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    operations = {"archive": archive, "verify": verify, "return-progress": return_progress,
                  "detach": detach, "restore": restore, "recover-index-lock": recover_index_lock,
                  "verify-clean-copy": verify_clean_copy}
    parser.add_argument("operation", choices=operations)
    parser.add_argument("worktree")
    parser.add_argument("reference")
    args = parser.parse_args()
    try:
        git = Git(args.worktree)
        operations[args.operation](git, args.reference)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"worktree custody: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
