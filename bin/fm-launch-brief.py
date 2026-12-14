#!/usr/bin/env python3
"""Pin and read the immutable launch briefs used by fm-operational-input.sh."""

import hashlib
import os
from pathlib import Path
import re
import stat
import sys


def read_regular(directory, name):
    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        with os.fdopen(os.open(name, flags, dir_fd=directory_fd), "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("expected a regular brief")
            return stream.read()
    finally:
        os.close(directory_fd)


def brief_key(state, directory, body):
    digest = hashlib.sha256()
    for path in (state, directory):
        digest.update(os.fsencode(path.resolve(strict=True)))
        digest.update(b"\0")
    digest.update(body)
    return digest.hexdigest()


def pin(state, directory, source, body):
    key = brief_key(state, directory, body)
    name = f"launch-brief.{key}.md"
    try:
        os.link(source, directory / name, follow_symlinks=False)
    except FileExistsError:
        if read_regular(directory, name) != body:
            raise ValueError("existing immutable brief does not match its key")
    return key


def publish(state, directory, draft):
    latest = directory / "launch-brief.md"
    body = read_regular(directory, draft)
    if not body:
        raise ValueError("empty launch brief")
    # Keep a pre-upgrade copy even when nothing proves that it was delivered.
    # When latest already points to a pinned inode, pin() reuses that file.
    try:
        prior = read_regular(directory, latest.name)
    except FileNotFoundError:
        pass
    else:
        pin(state, directory, latest, prior)
    source = directory / draft
    source.chmod(0o400)
    key = pin(state, directory, source, body)
    # Publish the familiar latest view without another copy or a window with
    # no latest view. The reference always resolves by key, never via latest.
    pinned = directory / f"launch-brief.{key}.md"
    pinned.chmod(0o400)
    if not source.samefile(pinned):
        source.unlink()
        os.link(pinned, source, follow_symlinks=False)
    os.replace(source, latest)
    # POSIX rename is a no-op if both names already refer to the same inode.
    source.unlink(missing_ok=True)
    print(key)


def main(operation, state_arg, data_arg, task, value):
    if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*", task):
        raise ValueError("invalid task id")
    state = Path(state_arg)
    directory = Path(data_arg) / task
    if operation == "pin" and re.fullmatch(r"\.launch-brief\.[A-Za-z0-9]+", value):
        publish(state, directory, value)
    elif operation == "open" and re.fullmatch(r"[0-9a-f]{64}", value):
        body = read_regular(directory, f"launch-brief.{value}.md")
        if not body or brief_key(state, directory, body) != value:
            raise ValueError("launch brief does not match its reference")
        sys.stdout.buffer.write(body)
    else:
        raise ValueError("invalid launch brief operation or key")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, TypeError, ValueError):
        sys.exit(1)
