#!/usr/bin/env python3
"""Record coordination corrections under one general cause and one root task.

fm-send --correction uses the same append-only state/nudges.jsonl ledger.
link requires a verified open root. A new observation after a confirmed closure
is a recurrence. A reopened root takes precedence over the historical closure.
Missing and unreadable roots leave visible debt.

record --event-id makes retries of the same observation idempotent. Without an
explicit event identity, equal text can describe distinct observations.
causes --json exposes event IDs, including references to legacy ledger lines.
retire appends one disposition for an exact earlier event. Its evidence
document supplies the retired producer, version, verification and migration.
A retirement never covers a later observation.
"""
import argparse
from collections import Counter
from contextlib import contextmanager
import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import uuid

LEVELS = ('captain', 'overseer', 'primary')
CAUSE = re.compile(r'[a-z0-9][a-z0-9._-]{0,59}\Z')
TASK = re.compile(r'[A-Za-z0-9_][A-Za-z0-9._-]*\Z')
EVENT = re.compile(r'[A-Za-z0-9][A-Za-z0-9._:-]{0,239}\Z')
DEBT = {
    'unlinked': 'no root task',
    'missing': 'root absent',
    'unknown': 'unverified root',
    'recurred': 'recurred',
}


def home_path():
    return Path(os.environ.get('FM_HOME') or Path(__file__).resolve().parent.parent)


def state_path():
    return Path(os.environ.get('FM_STATE_OVERRIDE') or home_path() / 'state')


def now():
    return datetime.datetime.now().astimezone().isoformat(timespec='seconds')


def is_correction(row):
    return not (row.get('link') or row.get('retire') or row.get('category') == 'new-orders')


def parse_rows(contents):
    for number, line in enumerate(contents.split('\n'), 1):
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict):
            if is_correction(row):
                if not isinstance(row.get('event_id'), str) or not row['event_id']:
                    row['event_id'] = f'legacy:{number}'
            yield row


def rows(path):
    try:
        return list(parse_rows(path.read_text(encoding='utf-8')))
    except FileNotFoundError:
        return []


@contextmanager
def ledger_writer(state):
    state.mkdir(parents=True, exist_ok=True)
    with (state / 'nudges.jsonl').open('a+', encoding='utf-8') as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        stream.seek(0)
        contents = stream.read()

        def append(row):
            separator = '\n' if contents and not contents.endswith('\n') else ''
            stream.write(separator + json.dumps(row, ensure_ascii=False) + '\n')
            stream.flush()
            os.fsync(stream.fileno())

        yield list(parse_rows(contents)), append


def root_states(tasks, home=None, *, snapshot=False):
    """Read current and archived root states through the backlog owner."""
    tasks = [task for task in dict.fromkeys(tasks) if isinstance(task, str) and TASK.fullmatch(task)]
    if not tasks:
        return {}
    home = home or home_path()
    data = os.environ.get('FM_DATA_OVERRIDE') or Path(home) / 'data'
    script_dir = Path(__file__).resolve().parent
    script = '''
        . "$1/fm-tasks-axi-lib.sh" || exit
        . "$1/fm-backlog-transition-lib.sh" || exit
        data=$2
        if [ "$#" -eq 3 ]; then
            result=0
            fm_backlog_task_wait_state "$data" "$3" >/dev/null 2>&1 || result=$?
            printf '%s\t%s\n' "$3" "$result"
        else
            fm_backlog_task_wait_states "$data"
        fi
    '''
    try:
        args = tasks if len(tasks) == 1 and not snapshot else []
        result = subprocess.run(['bash', '-c', script, 'nudge-roots', str(script_dir), str(data), *args],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=25)
    except (OSError, subprocess.TimeoutExpired):
        return {}
    lookup = {b'0': 'closed', b'1': 'open', b'3': 'missing'}
    states = {}
    for line in result.stdout.splitlines():
        task, _, fields = line.partition(b'\t')
        status, _, closed = fields.partition(b'\t')
        states.setdefault(task, (lookup.get(status, 'unknown'), closed.decode()))
    return {task: states.get(task.encode(), states.get(b'*', ('unknown', ''))) for task in tasks}


def cause_of(row):
    if row.get('legacy_category') is not None or row.get('category') == 'new-orders':
        return None
    name = row.get('cause') or row.get('gap')
    return name if isinstance(name, str) else None


def corrections_on(ledger, day):
    """Yield corrections on a local calendar date, including old ledger rows."""
    for row in ledger:
        stamp = row.get('time')
        if not is_correction(row) or not isinstance(stamp, str):
            continue
        try:
            local_day = datetime.datetime.fromisoformat(stamp.replace('Z', '+00:00')).astimezone().date()
        except (ValueError, OverflowError, OSError):
            continue
        if local_day == day:
            yield row


def valid_evidence(evidence):
    if not isinstance(evidence, dict):
        return False
    if not all(isinstance(evidence.get(field), str) and evidence[field].strip()
               for field in ('producer', 'version')):
        return False
    for field, expected in (('verification', 'retired'), ('migration', 'applied')):
        proof = evidence.get(field)
        if (not isinstance(proof, dict) or proof.get('state') != expected
                or not isinstance(proof.get('evidence'), str) or not proof['evidence'].strip()):
            return False
    return True


