#!/usr/bin/env python3
"""Content key under which fm-lint.sh reuses a clean ShellCheck result.

Usage: fm-lint-cache.py key <root> <analyzer> [shellcheck-arg]...

Run from the directory ShellCheck runs in. Prints one key, or nothing when
the root's sources cannot be pinned exactly; the caller then runs ShellCheck.

The key covers the analyzer (fm-lint.sh passes its binary's digest and
version), every ShellCheck argument, the root's path as given, and the path
and bytes of every file ShellCheck can read for it: the root, each
`# shellcheck source=` target, and each literal `source`/`.` operand, followed
transitively. A missing target is keyed as missing, so creating it changes
the key. A `source-path` directive changes how ShellCheck resolves sources,
so a root that reaches one is never reused.
"""
import hashlib
import os
import re
import sys

DIRECTIVE = re.compile(r'#\s*shellcheck\s+(.*)')
LITERAL_SOURCE = re.compile(r'(?:^|[;&|({]|\bthen|\bdo|\belse)\s*(?:source|\.)\s+([^\s;&|)]+)')
LIMIT = 4000


class Unpinned(Exception):
    pass


def targets(text, where):
    found = []
    for line in text.splitlines():
        directive = DIRECTIVE.search(line)
        if directive:
            for token in directive.group(1).split():
                key, _, value = token.partition('=')
                if key == 'source-path':
                    raise Unpinned(where)
                if key == 'source' and value and value != '/dev/null':
                    found.append(value)
        stripped = line.lstrip()
        if stripped.startswith('#'):
            continue
        for match in LITERAL_SOURCE.finditer(line):
            operand = match.group(1).strip('\'"')
            if not operand or any(c in operand for c in '$`*?[\\'):
                continue
            # ShellCheck resolves a literal operand from its working directory;
            # key the script's own directory too, in case a later version does.
            found.append(operand)
            if not os.path.isabs(operand):
                found.append(os.path.join(os.path.dirname(where), operand))
    return found


def key(root, analyzer, args):
    digest = hashlib.sha256()
    for part in ('fm-lint-clean-v1', analyzer, root, *args):
        digest.update(part.encode('utf-8', 'surrogateescape') + b'\0')
    seen = {}
    pending = [root]
    while pending:
        path = os.path.normpath(pending.pop())
        if path in seen:
            continue
        if len(seen) >= LIMIT:
            raise Unpinned(root)
        try:
            with open(path, 'rb') as handle:
                data = handle.read()
        except FileNotFoundError:
            seen[path] = 'missing'
            continue
        except IsADirectoryError:
            seen[path] = 'directory'
            continue
        seen[path] = hashlib.sha256(data).hexdigest()
        pending.extend(targets(data.decode('utf-8', 'replace'), path))
    for path in sorted(seen):
        digest.update(path.encode('utf-8', 'surrogateescape') + b'\0' + seen[path].encode() + b'\0')
    return digest.hexdigest()


def main(argv):
    if len(argv) < 4 or argv[1] != 'key' or not argv[3]:
        sys.stderr.write('usage: fm-lint-cache.py key <root> <analyzer> [shellcheck-arg]...\n')
        return 2
    try:
        print(key(argv[2], argv[3], argv[4:]))
    except (Unpinned, OSError):
        return 0
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
