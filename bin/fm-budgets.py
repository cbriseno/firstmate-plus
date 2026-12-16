#!/usr/bin/env python3
"""Behavior budgets: compare whole-system behavior with fixed limits.

Usage: python3 bin/fm-budgets.py table    compute and print; writes nothing
       python3 bin/fm-budgets.py check    compute, publish, alarm (watcher tick)
       python3 bin/fm-budgets.py limits   print the effective limits as JSON
       python3 bin/fm-budgets.py autonomy report the autonomy invariants as read-only JSON

Autonomy reads current waits, diagnostics and the latest budget sample. The
wait limit is FM_OWNED_WAIT_SECS (900 seconds by default, with the older
FM_READY_STALL_SECS accepted for compatibility). The result gives each
invariant a current value and a violation age. Unknown means that the source
cannot prove a value. The idle process-rate limit is
FM_AUTONOMY_IDLE_PROCESSES_PER_SEC (60 machine-wide forks per second).

It implements a manual procedure, in order: read the records the system already
writes, compute each measure over its window, and compare it with its limit.
`check` samples registered home ledgers through the bounded summary reader, then
writes STATE/budgets.json
(the current table, read by the Deck), appends one line per measure and hour to
STATE/budgets-history.jsonl (35 days kept), and for a measure over its limit
writes STATE/budget-<measure>.budget-alarm, a one-line reason that the watcher
queues as an actionable check for firstmate: at most one per measure per 24 h.
An alarm still exceeded 2 h later with no data/*/brief.md written since that
names the measure sends one fm-notify.py `budget-exceeded` notice per episode.
A measure with no samples is null ("unmeasured"), never within its limit.

Limits: the defaults below, overridden per installation by CONFIG/budgets.json
{"measures": {"<measure>": {"limit": N, "alarm": false}}}; tests read them
with `limits`, so tests and monitoring use the same numbers. A null limit keeps
the measure visible without a threshold or alarm.
Skip: FM_BUDGETS=0 disables `check`; "alarm": false keeps a measure measured.
Delivery and test-slot observations are included in the current snapshot.
The watcher routes overdue work and slot pressure as operational work and
rechecks it even if an earlier wake was acknowledged.

Paths follow FM_HOME (default: this checkout), FM_STATE_OVERRIDE,
FM_CONFIG_OVERRIDE and FM_DATA_OVERRIDE. Diagnostic-log measures come from
bin/fm-diag.sh's per-user log; wake presentation is filtered by home.
"""
import calendar
import datetime
import fcntl
import glob
import json
import os
import re
from collections import Counter
from pathlib import Path
import subprocess
import sys
import time

sys.dont_write_bytecode = True

from fm_integration import DEADLINE, snapshot as delivery_snapshot
from fm_test_slots import sample as slot_snapshot
from fm_nudge import budget as correction_budget, cause_of, corrections_on, rows as nudge_rows

# key: family, unit, window seconds, default limit, scope, meaning
MEASURES = {
    'primary_quiet_wakes_per_h': ('rate', 'wakes', 3600, 4, 'home', 'heartbeat and informational-summary wakes delivered to the primary; limit_idle applies while no worker is working'),
    'obligations_overdue_per_day': ('rate', 'obligations', 86400, 0, 'machine', 'mechanical obligations still unresolved after their deadline'),
    'worker_messages_per_h_max': ('rate', 'messages', 3600, 6, 'home', 'inbox messages to the busiest single worker; the first notice of a wait it declared is its own requested wake, not counted'),
    'wake_attention_p95_s': ('latency', 's', 3600, 600, 'home', 'p95 eligible wait until first presentation of wake rows'),
    'hook_run_p95_ms': ('latency', 'ms', 3600, 2000, 'machine', 'p95 of blocking hook runs'),
    'work_snapshot_p95_ms': ('latency', 'ms', 3600, 10000, 'machine', 'p95 of work snapshots'),
    'worker_zombies_sustained_max': ('accumulation', 'zombies', 900, 2, 'machine', 'fewest unreaped zombies a worker kept across 15 min, worst worker'),
    'state_growth_mb_per_day': ('accumulation', 'MB', 86400, 1, 'home', 'net growth of the state directory'),
    'home_summary_age_s': ('freshness', 's', 0, 900, 'home', 'age of the home summary when last read'),
    'task_usd_per_h_max': ('spend', 'USD', 3600, None, 'home', 'list-price spend of the costliest task in the last hour'),
    'usd_per_day': ('spend', 'USD', 86400, None, 'home', 'list-price spend of all tasks in the last 24 h'),
    'supervisor_interventions_per_day': ('rate', 'nudges', 86400, 0, 'home', 'corrections recorded today at every level'),
    'correction_causes_unrooted': ('accumulation', 'causes', 0, 0, 'home', 'correction causes with pending root-cause work'),
    'correction_causes_retired': ('accumulation', 'causes', 0, None, 'home', 'correction causes with all observations retired'),
    'correction_causes_total': ('accumulation', 'causes', 0, None, 'home', 'all recorded correction causes'),
}
DEFAULT_EXTRA = {'primary_quiet_wakes_per_h': {'limit_idle': 1},
                 'supervisor_interventions_per_day': {'alarm': False},
                 'wake_attention_p95_s': {'basis': 'eligible-to-first-presentation'}}