def group(ledger):
    """Fold recorded associations and event dispositions in ledger order."""
    grouped = {}
    for row in ledger:
        name = cause_of(row)
        if not name:
            continue
        item = grouped.setdefault(name, dict(root=None, events={}, retirements={}, recurrences=set(), unverified=set()))
        if row.get('retire'):
            event = row.get('event')
            if isinstance(event, str) and event in item['events'] and valid_evidence(row.get('evidence')):
                item['retirements'].setdefault(event, row)
            continue
        if row.get('link'):
            if row.get('task'):
                item['root'] = row['task']
                item['recurrences'].clear()
                item['unverified'].clear()
            continue
        event = row['event_id']
        item['events'][event] = row
        if row.get('recurred'):
            item['root'] = row.get('closed_root') or item['root']
            item['recurrences'].add(event)
        elif row.get('task'):
            if row['task'] != item['root']:
                item['recurrences'].clear()
                item['unverified'].clear()
            item['root'] = row['task']
            if row.get('root_observation') in ('missing', 'unknown'):
                item['unverified'].add(event)
            elif row.get('root_observation') == 'open':
                item['recurrences'].clear()
                item['unverified'].clear()
    return grouped


def legacy_recurrence(row, closed):
    """The old writer could inherit an archived root without flagging recurrence."""
    try:
        # Archive dates have day precision. A same-day event cannot establish order.
        return (datetime.datetime.fromisoformat(row['time'].replace('Z', '+00:00')).date()
                > datetime.date.fromisoformat(closed))
    except (AttributeError, KeyError, ValueError):
        return False


def causes(ledger, home=None):
    grouped = group(ledger)
    active_roots = (item['root'] for item in grouped.values()
                    if not item['events'] or item['events'].keys() - item['retirements'].keys())
    states = root_states(active_roots, home, snapshot=True)
    out = {}
    for name, item in grouped.items():
        events, retired, root = item['events'], item['retirements'], item['root']
        active = events.keys() - retired.keys()
        current, closed = states.get(root, ('unknown' if root else 'unlinked', ''))
        recurred = bool(item['recurrences'] & active)
        if current == 'closed' and closed:
            recurred |= any('root_observation' not in events[event] and events[event].get('task') == root
                            and legacy_recurrence(events[event], closed) for event in active)
        if events and not active:
            status = 'retired'
        elif current == 'closed' and recurred:
            status = 'recurred'
        elif current == 'closed' and item['unverified'] & active:
            status = 'unknown'
        else:
            status = current
        out[name] = dict(count=len(events), levels=Counter(row.get('level') or 'overseer' for row in events.values()),
                         last=next(reversed(events.values())).get('time') if events else None,
                         root=root, status=status, root_state=current, recurred=recurred,
                         pending=len(active) if status in DEBT else 0,
                         events=list(events.values()), retirements=list(retired.values()))
    return out


def budget(ledger, home=None):
    """Report the alarm argument and the historic/retired cause totals."""
    totals = Counter()
    details = {}
    for name, item in sorted(causes(ledger, home).items()):
        if not item['count']:
            continue
        totals['total'] += 1
        totals[item['status']] += 1
        if not item['pending']:
            continue
        label = DEBT[item['status']]
        root = f", {item['root']}" if item['root'] else ''
        details.setdefault(label, []).append(f"{name} ({item['pending']}{root})")
    pending = sum(totals[status] for status in DEBT)
    detail = '; '.join(f"{label}: {', '.join(names)}" for label, names in details.items())
    return pending, totals['retired'], totals['total'], detail


def check_task_id(task):
    if not isinstance(task, str) or not TASK.fullmatch(task):
        raise ValueError(f'invalid root task id: {task!r}')


def record(state, level, cause, text, task=None, target=None, *, event_id=None, source='fm-nudge'):
    """Append a distinct observation, even when its root cannot be verified."""
    if level not in LEVELS:
        raise ValueError('level must be one of ' + ', '.join(LEVELS))
    if not str(text or '').strip():
        raise ValueError('the correction text must not be empty')
    if not CAUSE.fullmatch(cause or ''):
        raise ValueError('name the general cause as a short lowercase slug (--cause)')
    if task is not None:
        check_task_id(task)
    if event_id is None:
        event_id = uuid.uuid4().hex
    if not EVENT.fullmatch(event_id) or event_id.startswith('legacy:'):
        raise ValueError('invalid correction event id')

    observation = dict(level=level, cause=cause, text=text, target=target, source=source)
    with ledger_writer(state) as (ledger, append):
        existing = next((row for row in ledger if row.get('event_id') == event_id), None)
        if existing is not None:
            if any(existing.get(key) != value for key, value in observation.items()) or (
                    task is not None and task != (existing.get('task') or existing.get('closed_root'))):
                raise ValueError(f'event {event_id} already names a different observation')
            return existing, []

        root = task or group(ledger).get(cause, {}).get('root')
        current, _ = root_states([root]).get(root, ('unknown' if root else 'unlinked', ''))
        row = dict(observation, time=now(), event_id=event_id, task=root, root_observation=current)
        notes = []
        if current == 'closed':
            row.update(task=None, recurred=True, closed_root=root)
            notes.append(f'RECURRENCE: cause {cause} came back after root task {root} closed; '
                         'reopen it or open a new root task and link it')
        elif current == 'unlinked':
            notes.append(f'cause {cause} has no root task: open one and link it with '
                         f'bin/fm-nudge.sh link --cause {cause} --task <id>')
        elif current == 'missing':
            notes.append(f'root task {root} is absent from this backlog; cause {cause} still needs an open root')
        elif current == 'unknown':
            notes.append(f'warning: could not verify root task {root}; cause {cause} stays pending')
        append(row)
    return row, notes


