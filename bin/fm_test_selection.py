"""Resolve the runner's changed-path rules against one in-memory file snapshot."""

from functools import lru_cache
import os
import sys


def select(stream):
    # The shell owns both curated maps. Paths are NUL-delimited to keep Git
    # names separate from the runner's line-oriented family and script rules.
    fields = stream.read().split(b"\0")
    if fields.pop() or len(fields) % 3:
        raise ValueError("incomplete changed-test inventory")
    tests, consumers, changes = {}, {}, {}
    inventory = {b"test": tests, b"consumer": consumers, b"change": changes}
    for i in range(0, len(fields), 3):
        kind, path, rules = fields[i:i + 3]
        inventory[kind][path] = tuple(rules.rstrip(b"\n").split(b"\n")) if rules else ()

    @lru_cache(None)
    def contents(path):
        with open(path, "rb") as source:
            return source.read()

    @lru_cache(None)
    def readers(*needles):
        return tuple(path for path in tests
                     if any(needle in contents(path) for needle in needles))

    @lru_cache(None)
    def fallback(needle, depth):
        # A reference to an unmapped helper selects that test alone. Only
        # shell consumers confer their curated families, up to two edges away.
        matches = [b"__script__:" + os.path.basename(p) for p in readers(needle)]
        if depth:
            for path, rules in consumers.items():
                name = os.path.basename(path)
                if name != needle and needle in contents(path):
                    if rules == (b"__bin__",):
                        matches.extend(fallback(name, depth - 1))
                    else:
                        matches.extend(rules)
        return tuple(dict.fromkeys(matches))

    families, scripts = {}, {}
    for path, rules in changes.items():
        if rules == (b"__bin__",):
            rules = fallback(os.path.basename(path), 2)
            if not rules:
                raise ValueError(f"no changed-test mapping for source path: {os.fsdecode(path)}")
        refs = [r.partition(b":")[2] for r in rules if r.startswith((b"__require__:", b"__optional__:"))]
        if refs:
            matches = readers(*refs)
            if not matches and any(r.startswith(b"__require__:") for r in rules):
                raise ValueError(f"no changed-test mapping for source path: {os.fsdecode(path)}")
            for match in matches:
                families[tests[match][0]] = None
        for rule in rules:
            if rule.startswith(b"__script__:"):
                scripts[b"tests/" + rule.partition(b":")[2]] = None
            elif not rule.startswith((b"__require__:", b"__optional__:")):
                families[rule] = None
        if path.startswith(b"bin/") and os.path.exists(path):
            scripts.update(dict.fromkeys(readers(path)))

    ordered = {p: None for family in families for p, labels in tests.items() if family in labels}
    ordered.update((p, None) for p in scripts if os.path.isfile(p))
    return ordered


if __name__ == "__main__":
    try:
        for script in select(sys.stdin.buffer):
            sys.stdout.buffer.write(script + b"\n")
    except (OSError, ValueError) as error:
        sys.exit(f"fm-test-run: {error}")