ALARM_EVERY = 86400
NOTIFY_AFTER = 7200
RELAPSE_WINDOW = 14 * 86400
HISTORY_DAYS = 35

ROOT = Path(__file__).resolve().parent.parent
HOME = Path(os.environ.get('FM_HOME') or ROOT)
STATE = Path(os.environ.get('FM_STATE_OVERRIDE') or HOME / 'state')
CONFIG = Path(os.environ.get('FM_CONFIG_OVERRIDE') or HOME / 'config')
DATA = Path(os.environ.get('FM_DATA_OVERRIDE') or HOME / 'data')


def diag_dir():
    if os.environ.get('FM_DIAGNOSTICS_HOME'):
        return Path(os.environ['FM_DIAGNOSTICS_HOME']) / 'firstmate'
    if sys.platform == 'darwin':
        return Path.home() / 'Library/Logs/Firstmate/Diagnostics/firstmate'
    return Path(os.environ.get('XDG_STATE_HOME') or Path.home() / '.local/state') / 'firstmate/diagnostics/firstmate'


def load_json(path, default):
    try:
        return json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return default


def write_json(path, value):
    tmp = Path(f'{path}.tmp{os.getpid()}')
    tmp.write_text(json.dumps(value, indent=1, sort_keys=True) + '\n', encoding='utf-8')
    os.replace(tmp, path)


def limits():
    over = load_json(CONFIG / 'budgets.json', {}).get('measures', {})
    out = {}
    for key, (family, unit, window, limit, scope, meaning) in MEASURES.items():
        item = dict(limit=limit, alarm=True, unit=unit, window_s=window, family=family, scope=scope, meaning=meaning)
        item.update(DEFAULT_EXTRA.get(key, {}))
        if isinstance(over.get(key), dict):
            item.update({k: v for k, v in over[key].items() if k in ('limit', 'limit_idle', 'alarm')})
        out[key] = item
    return out


def lines_newest_first(path, block=1 << 20):
    try:
        handle = open(path, 'rb')
    except OSError:
        return
    with handle:
        handle.seek(0, os.SEEK_END)
        end, rest = handle.tell(), b''
        while end > 0:
            start = max(0, end - block)
            handle.seek(start)
            chunk = handle.read(end - start) + rest
            parts = chunk.split(b'\n')
            rest = parts.pop(0) if start else b''
            for raw in reversed(parts):
                if raw:
                    yield raw
            end = start
        if rest:
            yield rest


def diag_events(since, retain):
    """Read recent events and any retained event type from both log files."""
    cutoff = time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(since))
    out = []
    for name in ('events.jsonl', 'events.1.jsonl'):
        for raw in lines_newest_first(diag_dir() / name):
            try:
                event = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            if str(event.get('t', '')) >= cutoff or event.get('e') == retain:
                out.append(event)
    return out


