#!/usr/bin/env python3
"""Review current-home workers and preserve verified absent registrations.

Usage: fm-overseer-observations.py worker-review STATE MAX-AGE-SECONDS [--defer-to-pass] [--blocking]
       fm-overseer-observations.py worker-preserve STATE TASK GENERATION --reason TEXT
Print one "task<TAB>reason" line per gap, including preserved registrations.
--blocking omits only unchanged, explicitly preserved absences verified again now.
The lock-owning primary can preserve an absent registration by its spawn_gen
after reviewing the checkout and outstanding work. This writes only a review
record in STATE/worker-dispositions. It never closes or parks a worker.
--defer-to-pass leaves a launch or relaunch younger than three ages, which the
running worker pass has not sampled yet, to that pass.
The overseer role this file was named for is retired; the name stays for its
caller.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

SLUG = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9._-]*')
BIN = Path(__file__).resolve().parent


class ReviewRequired(ValueError):
    """A current observation that must replace an older absence warning."""


def held_workers(home, state):
    """Return in-flight worker task ids mapped to their hold kind."""
    from fm_delivery import backlog_worker_holds, read_text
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

    return backlog_worker_holds(backlog_rows(home, data))


def backlog_rows(home, data):
    from fm_delivery import canonical_read
    config_path = home / '.tasks.toml'
    config = canonical_read({'config': config_path.read_text()}) if config_path.is_file() else {}
    path = (config.get('markdown') or {}).get('path') or 'data/backlog.md'
    backlog = Path(data) / 'backlog.md' if data and path == 'data/backlog.md' else home / path
    return canonical_read({'text': backlog.read_text()}) if backlog.is_file() else []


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


def worker_review_gaps(state, max_age, defer_to_pass, pane_present):
    """Return current-home Herdr workers without a fresh, matching observation."""
    now = int(time.time())
    gaps = []
    absent = {}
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
                    if not saved and len(fields_sample) == 6 and not parked.is_symlink():
                        absent[task] = (fields, fields_sample)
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
    return gaps, absent


def primary_owner(state):
    lock = state / '.lock'
    if state.is_symlink() or lock.is_symlink() or not lock.is_file():
        raise ValueError('a primary session lock is required')
    result = subprocess.run(['bash', '-c', '''
. "$1/fm-session-lock-lib.sh" && . "$1/fm-wake-lib.sh" &&
fm_session_lock_owned_by_self "$2"
''', '_', str(BIN), str(state)], capture_output=True, timeout=5)
    if result.returncode:
        raise ValueError('only the current primary can preserve a registration')


def note_valid(note):
    return isinstance(note, str) and len(note) <= 500 and note.isprintable() and bool(note.strip())


def disposition_path(state, task):
    folder = state / 'worker-dispositions'
    path = folder / (task + '.json')
    if folder.is_symlink() or path.is_symlink():
        raise ValueError('unsafe disposition path')
    return path


def write_disposition(path, task, generation, fingerprint, reason):
    path.parent.mkdir(mode=0o700, exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.review-')
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(dict(schema=1, task=task, generation=generation, fingerprint=fingerprint,
                           reason=reason, recorded_at=int(time.time())), stream)
            stream.write('\n')
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def input_stamp(path):
    """Remember file replacement as well as edits, without reading task content."""
    from fm_work_poll import DispatchInputs
    try:
        stamp = DispatchInputs.stamp(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(stamp[2]):
        raise ValueError('unsafe review input')
    return stamp


def review_context(home, state, data):
    """Share the read-only board lookup and slot index across preserved rows."""
    result = subprocess.run(['bash', str(BIN / 'fm-lavish-watch.sh'), 'owned'],
                            env=dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state)),
                            capture_output=True, text=True, timeout=5, check=True)
    owners = {line.split('\t', 1)[0] for line in result.stdout.splitlines()}
    rows = {row['id']: row for row in backlog_rows(home, data)}
    slots = {}
    for meta in sorted(state.glob('*.meta')):
        if meta.is_symlink() or not meta.is_file():
            continue
        for line in meta.read_text().splitlines():
            field, _, value = line.partition('=')
            if field in ('worktree', 'home') and value and os.path.isabs(value):
                slots.setdefault(os.path.realpath(value), []).append((meta.name, field))

    def fingerprint(task, fields, sample):
        if task in owners:
            raise ReviewRequired('task owns an open review board')
        folder = data / task
        if folder.is_symlink() or (state / (task + '.inbox')).is_symlink():
            raise ValueError('unsafe task directory')
        paths = [state / (task + suffix) for suffix in ('.meta', '.status', '.turn-ended')]
        paths.extend(folder / name for name in ('brief.md', 'acceptance.json', 'report.md',
                                                'park-note.md', 'handoff.md'))
        paths.extend(sorted((state / (task + '.inbox')).glob('*.msg')))
        checkout = fields.get('worktree')
        slot = None
        if checkout:
            if not os.path.isabs(checkout):
                raise ValueError('invalid worktree path')
            tree = Path(checkout).resolve()
            slot = [str(tree), slots.get(str(tree))]
            if tree.is_dir():
                info = tree.stat()
                slot.extend([info.st_dev, info.st_ino])
                paths.append(tree.parent / '.fm-slot-owner')
        # The sample time advances even when nothing else changes. Its age
        # and the current pane list are verified separately on every read.
        payload = [str(state.resolve()), task, fields, sample[1:], rows.get(task), slot,
                   [(str(path), input_stamp(path)) for path in paths]]
        return hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()
    return fingerprint


def check_acceptance(home, state, data, task, kind):
    folder = data / task
    if not (folder / 'brief.md').exists() and not (folder / 'acceptance.json').exists():
        return
    result = subprocess.run(['bash', '-c', '''
. "$1/fm-dod-lib.sh" && test -f "$2/brief.md" &&
fm_dod_accept_requirements "$2/brief.md" "$2/acceptance.json" "$3"
''', '_', str(BIN), str(folder), kind], capture_output=True, timeout=15,
                            env=dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state),
                                     FM_DATA_OVERRIDE=str(data)))
    if result.returncode:
        raise ValueError('resolve outstanding acceptance requirements first')


def verify_absence(task, fields, pane_present):
    session, _, pane = fields['window'].partition(':')
    if (fields.get('endpoint_task_id') != task or fields.get('herdr_session') != session
            or fields.get('herdr_pane_id') != pane):
        raise ReviewRequired('unverified pane registration')
    live = pane_present(fields['window'])
    if live is None:
        raise ReviewRequired('current pane state unavailable')
    if live:
        raise ReviewRequired('recorded pane is present again, verify its current owner')


def unchanged(state, task, fields, sample):
    """A concurrent relaunch, park or new observation requires a new review."""
    path = state / 'worker-inventory' / task
    return (not path.is_symlink() and not path.parent.is_symlink()
            and not (state / (task + '.meta')).is_symlink()
            and worker_fields(state / (task + '.meta')) == fields
            and path.read_text().rstrip('\n').split('\t') == sample
            and input_stamp(state / (task + '.parked')) is None)


def preserve_registration(args, absent):
    state, task = args.state, args.task
    if task not in absent or not note_valid(args.reason):
        raise ValueError('a current absent registration and a one-line reason are required')
    fields, sample = absent[task]
    if not SLUG.fullmatch(args.generation) or fields['spawn_gen'] != args.generation:
        raise ValueError('launch changed, review the current registration')
    primary_owner(state)
    path = disposition_path(state, task)
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    context = review_context(home, state, data)
    fingerprint = context(task, fields, sample)
    check_acceptance(home, state, data, task, fields['kind'])
    # Recheck after the potentially slow acceptance gate, before recording
    # this launch. No endpoint command or checkout ownership is inferred.
    verify_absence(task, fields, pane_checker())
    primary_owner(state)
    if (not unchanged(state, task, fields, sample)
            or fingerprint != context(task, fields, sample)):
        raise ValueError('worker changed during review')
    write_disposition(path, task, args.generation, fingerprint, args.reason)


def read_disposition(path, task, generation):
    if not path.is_file() or path.stat().st_size > 8192:
        return None
    receipt = json.loads(path.read_text())
    if (isinstance(receipt, dict) and receipt.get('schema') == 1
            and receipt.get('task') == task and receipt.get('generation') == generation
            and isinstance(receipt.get('recorded_at'), int) and note_valid(receipt.get('reason'))):
        return receipt
    raise ValueError('invalid worker disposition')


def reviewed_gaps(state, gaps, absent, pane_present, blocking):
    """Leave every gap actionable unless all evidence still agrees."""
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    context = None
    for task, reason in gaps:
        if task not in absent:
            yield task, reason
            continue
        fields, sample = absent[task]
        generation = fields['spawn_gen']
        try:
            receipt = read_disposition(disposition_path(state, task), task, generation)
            if receipt:
                verify_absence(task, fields, pane_present)
                if context is None:
                    # A failed board query must not cost one timeout per worker.
                    context = False
                    context = review_context(home, state, data)
                if (context and receipt.get('fingerprint') == context(task, fields, sample)
                        and unchanged(state, task, fields, sample)):
                    if not blocking:
                        yield task, reason + ' [preserved: ' + receipt['reason'] + ']'
                    continue
        except ReviewRequired as exc:
            reason = str(exc)
        except (OSError, ValueError, subprocess.SubprocessError):
            reason += ' [preservation could not be verified]'
        if blocking and SLUG.fullmatch(generation):
            reason += ' [spawn_gen=' + generation + ']'
        yield task, reason


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = parser.add_subparsers(dest='action', required=True)
    review = actions.add_parser('worker-review')
    review.add_argument('state', type=Path)
    review.add_argument('max_age', type=int)
    review.add_argument('--defer-to-pass', action='store_true')
    review.add_argument('--blocking', action='store_true')
    preserve = actions.add_parser('worker-preserve')
    preserve.add_argument('state', type=Path)
    preserve.add_argument('task')
    preserve.add_argument('generation')
    preserve.add_argument('--reason', required=True)
    preserve.set_defaults(max_age=900, defer_to_pass=False)
    args = parser.parse_args()
    args.state = args.state.absolute()
    pane_present = pane_checker()
    gaps, absent = worker_review_gaps(args.state, args.max_age, args.defer_to_pass, pane_present)
    if args.action == 'worker-preserve':
        preserve_registration(args, absent)
        print(f'{args.task}: preserved registration for {args.generation}, no task or checkout changes')
        return
    for task, reason in reviewed_gaps(args.state, gaps, absent, pane_present, args.blocking):
        print(task + '\t' + reason)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(f'worker review failed: {exc}')
