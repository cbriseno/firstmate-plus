#!/usr/bin/env python3
"""Report current-home workers whose pane state has no fresh observation.

Usage: fm-overseer-observations.py worker-review STATE MAX-AGE-SECONDS [--defer-to-pass]
Prints one "task<TAB>reason" line per gap; fm-turnend-guard.sh reads them.
--defer-to-pass leaves a launch or relaunch younger than three ages, which the
running worker pass has not sampled yet, to that pass.
The overseer role this file was named for is retired; the name stays for its
caller.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import sys
import subprocess
import time

SLUG = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9._-]*')


def held_workers(home, state):
    """Return in-flight worker task ids mapped to their hold kind."""
    from fm_delivery import BIN, backlog_worker_holds, canonical_read, read_text
    from fm_work_poll import ContinuationPoll
    data = os.environ.get('FM_DATA_OVERRIDE')
    if state == home / 'state' and (not data or Path(data) == home / 'data'):
        # This reuses only the canonical backlog dispositions. Pane samples,
        # generations, park notes, and process scopes are always read live.
        try:
            poll = ContinuationPoll(home.resolve(strict=True), BIN)
            saved = poll.load(read_text, poll.environment(), SLUG.fullmatch)
            if saved is not None and poll.hit_is_current(saved):
                return saved['worker_holds']
        except (OSError, ValueError):
            pass

    config_path = home / '.tasks.toml'
    config = canonical_read({'config': config_path.read_text()}) if config_path.is_file() else {}
    path = (config.get('markdown') or {}).get('path') or 'data/backlog.md'
    backlog = Path(data) / 'backlog.md' if data and path == 'data/backlog.md' else home / path
    rows = canonical_read({'text': backlog.read_text()}) if backlog.is_file() else []
    return backlog_worker_holds(rows)


def scope_checker(state):
    """Return a test for a worker whose own process scope has no live process.

    The live scopes are read once, on first use, so a census without such a
    question takes no process snapshot.
    """
    live = []

    def gone(task, fields):
        scope = fields.get('process_scope', '')
        if not fields.get('spawn_gen') or scope != f"{state.resolve()}/{task}:{fields['spawn_gen']}":
            return False
        if not live:
            try:
                spec = importlib.util.spec_from_file_location(
                    'fm_worker_processes', Path(__file__).resolve().with_name('fm-worker-processes.py'))
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                live.append(module.live_scopes())
            except (OSError, RuntimeError, ValueError, ImportError):
                live.append(None)
        return live[0] is not None and scope not in live[0]
    return gone


def pane_checker():
    """Read at most one current pane list per session, only when needed."""
    sessions = {}

    def presence(target):
        session, separator, pane = target.partition(':')
        if not separator or not SLUG.fullmatch(session) or not re.fullmatch(r'[a-zA-Z0-9_.:-]+', pane):
            return None
        if session not in sessions:
            try:
                adapter = Path(__file__).resolve().with_name('backends') / 'herdr.sh'
                command = '. "$1"; fm_backend_herdr_cli "$2" pane list'
                result = subprocess.run(['bash', '-c', command, '_', str(adapter), session],
                                        capture_output=True, text=True, timeout=5, check=True)
                response = json.loads(result.stdout)
                if not isinstance(response, dict) or response.get('error') is not None:
                    raise ValueError('unavailable pane list')
                panes = response['result']['panes']
                if not isinstance(panes, list) or any(not isinstance(p, dict) or
                        not isinstance(p.get('pane_id'), str) or not p['pane_id'] for p in panes):
                    raise ValueError('invalid pane list')
                sessions[session] = {p['pane_id'] for p in panes}
            except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
                sessions[session] = None
        return None if sessions[session] is None else pane in sessions[session]
    return presence


def worker_fields(path, *, park_receipt=False):
    fields = {}
    for line in path.read_text().splitlines():
        key, separator, value = line.partition('=')
        if not separator:
            continue
        # park_save_checkpoint writes stopping. The control plane appends
        # parked after verifying closure. Match fm_task_parking_confirmed:
        # only the last phase is effective. Identity fields stay unique.
        if park_receipt and key == 'park_phase':
            fields[key] = value
            continue
        if key in fields and key in ('backend', 'kind', 'window', 'spawn_gen', 'endpoint_task_id',
                                     'remote_host', 'worktree', 'process_scope', 'park_phase',
                                     'herdr_session', 'herdr_pane_id'):
            raise ValueError('ambiguous worker metadata')
        fields[key] = value
    return fields


def worker_review_gaps(state, max_age, defer_to_pass=False):
    """Return current-home Herdr workers without a fresh, matching observation."""
    now = int(time.time())
    gaps = []
    # The inventory producer advances its cursor after each published sample.
    # While that pass advances, a sample a loaded host has not reached yet is
    # still being renewed; only a pass that stalled, or a worker it keeps
    # skipping, leaves the observation expired.
    try:
        renewing = 0 <= now - int((state / '.watch-worker-inventory.cursor').stat().st_mtime) <= max_age
    except OSError:
        renewing = False
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    held = held_workers(home, state)
    scope_gone = scope_checker(state)
    pane_present = pane_checker()
    for task, disposition in held.items():
        record = state / (task + '.meta')
        if disposition == 'parked' and (record.is_symlink() or not record.is_file()):
            gaps.append((task, 'parked worker lacks verified metadata'))
    for record in sorted(state.glob('*.meta')):
        task = record.stem
        if record.is_symlink() or not SLUG.fullmatch(task):
            continue
        try:
            fields = worker_fields(record)
        except (OSError, ValueError, UnicodeError):
            gaps.append((task, 'unreadable or ambiguous worker metadata'))
            continue
        if (fields.get('backend') != 'herdr' or fields.get('kind') not in ('ship', 'scout', 'host')
                or fields.get('remote_host')):
            continue
        if fields.get('endpoint_task_id', task) != task:
            gaps.append((task, 'endpoint belongs to a different task'))
            continue
        expected_generation = fields.get('spawn_gen', '')
        if not expected_generation:
            gaps.append((task, 'missing launch generation'))
            continue
        sample = state / 'worker-inventory' / task
        reason = 'missing observation'
        try:
            if sample.parent.is_symlink() or sample.is_symlink():
                raise ValueError('invalid observation path')
            fields_sample = sample.read_text().rstrip('\n').split('\t')
            timestamp, generation, target, presence, _, *identity = fields_sample
            terminal = identity[0] if len(identity) == 1 else ''
            parked = state / (task + '.parked')
            saved = {}
            if parked.is_file() and not parked.is_symlink():
                try:
                    saved = worker_fields(parked, park_receipt=True)
                except (OSError, ValueError, UnicodeError):
                    gaps.append((task, 'unreadable or ambiguous park receipt'))
                    continue
                if saved.get('park_phase') != 'parked':
                    gaps.append((task, 'worker parking is incomplete, verify the preserved checkpoint'))
                    continue
            registered = fields.get('window', '')
            confirmed_park = (saved.get('park_phase') == 'parked'
                              and saved.get('spawn_gen', '') == expected_generation
                              and saved.get('endpoint_task_id', task) == task
                              and saved.get('backend', 'herdr') == 'herdr'
                              and registered and saved.get('window') == registered)
            # A missing checkout prevents endpoint control. The registered
            # pane can still be checked for absence without granting control
            # or importing a terminal identity from an unbound observation.
            unbound = not target and presence == 'unknown' and not fields.get('worktree')
            if generation != expected_generation or not registered or (not unbound and target != registered):
                reason = 'endpoint or launch changed'
            elif not 0 <= now - int(timestamp) <= (3 * max_age if renewing else max_age):
                reason = 'observation expired'
            elif unbound:
                session, _, pane = registered.partition(':')
                terminal = '-'
                if (fields.get('endpoint_task_id') != task or fields.get('herdr_session') != session
                        or fields.get('herdr_pane_id') != pane):
                    reason = 'unverified registration and missing worktree identity'
                else:
                    live = pane_present(registered)
                    if live is None:
                        reason = 'current pane state unavailable'
                    elif live:
                        reason = ('parked worker still has a pane' if confirmed_park or held.get(task) == 'parked'
                                  else 'live pane has no registered worktree identity')
                    else:
                        presence = 'dead'
            elif presence == 'cwd-mismatch':
                reason = 'pane foreground directory differs from the registered worktree'
            elif presence == 'reused':
                reason = 'pane terminal changed within the same launch'
            elif presence == 'present':
                if held.get(task) == 'parked' or confirmed_park:
                    live = pane_present(target)
                    if live is None:
                        reason = 'current pane state unavailable'
                    elif live:
                        reason = 'parked worker still has a pane'
                    else:
                        presence = 'dead'
                elif not terminal or terminal == '-':
                    reason = 'missing verified terminal identity'
                else:
                    continue
            elif presence != 'dead':
                reason = 'backend did not confirm pane state'
            if presence == 'dead' and reason not in ('endpoint or launch changed', 'observation expired'):
                if confirmed_park:
                    note = data / task / 'park-note.md'
                    # A terminal identity bound before parking proves the absent pane was the
                    # worker's. A park that never got one is proven instead by its own
                    # process scope: no process of that launch is left anywhere.
                    if ((terminal == '-' or not re.fullmatch(r'[a-zA-Z0-9_.:-]+', terminal))
                            and not scope_gone(task, fields)):
                        reason = 'no verified terminal before parking'
                    elif note.parent.is_symlink() or note.is_symlink() or not note.is_file() or note.stat().st_size == 0:
                        reason = 'parked worker lacks preservation evidence'
                    else:
                        continue
                else:
                    reason = 'registered worker pane is absent, no matching park receipt'
                    if unbound:
                        reason += ' and worktree identity is missing'
        except FileNotFoundError:
            pass
        except (OSError, ValueError, UnicodeError):
            reason = 'unreadable observation'
        # The running pass samples a new launch itself. Holding the primary's
        # turn for it made the primary repeat the pass by hand: 15 forced
        # reconciliations in one 85-minute session on 9 Dec.
        if defer_to_pass and renewing and reason in ('missing observation', 'endpoint or launch changed'):
            try:
                if 0 <= now - int(record.stat().st_mtime) <= 3 * max_age:
                    continue
            except OSError:
                pass
        gaps.append((task, reason))
    return gaps


if __name__ == '__main__':
    if len(sys.argv) not in (4, 5) or sys.argv[1] != 'worker-review' or sys.argv[4:] not in ([], ['--defer-to-pass']):
        sys.exit('usage: fm-overseer-observations.py worker-review STATE MAX-AGE-SECONDS [--defer-to-pass]')
    for task, reason in worker_review_gaps(Path(sys.argv[2]), int(sys.argv[3]), sys.argv[4:] == ['--defer-to-pass']):
        print(task + '\t' + reason)