def p95(values):
    values = sorted(v for v in values if isinstance(v, (int, float)))
    return values[max(0, -(-len(values) * 95 // 100) - 1)] if len(values) >= 5 else None


def pending_wake_attention(now, limit):
    if limit is None:
        return ''
    try:
        clocks = (STATE / '.wake-presented').read_text(encoding='utf-8').splitlines()
        queue = (STATE / '.wake-queue').read_bytes().splitlines()
    except (OSError, ValueError):
        return ''
    waiting = {}
    for line in clocks:
        fields = line.split()
        if (len(fields) == 3 and fields[1] == '0' and len(fields[2]) <= 11
                and fields[2].isascii() and fields[2].isdigit()):
            age = now - int(fields[2])
            if int(fields[2]) > 0 and age > limit:
                waiting[fields[0].encode('ascii', errors='ignore')] = age
    if not waiting:
        return ''
    pending = {}
    for line in queue:
        fields = line.split(b'\t', 4)
        if len(fields) >= 5:
            row = b'-'.join(fields[:2])
            if row in waiting:
                pending[row] = waiting[row]
    if not pending:
        return ''
    oldest = max(pending, key=pending.get)
    return (f'; {len(pending)} queued past {limit} s since last known eligibility'
            f' (oldest row {oldest.decode("ascii")}, {pending[oldest]} s)')


def wake_attention(events, now, window, limit):
    try:
        home_id = subprocess.check_output(
            ['bash', str(ROOT / 'bin/fm-diag.sh'), 'id', f'home:{HOME.resolve()}'],
            stderr=subprocess.DEVNULL, text=True, timeout=5).strip() if (diag_dir() / '.salt').is_file() else ''
    except (OSError, subprocess.SubprocessError):
        home_id = ''
    first = {}
    for event in events:
        row = event.get('row')
        if not home_id or event.get('home') != home_id or not isinstance(row, str):
            continue
        presented = event.get('presented_at')
        if type(presented) is not int:
            stamp = event.get('t')
            if not isinstance(stamp, str):
                continue
            try:
                presented = datetime.datetime.fromisoformat(stamp.replace('Z', '+00:00')).timestamp()
            except ValueError:
                continue
        if presented > now + 1:
            continue
        # An actor or generation may prove the same row again. Select the
        # first evidence before applying the presentation window.
        if row not in first or presented < first[row][0]:
            first[row] = (presented, event)
    local = [event for presented, event in first.values() if presented >= now - window]
    samples = []
    legacy = 0
    for event in local:
        age = event.get('eligible_age_s')
        if 'presented_at' not in event and event.get('held') != 1:
            age = event.get('age_s')
            legacy += type(age) is int and age >= 0
        if type(age) is int and age >= 0:
            samples.append((age, event))
    value = p95(age for age, _ in samples)
    detail = f'{len(local)} first presentations; {len(samples)} timed'
    if legacy:
        detail += f'; {legacy} legacy samples from enqueue'
    if len(local) > len(samples):
        detail += f'; {len(local) - len(samples)} without an eligibility clock'
    if value is not None:
        sample = next(event for age, event in samples if age == value)
        statistic = 'maximum' if len(samples) < 20 else 'p95'
        detail += (f'; {statistic} at presentation in {home_id}, actor {sample.get("actor")},'
                   f' row {sample.get("row")}, proof {sample.get("proof", "legacy")},'
                   f' total age {sample.get("age_s", "unknown")} s')
    detail += pending_wake_attention(now, limit)
    return value, detail


def fleet_working():
    for meta in STATE.glob('*.meta'):
        if meta.with_suffix('.parked').exists():
            continue
        try:
            last = meta.with_suffix('.status').read_text(encoding='utf-8', errors='replace').strip().splitlines()[-1]
        except (OSError, IndexError):
            continue
        if last.startswith('working'):
            return True
    return False


def quiet_wakes(since):
    ended = {}
    try:
        for row in (STATE / '.watch-cycle-exits.log').read_text(errors='replace').splitlines():
            fields = dict(part.split('=', 1) for part in row.split('\t') if '=' in part)
            ident = fields.get('lock_before', '').split('|identity:', 1)[-1]
            if fields.get('ended_at', '').isdigit():
                ended.setdefault(ident, int(fields['ended_at']))
    except OSError:
        return None, 'no watcher cycle log'
    count = matched = 0
    try:
        rows = (STATE / '.watch-deliveries.log').read_text(errors='replace').splitlines()
    except OSError:
        return None, 'no delivery log'
    for row in rows:
        parts = row.split('\t', 2)
        if len(parts) < 3 or ended.get(parts[1], 0) < since:
            continue
        matched += 1
        count += parts[2].startswith(('heartbeat', 'check: informational summary'))
    return count, f'{count} quiet of {matched} wakes delivered in the window'


# bin/fm-watch.sh paused_until_resume opens this notice (older installations
# wrote the second form) and ends it with "Pause: <the declared status line>".
WAIT_NOTICES = ('Your declared pause condition has been reached.', 'Your declared pause deadline has arrived.')


def worker_messages(since):
    """Count each worker's inbox records in the window.

    Every message that reached a worker is an inbox record, including Lavish
    results delivered to their owner (bin/fm-procevent.sh), so procevent-inbox
    results are not counted again. The first notice of a declared wait is the
    wake the worker asked for; a repeated notice of the same wait still counts.
    """
    counts, first, waits = {}, {}, {}
    for path in glob.glob(str(STATE / '*.inbox' / '*.msg')) + glob.glob(str(STATE / '*.inbox' / 'handled' / '*.msg')):
        task = Path(path.split('.inbox', 1)[0]).name
        try:
            head, _, body = Path(path).read_text(errors='replace').partition('\n--\n')
            at = next(line[3:] for line in head.splitlines() if line.startswith('at='))
            stamp = calendar.timegm(time.strptime(at, '%Y-%m-%dT%H:%M:%SZ'))
        except (OSError, StopIteration, ValueError):
            continue
        wait = body.startswith(WAIT_NOTICES) and body.partition('Pause: ')[2].strip()
        if wait and (stamp, path) < first.get((task, wait), (stamp + 1, '')):
            first[(task, wait)] = (stamp, path)
        if stamp >= since:
            counts.setdefault(task, []).append((path, wait))
    for task, records in counts.items():
        waits[task] = sum(1 for path, wait in records if wait and first[(task, wait)][1] == path)
        counts[task] = len(records) - waits[task]
    if not any(counts.values()):
        return 0, 'no messages in the window'
    task = max(counts, key=counts.get)
    return counts[task], f'busiest worker {task} ({waits[task]} requested wait notices not counted)'


def spend(cache, now):
    """Refresh per-task USD from data/*/usage.json; keep one hour of samples."""
    usd = cache.setdefault('usd', {})
    samples = cache.setdefault('samples', {})
    for path in DATA.glob('*/usage.json'):
        task = path.parent.name
        try:
            mtime = path.stat().st_mtime
        except OSError:
            continue
        if usd.get(task, [None])[0] != mtime:
            total = sum(item.get('usd') or 0 for item in load_json(path, {}).get('by', []) if isinstance(item, dict))
            usd[task] = [mtime, round(total, 4)]
        if mtime >= now - 2 * 3600:
            series = samples.setdefault(task, [])
            series.append([now, usd[task][1]])
    worst, worst_task = 0.0, None
    for task, series in list(samples.items()):
        older = [s for s in series if s[0] <= now - 3600]
        series[:] = older[-1:] + [s for s in series if s[0] > now - 3600]
        if len(series) < 2 and (not series or series[0][0] < now - 2 * 3600):
            del samples[task]
            continue
        delta = series[-1][1] - series[0][1]
        if delta > worst:
            worst, worst_task = delta, task
    total = round(sum(v[1] for v in usd.values()), 4)
    return round(worst, 2), (f'costliest task {worst_task}' if worst_task else 'no spend in the window'), total


def state_producer(folder, name):
    """Stable categories only. Never publish a task identifier or path."""
    entry = folder or name
    if folder.endswith('.jobs'):
        return 'job_logs' if name.endswith('.log') else 'job_records'
    if entry.startswith(('fleet-ledger', '.fleet-ledger')) or entry.endswith('.fleet-ledger-offset'):
        return 'fleet_ledger'
    if entry.startswith(('procevent', '.procevent')):
        return 'process_events'
    if entry.startswith(('budgets', '.budgets', 'budget-')):
        return 'budgets'
    if entry.startswith(('.wake-', '.watcher-', '.claude-autoarm', '.primary-wake')):
        return 'wake_delivery'
    if entry.endswith('.status') or entry.startswith('.status-'):
        return 'status'
    if entry.endswith('.inbox') or entry in ('inbox', 'operational-inbox', 'x-inbox', 'steering-history', 'pending-replies'):
        return 'inboxes'
    if entry.endswith(('.hooks', '.hooks.json', '.claude-settings.json', '.git-hooks')) or entry == 'hooks':
        return 'hooks'
    if entry.endswith(('.control-relaunch', '.control-relaunch.meta-prior', '.control-relaunch.brief-prior',
                       '.control-relaunch.note', '.relay-result')) or entry.startswith('.relay-'):
        return 'handoffs'
    if entry.startswith('.branch-outcome') or entry.endswith('.branch-outcome-index'):
        return 'branch_outcomes'
    if not folder and name.endswith('.log'):
        return 'other_logs'
    return 'other'


def state_usage(path):
    totals = Counter()
    prefix = os.path.join(os.fspath(path), '')
    for base, _dirs, files in os.walk(path):
        folder = base[len(prefix):].split(os.sep, 1)[0]
        for name in files:
            try:
                totals[state_producer(folder, name)] += os.lstat(os.path.join(base, name)).st_size
            except OSError:
                pass
    return totals


def history(path):
    rows = []
    try:
        for line in path.read_text(encoding='utf-8').splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                pass
    except OSError:
        pass
    return rows


def day_ago(rows, key, now):
    old = [r['value'] for r in rows if r.get('key') == key and r.get('value') is not None and now - 90000 <= r.get('t', 0) <= now - 82800]
    return old[0] if old else None


def collect_home_summaries(now):
    env = dict(os.environ, FM_SNAPSHOT_SECONDMATES='0')
    try:
        result = subprocess.run([str(ROOT / 'bin/fm-fleet-snapshot.sh'), '--home-summary-observation'],
                                env=env, capture_output=True, text=True, check=True)
        observation = json.loads(result.stdout)
        if observation['schema'] == 'fm-home-summary-observation.v1':
            return observation
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError):
        pass
    return dict(schema='fm-home-summary-observation.v1', observed_epoch=now, complete=False,
                registry_complete=False, registered_count=None, routes=[], error='summary collection failed')


def summary_measure(row, observation):
    row['observation'] = observation
    if observation is None:
        legacy = load_json(STATE / '.home-summary-read.json', {})
        age = legacy.get('age_seconds') if isinstance(legacy, dict) else None
        if type(age) is int and age >= 0:
            row.update(value=age, exceeded=None, detail='legacy age sample without route evidence')
        return
    routes = observation['routes']
    ages = [route for route in routes if route['age_seconds'] is not None]
    oldest = max(ages, key=lambda route: route['age_seconds'], default=None)
    complete = observation['complete']
    if not routes and complete:
        row['detail'] = 'no registered home summaries'
        return
    detail = observation.get('error', '')
    if oldest is not None:
        age = oldest['age_seconds']
        detail = f'{oldest["id"]} via {oldest["source"]} ({oldest["outcome"]})'
        if oldest['host']:
            detail += f' on {oldest["host"]}'
        if row['limit'] is not None and age > row['limit']:
            row.update(value=age, exceeded=True)
        elif complete:
            row.update(value=age, exceeded=False if row['limit'] is not None else None)
    if not complete:
        unavailable = [f'{route["id"]} ({route["outcome"]})' for route in routes if route['outcome'] != 'read']
        if not observation['registry_complete'] or observation['registered_count'] != len(routes):
            unavailable.append('incomplete registry coverage')
        detail = f'{detail}; ' if detail else ''
        detail += 'coverage unknown: ' + ', '.join(unavailable)
    row['detail'] = detail


def compute(now, cache, rows, summary=None):
    lim = limits()
    # The first proof may be outside the reporting window or in the rotated
    # log. Keep it while deciding whether a recent proof is a replay.
    diagnostic_events = diag_events(now - 86400, retain='wake.present')
    hour_cutoff = time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(now - 3600))
    events = [event for event in diagnostic_events if str(event.get('t', '')) >= hour_cutoff]
    values = {}

    def by(name):
        return [e for e in events if e.get('e') == name]

    working = fleet_working()
    value, detail = quiet_wakes(now - 3600)
    values['primary_quiet_wakes_per_h'] = (value, detail + ('; fleet working' if working else '; fleet idle or paused'))
    # An open obligation is re-paged every period; count obligations, not pages.
    # Pages written before they carried an identity count one each.
    overdue = [e for e in diagnostic_events if e.get('e') == 'obligation.overdue']
    distinct = len({e.get('obligation') or i for i, e in enumerate(overdue)})
    diagnosed = any((diag_dir() / name).is_file() for name in ('events.jsonl', 'events.1.jsonl'))
    values['obligations_overdue_per_day'] = (distinct if diagnosed else None,
                                             f'{distinct} overdue obligations ({len(overdue)} pages)' if diagnosed else 'no diagnostic log')
    values['worker_messages_per_h_max'] = worker_messages(now - 3600)
    wake_limit = lim['wake_attention_p95_s']
    presentations = [e for e in diagnostic_events if e.get('e') == 'wake.present']
    values['wake_attention_p95_s'] = wake_attention(presentations, now, wake_limit['window_s'], wake_limit['limit'])
    # The asynchronous Stop owner can park for hours without blocking
    # a model call. Its wall clock belongs in diagnostics only.
    hooks = [e.get('ms') for e in by('hook.run') if e.get('hook') != 'stop-autoarm']
    values['hook_run_p95_ms'] = (p95(hooks), f'{len(hooks)} hook runs')
    snaps = [e.get('ms') for e in by('work.snapshot')]
    values['work_snapshot_p95_ms'] = (p95(snaps), f'{len(snaps)} snapshots')
    cutoff = time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(now - 900))
    per_task = {}
    for e in by('worker.procs'):
        if str(e.get('t', '')) >= cutoff and isinstance(e.get('zombies'), int):
            per_task.setdefault(e.get('task'), []).append(e['zombies'])
    sustained = {t: min(z) for t, z in per_task.items() if len(z) >= 2}
    values['worker_zombies_sustained_max'] = (max(sustained.values()) if sustained else None, f'{len(sustained)} workers sampled')
    # Reuse the existing state walk. Match aggregate and producer deltas
    # to the exact same hourly sample, including after an upgrade.
    usage = state_usage(STATE)
    state_bytes = sum(usage.values())
    sample = next((r for r in rows if r.get('key') == 'state_bytes' and type(r.get('value')) is int
                   and now - 90000 <= r.get('t', 0) <= now - 82800), {})
    previous_bytes = sample.get('value')
    values['state_growth_mb_per_day'] = (
        None if previous_bytes is None else round((state_bytes - previous_bytes) / 1e6, 2),
        f'state is {state_bytes / 1e6:.1f} MB')
    values['home_summary_age_s'] = (None, 'no home summary observation')
    worst, detail, usd_total = spend(cache, now)
    values['task_usd_per_h_max'] = (worst, detail)
    old = day_ago(rows, 'usd_total', now)
    values['usd_per_day'] = (None if old is None else round(max(0.0, usd_total - old), 2), f'{usd_total:.0f} USD recorded in total')

    today = datetime.date.fromtimestamp(now)
    ledger = nudge_rows(STATE / 'nudges.jsonl')
    gaps = Counter(str(cause_of(row) or 'historical unmapped') for row in corrections_on(ledger, today))
    values['supervisor_interventions_per_day'] = (
        sum(gaps.values()), ', '.join(f'{gap}: {count}' for gap, count in sorted(gaps.items()))
        or 'no mechanical interventions today')
    pending, retired, total, detail = correction_budget(ledger, HOME)
    values['correction_causes_unrooted'] = (
        pending, detail + '; link each to an open root task with bin/fm-nudge.sh link' if pending
        else 'no pending root-cause work')
    values['correction_causes_retired'] = (retired, 'all observations have verified retirement evidence')
    values['correction_causes_total'] = (total, 'including resolved and retired causes')

    table = {}
    for key, item in lim.items():
        value, detail = values[key]
        limit = item['limit_idle'] if key == 'primary_quiet_wakes_per_h' and not working else item['limit']
        exceeded = None if value is None or limit is None else value > limit
        table[key] = dict(item, value=value, limit=limit, exceeded=exceeded, detail=detail)
    summary_measure(table['home_summary_age_s'], summary)
    growth = table['state_growth_mb_per_day']
    growth['bytes_by_producer'] = dict(usage)
    baseline = sample.get('bytes_by_producer')
    if (isinstance(baseline, dict) and all(type(n) is int and n >= 0 for n in baseline.values())
            and sum(baseline.values()) == previous_bytes):
        categories = ('job_logs', 'job_records', 'fleet_ledger', 'process_events', 'budgets',
                      'wake_delivery', 'status', 'inboxes', 'hooks', 'handoffs',
                      'branch_outcomes', 'other_logs', 'other')
        if set(baseline).issubset(categories):
            delta = {key: usage[key] - baseline.get(key, 0) for key in categories}
            growth['delta_bytes_by_producer'] = delta
            growth['baseline_epoch'] = sample['t']
            largest = max(delta, key=delta.get)
            if delta[largest] > 0:
                growth['detail'] += f', largest increase {largest} +{delta[largest]} bytes'
    return table, {'state_bytes': state_bytes, 'usd_total': usd_total}


