#!/usr/bin/env python3
"""Print an excerpt of the last complete assistant message in an active session.

Usage: fm-worker-message.py SESSIONS_FILE LAUNCH STARTED HARNESS MODEL EFFORT [--codex-idle]
Usage: fm-worker-message.py idle-revision STATE TASK
The optional message mode also requires a completed, not subsequently started, Codex turn.
Exit 1 for superseded evidence and 2 for missing or unsettled evidence.
With FM_WORKER_MESSAGE_RETRY_KEY set, an incomplete transcript returns its
stat fingerprint and a retry with the same fingerprint skips the full scan.
FM_WORKER_MESSAGE_TURN_END names the marker that anchors the turn being read.
"""
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import sys
import unicodedata

from fm_task_sessions import metadata, task_id


def read_lines(path):
    with Path(path).open(encoding='utf-8') as stream:
        for line in stream:
            if not line.endswith('\n'):
                raise ValueError('partial record')
            yield json.loads(line)


def main(index, launch, started, harness, model, effort, require_codex_idle):
    rows = [r for r in read_lines(index) if isinstance(r, dict)]
    def matches_legacy(r):
        return (started and harness and r.get('started_at') == started
                and r.get('harness') == harness and (r.get('model') or '') == model
                and (r.get('effort') or '') == effort)
    active = [r for r in rows if r.get('status') == 'active']
    if not active and started and harness:
        active = [r for r in rows if r.get('status') in (None, 'unknown')
                  and matches_legacy(r)]
    if len(active) != 1 or not active[0].get('session'):
        return 2
    row = active[0]
    if launch and row.get('launch') != launch and not (
            not row.get('launch') and matches_legacy(row)):
        return 1
    if require_codex_idle and active[0].get('harness') != 'codex':
        return 1
    session = Path(row['session'])
    marker = os.environ.get('FM_WORKER_MESSAGE_TURN_END')
    ended_at = Path(marker).stat().st_mtime if marker else None
    retry_key = os.environ.get('FM_WORKER_MESSAGE_RETRY_KEY')
    if retry_key is None:
        return inspect_session(session, require_codex_idle, ended_at)
    info = session.stat()
    signature = f'{info.st_dev}:{info.st_ino}:{info.st_size}:{info.st_mtime_ns}'
    verdict = 2
    if retry_key != signature:
        try:
            verdict = inspect_session(session, require_codex_idle, ended_at)
        except (OSError, ValueError, TypeError):
            pass
    if verdict == 2:
        print(signature)
    return verdict


def follows_turn_end(row, ended_at):
    stamp = row.get('timestamp')
    if ended_at is None or not isinstance(stamp, str):
        return False
    try:
        seen_at = datetime.fromisoformat(stamp.replace('Z', '+00:00'))
        return seen_at.tzinfo is not None and seen_at.timestamp() > ended_at
    except (ValueError, OverflowError):
        return False


def inspect_session(session, require_codex_idle, ended_at, emit=True):
    last = None
    turn, closed = None, False
    for row in read_lines(session):
        if not isinstance(row, dict) or row.get('isSidechain'):
            continue
        payload = row.get('payload')
        if row.get('type') == 'event_msg' and isinstance(payload, dict):
            event = payload.get('type')
            if event == 'task_started':
                if require_codex_idle and follows_turn_end(row, ended_at):
                    return 1
                if turn is not None and not closed:
                    return 2
                turn, closed = payload.get('turn_id'), False
                if require_codex_idle:
                    last = None
            elif event == 'task_complete':
                if not turn or payload.get('turn_id') != turn:
                    return 2
                closed = True
            elif event in ('turn_aborted', 'error'):
                turn, closed = None, False
        message = None
        if row.get('type') in ('assistant', 'user'):
            message = row.get('message')
        elif row.get('type') == 'response_item' and isinstance(payload, dict) and payload.get('type') == 'message':
            message = payload
        if not isinstance(message, dict):
            continue
        role, content = message.get('role'), message.get('content')
        if role not in ('assistant', 'user'):
            continue
        if role == 'user' and follows_turn_end(row, ended_at):
            return 1
        if role == 'assistant' and message.get('phase') not in (None, 'final_answer'):
            last = None
            continue
        if isinstance(content, str):
            text = content
        elif isinstance(content, list):
            if role == 'assistant' and any(isinstance(p, dict) and p.get('type') == 'tool_use' for p in content):
                last = None
                continue
            parts = [p.get('text', '') for p in content if isinstance(p, dict)
                     and p.get('type') in ('text', 'output_text', 'input_text')]
            text = '\n'.join(p for p in parts if isinstance(p, str))
        else:
            continue
        if text.strip():
            last = role, text
        elif role == 'assistant':
            last = None
    if not last or last[0] != 'assistant' or (require_codex_idle and not closed):
        return 2
    excerpt = ' '.join(''.join(' ' if unicodedata.category(c).startswith('C') else c
                                for c in last[1]).split())
    if not excerpt:
        return 2
    if emit:
        print(excerpt[:300] + ('…' if len(excerpt) > 300 else ''))
    return 0


def idle_revision(state, task):
    """Fingerprint a completed Codex turn at its exact launch and task revision."""
    meta = metadata(state, task)
    if meta.get('harness') != 'codex' or not meta.get('spawn_gen'):
        return 1
    index = Path(meta['sessions_file'])
    index_info = index.stat()
    active = [r for r in read_lines(index) if isinstance(r, dict) and r.get('status') == 'active']
    if len(active) != 1 or active[0].get('launch') != meta['spawn_gen'] or active[0].get('harness') != 'codex':
        return 1
    session = Path(active[0]['session'])
    marker = state / (task + '.turn-ended')
    paths = [state / (task + '.meta'), index, session, marker, state / (task + '.status')]

    def fingerprint():
        stats = [p.stat() for p in paths]
        if (stats[1].st_ino, stats[1].st_mtime_ns, stats[1].st_size) != (
                index_info.st_ino, index_info.st_mtime_ns, index_info.st_size):
            raise ValueError('session binding changed')
        for path in (state / '.pause-general', state / (task + '.inbox') / 'handled'):
            try:
                stats.append(path.stat())
            except FileNotFoundError:
                stats.append(None)
        facts = [(s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns) if s else None for s in stats]
        return hashlib.sha256(repr((meta['spawn_gen'], str(session), facts)).encode()).hexdigest()

    revision = fingerprint()
    receipt = state / ('.idle-reviewed-' + task)
    if not receipt.is_file() or receipt.read_text().strip() != revision:
        if inspect_session(session, True, marker.stat().st_mtime, emit=False) != 0:
            return 1
    if fingerprint() != revision or metadata(state, task) != meta:
        return 1
    print(revision)
    return 0


if __name__ == '__main__':
    try:
        if sys.argv[1:2] == ['idle-revision'] and len(sys.argv) == 4:
            sys.exit(idle_revision(Path(sys.argv[2]), task_id(sys.argv[3])))
        sys.exit(main(*sys.argv[1:7], sys.argv[7:] == ['--codex-idle']))
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        sys.exit(2)
