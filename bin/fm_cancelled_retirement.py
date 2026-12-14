"""Validate and retain the record of a cancelled scout, under teardown's locks."""
import datetime as dt
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

from fm_delivery import read_presentation
from fm_work_lock import acquire


GENERATION = re.compile(r's([0-9]+)\.[0-9]+\.[0-9]+')
JOURNALS = ('parked', 'control-relaunch', 'control-relaunch.meta-prior',
            'control-relaunch.brief-prior', 'control-relaunch.note')


def file_bytes(path):
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError(f'unsafe record {path}')
            return stream.read()
    except FileNotFoundError:
        return None


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_status(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError(f'unsafe status archive {path}')
        os.fsync(fd)
    finally:
        os.close(fd)
    sync_directory(path.parent)


def directory(path, create=False):
    if create:
        try:
            path.mkdir(mode=0o700)
            sync_directory(path.parent)
        except FileExistsError:
            pass
    if path.is_symlink() or not path.is_dir():
        raise ValueError(f'unsafe or missing archive directory {path}')
    return path


def retain(path, contents):
    prior = file_bytes(path)
    if prior is not None:
        if prior != contents:
            raise ValueError(f'conflicting archive record {path}')
        return
    fd, name = tempfile.mkstemp(dir=path.parent, prefix='.retirement-')
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(contents)
            stream.flush()
            os.fsync(stream.fileno())
        # The work and metadata locks exclude other publishers of this path.
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)
    sync_directory(path.parent)


def cancellation(home, data, task, generation):
    declaration = read_presentation(home, task, data, declaration_only=True)
    closure = declaration['presentation'].get('closure')
    if not closure:
        raise ValueError('no verified native cancellation')
    if generation:
        match = GENERATION.fullmatch(generation)
        closed = dt.datetime.strptime(closure['at'], '%Y-%m-%dT%H:%M:%SZ').replace(tzinfo=dt.timezone.utc)
        if not match or int(match[1]) > closed.timestamp():
            raise ValueError('cancellation does not cover this spawn generation')
    return closure


def identity(home, state, task, generation, closure):
    return dict(schema='fm-cancelled-retirement.v1', home=str(home), state=str(state),
                task=task, spawn_gen=generation, closure=closure)


def encoded(record):
    return (json.dumps(record, sort_keys=True) + '\n').encode()


def prepare(root, state, task, record):
    archive = directory(directory(root, create=True) / record['spawn_gen'], create=True)
    retain(archive / 'intent.json', encoded(record))
    meta = file_bytes(state / f'{task}.meta')
    if meta is None:
        raise ValueError('task metadata disappeared')
    retain(archive / 'task.meta', meta)
    for name in JOURNALS:
        contents = file_bytes(state / f'{task}.{name}')
        if contents is not None:
            retain(archive / name, contents)
    print(archive)


def finish(root, state, task, record):
    archive = directory(directory(root) / record['spawn_gen'])
    if file_bytes(archive / 'intent.json') != encoded(record):
        raise ValueError('retirement intent changed')
    history = state / 'steering-history' / f'{task}.inbox'
    if history.exists() or history.is_symlink():
        directory(history.parent)
        directory(history)
        handled = history / 'handled'
        if handled.exists() or handled.is_symlink():
            sync_directory(directory(handled))
        sync_directory(history)
        sync_directory(history.parent)
    for name in JOURNALS:
        active = state / f'{task}.{name}'
        contents = file_bytes(active)
        if contents is not None:
            if file_bytes(archive / name) != contents:
                raise ValueError(f'journal changed during retirement: {active}')
            active.unlink()
    sync_directory(state)
    retain(archive / 'receipt.json', encoded(record))


def repeat(root, home, state, task, closure):
    matches = []
    for archive in directory(root).iterdir():
        if not GENERATION.fullmatch(archive.name):
            continue
        directory(archive)
        if file_bytes(archive / 'receipt.json') == encoded(identity(home, state, task, archive.name, closure)):
            if not file_bytes(archive / 'task.meta'):
                raise ValueError('retirement receipt has no retained metadata')
            matches.append(archive)
    if len(matches) != 1:
        raise ValueError('no unique matching retirement receipt')
    for name in ('status', 'inbox', *JOURNALS):
        path = state / f'{task}.{name}'
        if path.exists() or path.is_symlink():
            raise ValueError(f'new live record at {path}')
    print(matches[0] / 'receipt.json')


def main():
    verb, data, *args = sys.argv[1:]
    if verb == 'sync-status':
        sync_status(Path(data))
        return
    if verb == 'lock':
        # The shell owns this open file description until its EXIT trap.
        # acquire verifies its inode and takes the native lock without waiting.
        os.close(acquire(data, wait_seconds=0))
        return
    home, state, task, generation = args
    home = Path(home).resolve(strict=True)
    state = Path(state).resolve(strict=True)
    closure = cancellation(home, data, task, generation)
    if verb == 'verify':
        print(closure['reason'])
        return
    root = directory(Path(data) / task) / 'cancelled-retirement'
    record = identity(home, state, task, generation, closure)
    if verb == 'prepare':
        prepare(root, state, task, record)
    elif verb == 'finish':
        finish(root, state, task, record)
    elif verb == 'repeat':
        repeat(root, home, state, task, closure)
    else:
        raise ValueError('unknown retirement operation')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f'REFUSED: cancelled retirement: {error}')
