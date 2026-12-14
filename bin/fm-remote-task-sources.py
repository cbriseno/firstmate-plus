#!/usr/bin/env python3
"""Copy one explicitly reviewed text batch to an existing remote task."""

import argparse
import base64
from contextlib import contextmanager
import hashlib
import html
import json
import os
from pathlib import Path
import re
from runpy import run_path
import secrets
import stat
import subprocess
import sys
import unicodedata
from urllib.parse import unquote

sys.dont_write_bytecode = True

from fm_work_lock import acquire

BIN = Path(__file__).resolve().parent
# The standalone log filter also runs in fixtures without the full toolbelt.
CREDENTIAL = run_path(str(BIN / 'fm-redact-log.py'))['CREDENTIAL']
FILE_BYTES = 128 * 1024
BATCH_BYTES = 512 * 1024
MAX_FILES = 32
MANIFEST_BYTES = 16 * 1024
# Base64 encoding plus bounded metadata fits the remote job's 1 MiB stdin.
WIRE_BYTES = 768 * 1024
ID = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}')
PART = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}')
EXTENSIONS = {'.md', '.txt', '.csv', '.tsv', '.json', '.jsonl', '.log'}
PRIVATE_NAME = re.compile(
    r'(?:^|[._-])(?:privat[eoas]*|confidential|confidencial|credential[s]?|credencial(?:es)?'
    r'|secret[sao]*|tokens?|passwords?|keyring|transcripts?|sessions?|inbox|outbox)(?:[._-]|$)',
    re.IGNORECASE,
)
# Managed task records and scratch are outside the artifact surface.
MANAGED_NAMES = {
    'brief.md', 'launch-brief.md', 'presentation.json', 'progress-input.json',
    'creation.json', 'acceptance.json', 'work', 'state', 'config', 'handoff',
}
# fm-launch-brief.py keeps immutable editions under these names.
MANAGED_LAUNCH_BRIEF = re.compile(r'launch-brief\.[0-9a-f]{64}\.md', re.IGNORECASE)
PRIVATE_CONTENT = re.compile(
    r'(?im)(?:^[ \t]*|\b(?:visibility|classification|privacy|scope|acceso)["\']?[ \t]*[:=][ \t]*["\']?)'
    r'(?:private|privado|privada|confidential|confidencial|internal only)\b'
    r'|<!--\s*(?:private|privado|confidential)\b'
)
SECRET_CONTENT = re.compile(
    r'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'
    r'|\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}'
    r'|(?:AKIA|ASIA)[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{10,}'
    r'|sk-(?:proj-|ant-)?[A-Za-z0-9_-]{20,})\b'
    r'|(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{10,}'
    r'|\b(?:credentials?|passphrase)["\']?\s*[:=]'
    r'|\b(?i:[a-z][a-z0-9+.-]{0,31})://[^\s/@:]+:[^\s/@]+@',
)
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
READ_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


@contextmanager
def directory(path, parent=None, *, create=False):
    if create:
        try:
            os.mkdir(path, 0o700, dir_fd=parent)
        except FileExistsError:
            pass
    fd = os.open(path, DIRECTORY, dir_fd=parent)
    try:
        yield fd
    finally:
        os.close(fd)


def read_file(path, limit, reason, parent=None):
    fd = os.open(path, READ_FILE, dir_fd=parent)
    with os.fdopen(fd, 'rb') as stream:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1:
            raise ValueError('expected a regular file with exactly one link')
        if before.st_size > limit:
            raise ValueError(reason)
        content = stream.read(limit + 1)
        after = os.fstat(fd)
        if len(content) > limit:
            raise ValueError(reason)
        if (len(content), before.st_mtime_ns, before.st_ctime_ns) != (
                after.st_size, after.st_mtime_ns, after.st_ctime_ns):
            raise ValueError('file changed while it was being read')
        return content


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate JSON field')
    return result


def document(content):
    return json.loads(content.decode('utf-8'), object_pairs_hook=unique_keys)


def fields(value, expected):
    if not isinstance(value, dict) or value.keys() != expected:
        raise ValueError('invalid fields in source transfer')


def identity(value):
    if not isinstance(value, str) or not ID.fullmatch(value) or '..' in value:
        raise ValueError('invalid recipient, task or batch ID')
    return value


def artifact_path(path):
    if not isinstance(path, str) or len(path) > 360:
        raise ValueError('expected a bounded data/<task-id>/... path')
    parts = path.split('/')
    if len(parts) < 3 or parts[0] != 'data' or any(not PART.fullmatch(p) for p in parts[1:]):
        raise ValueError('source must be a plain path within data/<task-id>/')
    identity(parts[1])
    if any(PRIVATE_NAME.search(p) or p.lower() in MANAGED_NAMES
           or MANAGED_LAUNCH_BRIEF.fullmatch(p) for p in parts[1:]):
        raise ValueError('private or managed source path')
    if Path(parts[-1]).suffix.lower() not in EXTENSIONS:
        raise ValueError('source must be a supported text artifact')
    if SECRET_CONTENT.search(path):
        raise ValueError('credential indicator in source path')
    return parts