def link(state, cause, task):
    if not CAUSE.fullmatch(cause or ''):
        raise ValueError('invalid cause')
    check_task_id(task)
    with ledger_writer(state) as (ledger, append):
        status, _ = root_states([task]).get(task, ('unknown', ''))
        if status != 'open':
            explanation = {'closed': 'it is closed; reopen it first', 'missing': 'it is absent from this backlog',
                           'unknown': 'its backlog state could not be verified'}[status]
            raise ValueError(f'cannot link root task {task}: {explanation}')
        item = group(ledger).get(cause, {})
        if item.get('root') != task or item.get('recurrences') or item.get('unverified'):
            append(dict(time=now(), cause=cause, task=task, link=True))


def retire(state, cause, event, evidence):
    if not CAUSE.fullmatch(cause or ''):
        raise ValueError('invalid cause')
    if not valid_evidence(evidence):
        raise ValueError('retirement evidence requires producer and version, verified retirement and applied migration')
    with ledger_writer(state) as (ledger, append):
        item = group(ledger).get(cause, {})
        if event not in item.get('events', {}):
            raise ValueError(f'correction event {event} was not found for cause {cause}')
        previous = item['retirements'].get(event)
        if previous is None:
            append(dict(time=now(), cause=cause, event=event, retire=True, evidence=evidence))
        elif previous['evidence'] != evidence:
            raise ValueError(f'correction event {event} already has a retirement with different evidence')


def print_causes(ledger, as_json):
    report = causes(ledger)
    if as_json:
        print(json.dumps(report, ensure_ascii=False))
        return
    print(f'{"cause":40} {"n":>3} {"levels":28} {"root task":44} status')
    labels = dict(DEBT, open='open', closed='fixed, no recurrence since', retired='retired')
    for name, item in sorted(report.items(), key=lambda pair: (pair[1]['root'] or '', pair[1]['last'] or '')):
        levels = ' '.join(f'{key}:{value}' for key, value in sorted(item['levels'].items()))
        print(f'{name:40} {item["count"]:>3} {levels:28} {str(item["root"] or "-"):44} {labels[item["status"]]}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    rec = sub.add_parser('record', help='record one correction')
    rec.add_argument('--level', required=True, choices=LEVELS,
                     help='who corrected: captain of the primary, primary of a worker, or the historic overseer')
    rec.add_argument('--cause', help='general cause as a lowercase slug, shared by every correction it explains')
    rec.add_argument('--text', required=True)
    rec.add_argument('--task', help='root-cause task; omitted, the cause keeps its linked one')
    rec.add_argument('--target', help='task id of the corrected worker, when there is one')
    rec.add_argument('--event-id', help='stable identity to reuse when retrying the same observation')
    rec.add_argument('--source', default='fm-nudge', help='producer of the correction record')
    rec.add_argument('--category', help=argparse.SUPPRESS)
    lnk = sub.add_parser('link', help='link a cause to its open root-cause task')
    lnk.add_argument('--cause', required=True)
    lnk.add_argument('--task', required=True)
    ret = sub.add_parser('retire', help='record verified producer retirement for an earlier correction event')
    ret.add_argument('--cause', required=True)
    ret.add_argument('--event', required=True, help='the correction identity from causes --json')
    ret.add_argument('--evidence', required=True, type=Path,
                     help='JSON with producer and version strings and verification and migration objects, '
                          'each with a nonempty evidence reference and state (retired and applied, respectively)')
    listing = sub.add_parser('causes', help='list causes and their current root or disposition')
    listing.add_argument('--json', action='store_true', help='include event identities and retirement evidence')
    args = parser.parse_args()
    state = state_path()
    try:
        if args.command == 'record':
            if args.category == 'new-orders':
                print('The retired --category new-orders option does not record a correction.')
                return
            _, notes = record(state, args.level, args.cause, args.text, args.task, args.target,
                              event_id=args.event_id, source=args.source)
            for note in notes:
                print(note)
        elif args.command == 'link':
            link(state, args.cause, args.task)
        elif args.command == 'retire':
            retire(state, args.cause, args.event, json.loads(args.evidence.read_text(encoding='utf-8')))
        else:
            print_causes(rows(state / 'nudges.jsonl'), args.json)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