def print_table(table):
    print(f'{"measure":30} {"value":>10} {"limit":>8}  verdict    detail')
    for key, row in table.items():
        if row['value'] is None:
            verdict = 'unmeasured'
        elif row['limit'] is None:
            verdict = 'no limit'
        else:
            verdict = {True: 'EXCEEDED', False: 'ok', None: 'unknown'}[row['exceeded']]
        print(f'{key:30} {str(row["value"]):>10} {str(row["limit"]):>8}  {verdict:10} {row["detail"]}')


def print_operations(delivery, slots):
    if slots:
        print(f'Test runs: {slots["runs"]}, turns: {slots["slots"]}, in use: {slots["occupied"]}, '
              f'oldest wait (s): {slots["oldest_wait_s"]}, publication wait (s): {slots["priority_wait_s"]}')
    else:
        print('Test runs and turns: unmeasured')
    for project, data in delivery['projects'].items():
        scopes = {project: data, **{f'{project}/{key}': value for key, value in data['requests'].items()}}
        for name, clock in scopes.items():
            print(f'Integration {name}: age (s) {clock["since_s"]}, interval (s) {clock["between_s"]}')


def capture_operations(now):
    os.environ.setdefault('FM_HOME', str(HOME))
    delivery = delivery_snapshot(HOME, now)
    slots = slot_snapshot()
    return delivery, slots