def reviewed_text(content):
    text = content.decode('utf-8')
    if any(ord(c) < 32 and c not in '\n\r\t' or 127 <= ord(c) <= 159 for c in text):
        raise ValueError('source must contain UTF-8 text without binary controls')
    decoded = re.sub(r'\\u([0-9a-fA-F]{4})', lambda m: chr(int(m[1], 16)), text)
    decoded = unicodedata.normalize('NFKC', html.unescape(unquote(decoded)))
    for view in (text, decoded):
        if PRIVATE_CONTENT.search(view):
            raise ValueError('source is marked private')
        if CREDENTIAL.search(view) or SECRET_CONTENT.search(view):
            raise ValueError('source contains a credential indicator')


def artifact(data, parts):
    fd = os.dup(data)
    try:
        for part in parts[:-1]:
            child = os.open(part, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        return read_file(parts[-1], FILE_BYTES, 'per-file byte limit exceeded', fd)
    finally:
        os.close(fd)


@contextmanager
def data_directory(home):
    override = os.environ.get('FM_DATA_OVERRIDE')
    if override:
        with directory(override) as fd:
            yield fd
    else:
        with directory(home) as parent, directory('data', parent) as fd:
            yield fd


def batch_header(value):
    for key in ('recipient', 'task', 'batch'):
        identity(value[key])
    if not re.fullmatch(r'[a-z0-9][a-z0-9._-]*', value['batch']):
        raise ValueError('batch ID must be lowercase')
    if not isinstance(value['files'], list) or not 1 <= len(value['files']) <= MAX_FILES:
        raise ValueError(f'batch must list 1 to {MAX_FILES} files')


def entries(files, reader):
    total = 0
    result = {}
    names = set()
    for index, entry in enumerate(files, 1):
        try:
            path = entry if isinstance(entry, str) else entry['path']
            parts = artifact_path(path)
            name = parts[-1]
            if name.casefold() in names:
                raise ValueError('duplicate destination filename')
            content = reader(entry, parts[1:])
            if len(content) > FILE_BYTES:
                raise ValueError('per-file byte limit exceeded')
            total += len(content)
            if total > BATCH_BYTES:
                raise ValueError('batch byte limit exceeded')
            reviewed_text(content)
        except (OSError, ValueError, TypeError, KeyError, UnicodeError) as exc:
            if isinstance(exc, UnicodeError):
                reason = 'source must contain UTF-8 text'
            else:
                reason = exc.strerror if isinstance(exc, OSError) else exc
            raise ValueError(f'file #{index}: {reason}') from exc
        names.add(name.casefold())
        result[name] = (path, content)
    return result


def send(home, path):
    batch = document(read_file(path, MANIFEST_BYTES, 'manifest byte limit exceeded'))
    fields(batch, {'recipient', 'task', 'batch', 'files'})
    batch_header(batch)
    if not all(isinstance(item, str) for item in batch['files']):
        raise ValueError('manifest files must be path strings')
    with data_directory(home) as data:
        files = entries(batch['files'], lambda _, parts: artifact(data, parts))
    batch['files'] = [dict(path=path, content=base64.b64encode(content).decode('ascii'))
                      for path, content in files.values()]
    payload = json.dumps(batch, separators=(',', ':')).encode('ascii')
    if len(payload) > WIRE_BYTES:
        raise ValueError('transfer exceeds the wire byte limit')
    return subprocess.run(
        [str(BIN / 'fm-on.sh'), '--stdin', batch['recipient'], 'fm-remote-file.sh',
         'receive-task-sources', batch['recipient'], batch['task'], hashlib.sha256(payload).hexdigest()],
        input=payload,
    ).returncode


def wire_content(entry, _parts):
    fields(entry, {'path', 'content'})
    if not isinstance(entry['content'], str):
        raise ValueError('invalid file payload')
    return base64.b64decode(entry['content'], validate=True)


def require_task(home, task, lock):
    result = subprocess.run(
        [str(BIN / 'fm-tasks-axi.sh'), 'work', 'resolve', '--ref', f'task:{task}'],
        capture_output=True, env=dict(os.environ, FM_HOME=str(home), FM_WORK_OWNER_FD=str(lock)),
        pass_fds=(lock,),
    )
    if result.returncode:
        raise ValueError('could not verify the destination task in its backlog')
    resolved = document(result.stdout)
    if resolved.get('code') == 'unknown_target' or resolved.get('available') is False:
        raise ValueError('destination task is not registered in this home')
    if resolved.get('available') is not True or resolved.get('task_id') != task:
        raise ValueError('could not verify the destination task in its backlog')


@contextmanager
def checked_task(home, recipient, task):
    identity(recipient)
    identity(task)
    with directory(home) as root:
        marker = read_file('.fm-secondmate-home', 128, 'invalid secondmate marker', root)
        if marker not in (recipient.encode('ascii'), recipient.encode('ascii') + b'\n'):
            raise ValueError('configured home does not match the recipient')
    data_path = os.environ.get('FM_DATA_OVERRIDE') or home / 'data'
    with data_directory(home) as data:
        lock = acquire(data_path)
        try:
            if not os.path.samestat(os.fstat(data), os.stat(data_path, follow_symlinks=False)):
                raise ValueError('destination data directory changed')
            require_task(home, task, lock)
            yield data
        finally:
            os.close(lock)


def publish(sources, batch, files):
    try:
        existing = os.open(batch, DIRECTORY, dir_fd=sources)
    except FileNotFoundError:
        existing = None
    if existing is not None:
        try:
            names = set()
            with os.scandir(existing) as directory_entries:
                for entry in directory_entries:
                    if entry.name not in files:
                        raise ValueError('batch already exists with different contents')
                    names.add(entry.name)
            if names != files.keys():
                raise ValueError('batch already exists with different contents')
            for name, (_, content) in files.items():
                if content != read_file(name, FILE_BYTES, 'existing batch exceeds the file limit', existing):
                    raise ValueError('batch already exists with different contents')
        finally:
            os.close(existing)
        return 'already-received'

    stage = '.incoming-' + secrets.token_hex(16)
    os.mkdir(stage, 0o700, dir_fd=sources)
    try:
        with directory(stage, sources) as staged:
            for name, (_, content) in files.items():
                fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=staged)
                with os.fdopen(fd, 'wb') as stream:
                    stream.write(content)
        os.rename(stage, batch, src_dir_fd=sources, dst_dir_fd=sources)
    finally:
        try:
            with directory(stage, sources) as staged:
                for name in os.listdir(staged):
                    os.unlink(name, dir_fd=staged)
            os.rmdir(stage, dir_fd=sources)
        except FileNotFoundError:
            pass
    return 'received'


