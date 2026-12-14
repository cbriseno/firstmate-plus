"""Local configuration and factory ownership for fm-config-defaults.py."""

import errno
import fcntl
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


NAME = re.compile(r"[a-z0-9][a-z0-9._-]*")
SHA256 = re.compile(r"[a-f0-9]{64}")


def warn(subject, reason):
    print(f"FACTORY_DEFAULTS: {subject}: {reason}", file=sys.stderr)


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def read_file(path, *, max_bytes=None, single_link=False):
    """Return bytes and identity, or None for proven absence."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        try:
            path.lstat()
        except FileNotFoundError:
            return None
        raise OSError(f"{path}: configuration target is missing") from None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or not info.st_mode & 0o444:
            raise OSError(f"{path}: expected a readable regular file")
        if single_link and info.st_nlink != 1:
            raise OSError("expected a single-link file")
        data = stream.read() if max_bytes is None else stream.read(max_bytes + 1)
        if max_bytes is not None and len(data) > max_bytes:
            raise OSError("file exceeds the byte bound")
        if signature(info) != signature(path.lstat()):
            raise OSError(f"{path}: file changed while being read")
    return data, info


def digest(data):
    return hashlib.sha256(data).hexdigest()


def ensure_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    if not stat.S_ISDIR(path.lstat().st_mode):
        raise OSError("expected a directory")


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    except OSError as error:
        if error.errno not in (errno.EINVAL, errno.ENOTSUP, errno.EBADF):
            raise
    finally:
        os.close(fd)


def write_new(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())


def inheritance_receipt(config, name):
    return config / f".fm-inherit-{name}.generation"


def valid_digest(value):
    return value is None or (isinstance(value, str) and SHA256.fullmatch(value))


def read_inheritance_receipt(path):
    try:
        record = read_file(path, max_bytes=1048576, single_link=True)
    except OSError:
        raise OSError("cannot read safe inheritance receipt") from None
    if record is None:
        return {}
    content, _ = record
    try:
        if not content.startswith(b"{"):
            generation, size, checksum, command = content.decode("ascii").splitlines()
            checksum = checksum.lower()
            if (not generation.isdecimal() or not size.isdecimal() or not SHA256.fullmatch(checksum)
                    or command not in ("put", "absent")):
                raise ValueError
            owned = checksum if command == "put" else None
            return {"remote": [int(generation), owned], "owned": owned}
        receipt = json.loads(content)
        if not isinstance(receipt, dict) or receipt.keys() - {"remote", "owned", "pending", "divergence"}:
            raise ValueError
        if not valid_digest(receipt.get("owned")):
            raise ValueError
        if "pending" in receipt:
            checksum, device, inode = receipt["pending"]
            if not valid_digest(checksum) or not all(
                type(value) is int and value >= 0 for value in (device, inode)
            ):
                raise ValueError
        if "remote" in receipt:
            generation, checksum = receipt["remote"]
            if type(generation) is not int or generation < 1 or not valid_digest(checksum):
                raise ValueError
        if "divergence" in receipt:
            desired, existing = receipt["divergence"]
            if not valid_digest(desired) or not valid_digest(existing):
                raise ValueError
        return receipt
    except (ValueError, TypeError, RecursionError):
        raise OSError("malformed inheritance receipt") from None


def write_inheritance_receipt(path, receipt):
    candidate = path.with_suffix(".next")
    candidate.unlink(missing_ok=True)
    write_new(candidate, (json.dumps(receipt, sort_keys=True) + "\n").encode("ascii"))
    candidate.replace(path)
    sync_dir(path.parent)


def read_journal(path):
    record = read_file(path)
    if record is None:
        return {}, None
    try:
        data = json.loads(record[0])
        managed = data["managed"]
        pending = data["pending"]
        if (data["version"] != 1
                or not all(NAME.fullmatch(name) and SHA256.fullmatch(sha)
                           for name, sha in managed.items())
                or (pending is not None
                    and not (NAME.fullmatch(pending["name"]) and SHA256.fullmatch(pending["sha256"])))):
            raise ValueError
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise OSError("invalid ownership journal") from error
    return managed, pending


def write_journal(work, managed, pending=None):
    data = {"version": 1, "managed": managed, "pending": pending}
    candidate = work / "journal.next"
    candidate.unlink(missing_ok=True)
    write_new(candidate, (json.dumps(data, sort_keys=True) + "\n").encode())
    os.replace(candidate, work / "journal.json")
    sync_dir(work)


def pending_was_published(config, work, pending):
    local = read_file(config / pending["name"])
    try:
        staged = (work / "payload").lstat()
    except FileNotFoundError:
        return False
    return (local is not None and os.path.samestat(local[1], staged)
            and digest(local[0]) == pending["sha256"])


def recover(config, work, managed, pending):
    if pending is not None:
        try:
            published = pending_was_published(config, work, pending)
        except OSError:
            warn(f"config/{pending['name']}", "could not verify interrupted publication")
            published = False
        if published:
            # The staged inode survived the interruption and proves publication.
            sync_dir(config)
            managed[pending["name"]] = pending["sha256"]
        write_journal(work, managed)
    for name in ("payload", "replacement", "journal.next"):
        (work / name).unlink(missing_ok=True)


def publish(config, work, managed, name, data, sha, local):
    destination = config / name
    staged = work / "payload"
    write_new(staged, data)
    write_journal(work, managed, {"name": name, "sha256": sha})

    try:
        if local is None:
            # An exclusive link cannot replace a concurrently created preference.
            os.link(staged, destination)
        else:
            replacement = work / "replacement"
            os.link(staged, replacement)
            if signature(destination.lstat()) != signature(local[1]):
                raise OSError("local file changed before publication")
            os.replace(replacement, destination)
    except OSError:
        recover(config, work, managed, {"name": name, "sha256": sha})
        raise

    sync_dir(config)
    managed[name] = sha
    write_journal(work, managed)
    staged.unlink()


@contextmanager
def config_ownership(config):
    ensure_dir(config)
    work = config / ".fm-defaults"
    ensure_dir(work)
    fd = os.open(work / "lock", os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_RDWR, 0o600)
    with os.fdopen(fd, "rb") as lock:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise OSError("expected a single-link regular ownership lock")
        fcntl.flock(lock, fcntl.LOCK_EX)
        managed, pending = read_journal(work / "journal.json")
        recover(config, work, managed, pending)
        yield work, managed


def apply(bundle, config):
    try:
        settings = sorted(bundle.iterdir())
    except FileNotFoundError:
        return 0
    if not settings:
        return 0

    with config_ownership(config) as (work, managed):
        failed = False
        for setting in settings:
            name = setting.name
            if not NAME.fullmatch(name):
                warn("bundle", "invalid setting name")
                failed = True
                continue
            try:
                source = read_file(setting)
                if source is None:
                    raise OSError("bundled file is missing")
            except OSError:
                warn(f"defaults/config/{name}", "cannot read bundled file")
                failed = True
                continue
            try:
                inheritance_receipt(config, name).lstat()
                continue  # A secondmate's inheritance owns reconciliation.
            except FileNotFoundError:
                pass
            try:
                local = read_file(config / name)
            except OSError:
                warn(f"config/{name}", "cannot read local file; keeping it")
                failed = True
                continue

            data = source[0]
            sha = digest(data)
            if local is not None:
                local_sha = digest(local[0])
                if local_sha == sha:
                    continue
                if managed.get(name) != local_sha:
                    warn(f"config/{name}", "local value differs from factory default; keeping it")
                    continue
            publish(config, work, managed, name, data, sha, local)
    return int(failed)


def replaceable(config, name):
    local = read_file(config / name)
    if local is None:
        return True
    work = config / ".fm-defaults"
    if not stat.S_ISDIR(work.lstat().st_mode):
        return False
    managed, _ = read_journal(work / "journal.json")
    return managed.get(name) == digest(local[0])


def preference_version(record):
    return "absent" if record is None else digest(record[0])


def managed_preferences(config):
    """Read the factory provenance without applying defaults or changing files."""
    work = config / ".fm-defaults"
    try:
        if not stat.S_ISDIR(work.lstat().st_mode):
            raise OSError(f"{work}: expected a directory")
    except FileNotFoundError:
        return {}
    managed, pending = read_journal(work / "journal.json")
    if pending is not None and pending_was_published(config, work, pending):
        managed[pending["name"]] = pending["sha256"]
    return managed


def release_preference_ownership(config, work, managed, name):
    path = inheritance_receipt(config, name)
    receipt = read_inheritance_receipt(path)
    if "owned" in receipt or "pending" in receipt:
        # Keep the remote generation guard even for an explicit local override.
        receipt.pop("owned", None)
        receipt.pop("pending", None)
        write_inheritance_receipt(path, receipt)
    if name in managed:
        del managed[name]
        write_journal(work, managed)


def write_preference(config, name, expected, data):
    """Install an explicit preference under the shared publication lock."""
    path = config / name
    with config_ownership(config) as (work, managed):
        previous = read_file(path)
        if preference_version(previous) != expected:
            raise ValueError(f"{path}: preference changed since inspection")
        if previous is None or previous[0] != data:
            with tempfile.NamedTemporaryFile(dir=config, prefix=".fm-config-", delete=False) as stream:
                staged = Path(stream.name)
                try:
                    with stream:
                        stream.write(data)
                        if previous is not None:
                            os.fchmod(stream.fileno(), stat.S_IMODE(previous[1].st_mode))
                        stream.flush()
                        os.fsync(stream.fileno())
                    # Retire the old claims first. An interrupted edit then
                    # leaves the existing preference protected from sync.
                    release_preference_ownership(config, work, managed, name)
                    if previous is None:
                        # Never replace a preference created after the read.
                        os.link(staged, path)
                    else:
                        if signature(path.lstat()) != signature(previous[1]):
                            raise ValueError(f"{path}: preference changed since inspection")
                        os.replace(staged, path)
                    sync_dir(config)
                finally:
                    staged.unlink(missing_ok=True)
        else:
            release_preference_ownership(config, work, managed, name)
