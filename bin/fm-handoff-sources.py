#!/usr/bin/env python3
"""Check the source references in the queued work carried by a remote outbox.

The route-selected backlog body is the only outbound document. A citation never
authorizes opening a file on the sender. An operator can carry an approved
excerpt in the body or name an independently available destination file.
"""

import os
from pathlib import Path
import re
import stat
import sys


ITEM = re.compile(r"^- \[[ x]\] (\S+)")
DECLARATION = re.compile(r"Handoff (source|excerpt) for ([\w.-]+): (.+)")
STEER = re.compile(r"state/(?:steering-history/)?[\w.-]+\.inbox/(?:handled/)?[0-9]+\.msg$", re.ASCII)
FILE_PATH = re.compile(r"(?<![\w:/])(?:(?:data|state|config|bin|docs|worker|\.{1,2})/|/)[\w./-]+\.[\w-]+")
STEER_CITATION = re.compile(r"(?<![\w/])(?:state/[\w./-]+/)?[0-9]+\.msg\b")
SOURCE_LABEL = re.compile(r"\b(?:source|sources|evidence|fuente|fuentes|evidencia):\s*", re.IGNORECASE)
MARKDOWN_LINK = re.compile(r"\[[^\]\n]*\]\(([^)\n]+)\)")


def references(line):
    for match in MARKDOWN_LINK.finditer(line):
        target = match[1].strip("<>").split("#", 1)[0]
        if target and not re.match(r"[A-Za-z][\w+.-]*:", target):
            yield target
    line = MARKDOWN_LINK.sub("", line)
    label = SOURCE_LABEL.search(line)
    if label:
        for match in FILE_PATH.finditer(line, label.end()):
            yield match[0]
    for match in STEER_CITATION.finditer(line):
        yield match[0]


def items(outbox):
    key = None
    lines = []
    for line in outbox.read_text(encoding="utf-8").splitlines():
        match = ITEM.match(line)
        if match or line.startswith("## "):
            if key is not None:
                yield key, lines
            key = match[1] if match else None
            lines = [line] if match else []
        elif key is not None and line.startswith("  "):
            lines.append(line[2:])
    if key is not None:
        yield key, lines


def item_sources(lines, route):
    required = {}
    resolutions = {}
    excerpt = None
    quoting = False
    for line in lines:
        if excerpt is not None:
            if not line.startswith("> ") or not line[2:].strip():
                raise ValueError(f"a quoted excerpt is required for {excerpt}")
            excerpt = None
            quoting = True
        if quoting and (line == ">" or line.startswith("> ")):
            continue
        quoting = False
        declaration = DECLARATION.fullmatch(line)
        if declaration is None:
            if line.startswith(("Handoff source for ", "Handoff excerpt for ")):
                raise ValueError("malformed handoff source declaration")
            for reference in references(line):
                required.setdefault(reference, reference)
            continue
        kind, destination, value = declaration.groups()
        if destination != route:
            raise ValueError(f"source declaration is for {destination}, not {route}")
        if kind == "source":
            citation, separator, path = value.partition(" => ")
            if not separator or not citation or not path:
                raise ValueError("source declaration needs a citation and destination path")
        else:
            citation, path = value, None
            excerpt = citation
        if citation in resolutions:
            raise ValueError(f"duplicate source declaration for {citation}")
        resolutions[citation] = path
    if excerpt is not None:
        raise ValueError(f"a quoted excerpt is required for {excerpt}")
    required.update(resolutions)
    return required


def readable_file(root, parts):
    # Pin every directory and refuse shortcuts to files outside the destination.
    directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open(root, directory_flags)
    try:
        for part in parts[:-1]:
            child = os.open(part, directory_flags, dir_fd=fd)
            os.close(fd)
            fd = child
        source = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
        try:
            info = os.fstat(source)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise ValueError("source must be an ordinary unlinked file")
        finally:
            os.close(source)
    finally:
        os.close(fd)


def verify_source(home, code, path):
    parts = path.split("/")
    if any(not part or part.startswith(".") for part in parts):
        raise ValueError("use a destination-relative path or a route-approved excerpt")
    if parts[0] in {"bin", "docs", "worker"}:
        readable_file(code, parts)
    elif STEER.fullmatch(path) or (
        parts[0] == "data" and (len(parts) >= 3 or path == "data/captain-shared.md")
    ):
        readable_file(home, parts)
    else:
        raise ValueError("use a destination task document or a route-approved excerpt")


def main():
    outbox, route, *destination = sys.argv[1:]
    roots = [Path(path).resolve(strict=True) for path in destination]
    for key, lines in items(Path(outbox)):
        try:
            for citation, target in item_sources(lines, route).items():
                if target is None or not destination:
                    continue
                try:
                    verify_source(*roots, target)
                except (OSError, ValueError) as exc:
                    detail = exc.strerror if isinstance(exc, OSError) else exc
                    raise ValueError(f"cannot resolve {citation!r} at {target!r}: {detail}") from exc
        except ValueError as exc:
            raise ValueError(f"{key}: {exc}") from exc


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"error: remote handoff sources: {error}")