def receive(home, recipient, task, digest):
    identity(recipient)
    identity(task)
    payload = sys.stdin.buffer.read(WIRE_BYTES + 1)
    if len(payload) > WIRE_BYTES:
        raise ValueError('transfer exceeds the wire byte limit')
    if digest != hashlib.sha256(payload).hexdigest():
        raise ValueError('transfer does not match its SHA-256 commitment')
    batch = document(payload)
    fields(batch, {'recipient', 'task', 'batch', 'files'})
    batch_header(batch)
    if (batch['recipient'], batch['task']) != (recipient, task):
        raise ValueError('transfer is addressed to a different recipient or task')
    files = entries(batch['files'], wire_content)
    with checked_task(home, recipient, task) as data:
        with directory(task, data, create=True) as folder:
            with directory('sources', folder, create=True) as sources:
                outcome = publish(sources, batch['batch'], files)
    print(f"{outcome}: {len(files)} files in data/{task}/sources/{batch['batch']}")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f"""Sender manifest fields (save the list before running the command):
  {{"recipient":"secondmate-id","task":"existing-task","batch":"reviewed-sources",
    "files":["data/source-task/report.md","data/another-task/evidence.csv"]}}
Every listed artifact must have been reviewed for this recipient. Only UTF-8
Markdown, text, CSV, TSV, JSON, JSONL and logs from task directories may be sent.
Hidden paths, managed records, symlinks, hardlinks, private markings and common
credential indicators are refused. Review the exact files for unlabeled secrets
and private content before including them. Files are limited to {FILE_BYTES} bytes
each, {BATCH_BYTES} bytes total, and {MAX_FILES} distinct filenames per batch.
The receiver publishes a complete batch at data/<task>/sources/<batch>/, preserving
each basename. Rerun the same manifest after a refusal or a lost receipt. An
identical batch is acknowledged, and conflicting content never replaces it.
The manifest and task remain available after any refusal.""",
    )
    sub = parser.add_subparsers(dest='verb', required=True)
    sender = sub.add_parser('send-task-sources', add_help=False)
    sender.add_argument('manifest')
    for verb in ('check-task-sources', 'receive-task-sources'):
        destination = sub.add_parser(verb, add_help=False)
        destination.add_argument('recipient')
        destination.add_argument('task')
        if verb == 'receive-task-sources':
            destination.add_argument('digest')
    argv = sys.argv[1:]
    if len(argv) == 2 and argv[1] in ('-h', '--help'):
        parser.print_help()
        return 0
    args = parser.parse_args(argv)
    home = Path(os.environ.get('FM_HOME') or os.environ.get('FM_ROOT_OVERRIDE') or BIN.parent)
    if args.verb == 'send-task-sources':
        return send(home, args.manifest)
    if args.verb == 'check-task-sources':
        with checked_task(home, args.recipient, args.task):
            return 0
    receive(home, args.recipient, args.task, args.digest)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, RecursionError) as exc:
        if isinstance(exc, OSError):
            detail = exc.strerror
        elif isinstance(exc, UnicodeError):
            detail = 'expected valid UTF-8'
        else:
            detail = str(exc)
        sys.exit(f'error: task source transfer: {detail}')