def operational_alarm(now, cache, delivery, slots):
    overdue = delivery['overdue']
    alarm = STATE / 'budget-operational-progress.budget-alarm'
    companion = STATE / 'budget-operational-slots.budget-alarm'
    identity, reasons = [], []
    if overdue:
        first = overdue[0]
        task = first['tasks'][0]
        identity.extend([first['project'], first['request'], first['since'], task])
        reasons.append(f'integration overdue ({DEADLINE // 3600} h) for request {first["request"]}, '
                       f'project {first["project"]}, next task {task}; owner primary: {first["next_step"]}, '
                       'take the next authorized step or record the blocker, owner and next opportunity before acknowledging.')
    if slots and slots['runs'] > slots['slots']:
        identity.append('test-slots')
        reasons.append(f'{slots["runs"]} test runs for {slots["slots"]} host test slots; '
                       'owner primary: use the existing test priority for the captain’s next delivery '
                       'and reuse its live run before starting more tests.')
    if len(reasons) < 2:
        companion.unlink(missing_ok=True)
    if not identity:
        cache.pop('operational', None)
        alarm.unlink(missing_ok=True)
        return
    prior = cache.get('operational', {})
    next_check = prior.get('next', now) if prior.get('identity') == identity else now
    if next_check > now:
        return
    recheck = now + 1800
    until = time.strftime('%Y-%m-%dT%H:%MZ', time.gmtime(recheck))
    # Keep the original path for a single alarm. If both are due, host
    # pressure needs its own row in case the ship is parked before delivery.
    for path, reason in zip((alarm, companion), reasons):
        tmp = path.with_suffix('.tmp')
        tmp.write_text('check: ' + reason
                       + f' Evidence: {STATE}/budgets.json. Recheck by {until}.\n', encoding='utf-8')
        os.replace(tmp, path)
    cache['operational'] = dict(identity=identity, next=recheck)


