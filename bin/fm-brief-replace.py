#!/usr/bin/env python3
"""Atomically fill one placeholder in an editable Firstmate brief."""

import fcntl
import os
from pathlib import Path
import stat
import sys
import tempfile


def regular(path):
    stream = os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")
    if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
        stream.close()
        raise ValueError("expected a regular file")
    return stream


def signature(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def fill(brief, placeholder, replacement):
    with regular(brief) as target:
        fcntl.flock(target, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before = os.fstat(target.fileno())
        if before.st_nlink != 1:
            raise ValueError("the brief has other links and may already be pinned")
        original = target.read()
        needle = os.fsencode(placeholder)
        if not needle or original.count(needle) != 1:
            raise ValueError("the placeholder must appear exactly once in the brief")
        with regular(replacement) as source:
            start = os.fstat(source.fileno())
            value = source.read()
            if not value.strip():
                raise ValueError("the replacement is empty")
            if signature(start) != signature(os.fstat(source.fileno())):
                raise ValueError("the replacement changed while reading it")
            if os.path.samestat(before, start):
                if original.strip() == needle:
                    return
                raise ValueError("use a separate replacement file to avoid duplicating the scaffold")

        fd, name = tempfile.mkstemp(prefix=".brief-", dir=brief.parent)
        try:
            with os.fdopen(fd, "wb") as output:
                output.write(original.replace(needle, value, 1))
                output.flush()
                os.fchmod(output.fileno(), before.st_mode & 0o777)
                os.fsync(output.fileno())
            target.seek(0)
            if target.read() != original or signature(brief.lstat()) != signature(before):
                raise ValueError("the brief changed during preparation, retry with the latest copy")
            os.replace(name, brief)
        finally:
            Path(name).unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        fill(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
    except (IndexError, OSError, ValueError) as error:
        sys.exit(f"fm-brief: {error}")
