#!/usr/bin/env python3
"""Render legacy generated progress notes without changing the source brief.

Keep only the latest complete note, or none when control supplies a new note.
Unrecognized or incomplete sections and fenced examples remain untouched.
"""
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_bytes()
lines = source.splitlines(keepends=True)
heading = re.compile(rb'^## Progress note \(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\)\n$')
opening = [b'\n', b'Continue from this saved progress note; the local copy and every\n',
           b'uncommitted change are exactly as the previous worker left them.\n']
closing = [b'This is the replacement session; the relaunch is already complete.\n',
           b'After checking the inbox, continue the pending work from the note.\n',
           b'Any earlier wait in this note or a paused status for this handoff request\n',
           b'or this relaunch is satisfied by the replacement now running.\n',
           b'Do not wait for another handoff request before continuing.\n',
           b'Keep all other explicit task holds and unresolved decisions in force.\n']
fence_pattern = re.compile(rb'^ {0,3}(`{3,}|~{3,})(.*)$')
notes = []
fence = None
start = None
for i, line in enumerate(lines):
    marker = fence_pattern.match(line.rstrip(b'\r\n'))
    if marker:
        run, rest = marker.groups()
        if fence is None:
            fence = run
        elif run[:1] == fence[:1] and len(run) >= len(fence) and not rest.strip():
            fence = None
        continue
    if fence is not None:
        continue
    if heading.match(line) and lines[i + 1:i + 4] == opening:
        start = i
    elif start is not None and lines[i:i + len(closing)] == closing:
        notes.append((start, i + len(closing)))
        start = None
keep = None if sys.argv[2] in ('resume', 'relaunch') else (notes[-1] if notes else None)
pos = 0
for note in notes:
    sys.stdout.buffer.writelines(lines[pos:note[0]])
    if note == keep:
        sys.stdout.buffer.writelines(lines[note[0]:note[1]])
    pos = note[1]
sys.stdout.buffer.writelines(lines[pos:])