def recent_commits():
    try:
        out = subprocess.run(['git', '-C', str(ROOT), 'log', '--since=24.hours.ago', '--format=%h', '-n', '12', 'HEAD'],
                             capture_output=True, text=True, timeout=10).stdout.split()
    except (OSError, subprocess.TimeoutExpired):
        return 'unknown'
    return ' '.join(out) or 'none'


def delegated(key, since):
    for brief in DATA.glob('*/brief.md'):
        try:
            if brief.stat().st_mtime >= since and key in brief.read_text(errors='replace'):
                return True
        except OSError:
            pass
    return False


def held_diagnoses(keys):
    """The documented delegation contract names the metric in an open brief.

    Only a current, explicitly deferred owner can suspend that metric.
    Missing or ambiguous evidence keeps delivery enabled. No diagnosis
    changes the independent clocks for delivery or test-slot pressure.
    """
    if not keys or not ((DATA / 'backlog.md').is_file() or (HOME / '.tasks.toml').is_file()):
        return {}
    from fm_delivery import canonical_read, general_pause_applies, read_text
    try:
        config = canonical_read({'config': read_text(HOME, '.tasks.toml', 65536)}) if (HOME / '.tasks.toml').is_file() else {}
        if config.get('backend', 'markdown') != 'markdown':
            return {}
        path = (config.get('markdown') or {}).get('path') or 'data/backlog.md'
        source = read_text(DATA, 'backlog.md') if path == 'data/backlog.md' else read_text(HOME, path)
        owners = {}
        for row in canonical_read({'text': source}):
            task = row.get('id', '')
            if row.get('state') not in ('queued', 'in_flight') or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9._-]*', task):
                continue
            kind = (row.get('hold') or {}).get('kind')
            if kind not in ('parked', 'standby', 'captain') and not (STATE / '.pause-general').is_file():
                continue
            try:
                brief = read_text(DATA, task + '/brief.md', 256 * 1024)
            except (OSError, ValueError):
                continue
            matches = keys.intersection(re.findall(r'[a-zA-Z0-9_]+', brief))
            if matches and (kind in ('parked', 'standby', 'captain') or general_pause_applies(HOME, task)):
                for metric in matches:
                    owners.setdefault(metric, task)
        return owners
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}


def check(now):
    cache = load_json(STATE / '.budgets-cache.json', {})
    hist_path = STATE / 'budgets-history.jsonl'
    rows = history(hist_path)
    table, counters = compute(now, cache, rows, collect_home_summaries(now))
    cache.pop('summary_recheck', None)
    delivery, slots = capture_operations(now)
    deferred = held_diagnoses({key for key, row in table.items() if row['exceeded'] and row['alarm']})
    episodes = cache['episodes'] = {key: episode for key, episode in cache.get('episodes', {}).items() if key in table}
    for key, row in table.items():
        ep = episodes.setdefault(key, {'alarms': []})
        if ep.get('basis') != row.get('basis'):
            ep = episodes[key] = dict(alarms=[], basis=row['basis'])
        ep['alarms'] = [a for a in ep.get('alarms', []) if a >= now - RELAPSE_WINDOW]
        released = ep.pop('diagnosis_task', None)
        if not row['exceeded']:
            ep.pop('since', None)
            ep.pop('notified', None)
            continue
        ep.setdefault('since', now)
        row['since'] = ep['since']
        if key in deferred:
            ep['diagnosis_task'] = row['diagnosis_task'] = deferred[key]
            row['notice_held'] = True
            continue
        if row['alarm'] and (released or not (ep['alarms'] and ep['alarms'][-1] > now - ALARM_EVERY)):
            if released:
                ep.pop('notified', None)
            relapse = (f'; relapse: {len(ep["alarms"])} earlier alarm(s) in 14 days - stop patching, have a fresh reviewer, routed by'
                       ' the dispatch matrix like any worker, read every producer of this measure and propose what to delete or merge') if ep['alarms'] else ''
            reason = (f'check: behavior budget exceeded: {key}={row["value"]} {row["unit"]} over limit {row["limit"]}'
                      f' since {time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(ep["since"]))} ({row["family"]}, {row["detail"]});'
                      f' commits in last 24h: {recent_commits()}{relapse}; review the listed task or create a root-cause task without asking the captain;'
                      f' name {key} in its brief; evidence {STATE}/budgets.json; skip: FM_BUDGETS=0, or "alarm": false for'
                      f' {key} in {CONFIG}/budgets.json')
            alarm = STATE / f'budget-{key}.budget-alarm'
            Path(f'{alarm}.tmp').write_text(reason + '\n', encoding='utf-8')
            os.replace(f'{alarm}.tmp', alarm)
            ep['alarms'].append(now)
        last = ep['alarms'][-1] if ep['alarms'] else None
        if last and not ep.get('notified') and now - last >= NOTIFY_AFTER and not delegated(key, last):
            text = f'Presupuesto excedido 2 h sin encargo: {key}={row["value"]} {row["unit"]} (límite {row["limit"]})'[:240]
            rc = subprocess.run([sys.executable, str(ROOT / 'bin/fm-notify.py'), '--home', str(HOME), '--event', 'budget-exceeded',
                                 '--text', text], capture_output=True, timeout=15).returncode
            ep['notified'] = [now, rc]
    hour = time.strftime('%Y-%m-%dT%HZ', time.gmtime(now))
    if cache.get('history_hour') != hour:
        keep = [r for r in rows if r.get('t', 0) >= now - HISTORY_DAYS * 86400]
        for saved in keep:
            if saved.get('key') == 'state_bytes' and saved.get('t', 0) < now - 90000:
                saved.pop('bytes_by_producer', None)
        keep += [dict(hour=hour, t=now, key=k, value=r['value'], limit=r['limit'], basis=r.get('basis'))
                 for k, r in table.items()]
        for k, v in counters.items():
            entry = dict(hour=hour, t=now, key=k, value=v, limit=None)
            if k == 'state_bytes':
                entry['bytes_by_producer'] = table['state_growth_mb_per_day']['bytes_by_producer']
            keep.append(entry)
        tmp = Path(f'{hist_path}.tmp{os.getpid()}')
        tmp.write_text(''.join(json.dumps(r, sort_keys=True) + '\n' for r in keep), encoding='utf-8')
        os.replace(tmp, hist_path)
        cache['history_hour'] = hour
    write_json(STATE / 'budgets.json', dict(schema='fm-budgets.v1', generated_epoch=now,
                                            generated=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now)),
                                            measures=table, integration=delivery, test_slots=slots))
    operational_alarm(now, cache, delivery, slots)
    _, cache['autonomy'] = autonomy(now, cache.get('autonomy'), events=[])
    write_json(STATE / '.budgets-cache.json', cache)
    return table


def autonomy(now, previous, events=None):
    from fm_autonomy import inspect
    if events is None:
        events = diag_events(now - 3600, retain=None)
    return inspect(STATE, CONFIG, now, previous, events, fleet_working())


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else ''
    now = int(time.time())
    if command == 'limits':
        print(json.dumps(limits(), indent=1, sort_keys=True))
    elif command == 'held-alarms':
        print(' '.join(sorted(held_diagnoses(set(MEASURES)))))
    elif command == 'table':
        previous = load_json(STATE / 'budgets.json', {}).get('measures', {}).get('home_summary_age_s', {})
        print_table(compute(now, load_json(STATE / '.budgets-cache.json', {}),
                            history(STATE / 'budgets-history.jsonl'), previous.get('observation'))[0])
        print_operations(*capture_operations(now))
    elif command == 'autonomy':
        cache = load_json(STATE / '.budgets-cache.json', {})
        report, _ = autonomy(now, cache.get('autonomy'))
        print(json.dumps(dict(schema='fm-autonomy.v1', generated_epoch=now, invariants=report),
                         indent=2, sort_keys=True))
    elif command == 'check':
        if os.environ.get('FM_BUDGETS', '1') == '0':
            return 0
        # The ordinary tick is detached. Serialize it with manual checks so
        # observation, history and alarm decisions advance together.
        with (STATE / '.budgets-check.lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0
            print_table(check(now))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
