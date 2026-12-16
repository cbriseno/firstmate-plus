#!/usr/bin/env python3
"""Review current-home workers and preserve verified absent registrations.

Usage: fm-overseer-observations.py worker-review STATE MAX-AGE-SECONDS [--defer-to-pass] [--blocking [--at-stop]]
       fm-overseer-observations.py worker-preserve STATE TASK GENERATION --reason TEXT
       fm-overseer-observations.py worker-wait STATE TASK GENERATION
           --requirement TEXT --owner NAME|none --condition TEXT --review-in SECONDS
Print one "task<TAB>reason" line per gap, including preserved registrations.
Without --at-stop every gap is listed on every run: that is the explicit
inspection. --blocking omits verified unchanged preservations and reviewed
waits until due.
The primary Stop guard adds --at-stop to remember the first linked brief and
launch observed after review, separately from the decision and deadline.
--at-stop also delivers terminal, directory and missing-pane advisories
once per primary session and unchanged
evidence (task, reason, registration, sample apart from its time and status
verb, live pane identity, backlog hold), remembered in
STATE/.worker-review-stop-notices. A finding whose evidence could not be read
(an expired, missing or unreadable observation, an unverifiable review, a
review that is due) keeps holding every Stop, and so does every finding when
the session lock or that record cannot be read or written.
A directory mismatch or terminal change is reported with the live terminal and
directory read separately. A terminal that differs from the one bound to the
launch is never accepted for a wait, and nothing here steers, rebinds,
restarts or closes a pane.
For a linked task, starting work and routine progress leave the wait open.
New results, decisions, blockers, holds and changes to the reviewed worker
or its instructions require another review. Notices name the evidence category.
worker-wait records a pending requirement, the person or task responsible
(or none), what will unblock it, and a positive interval to review it again.
It does not satisfy acceptance, finish a park, change a hold or steer a pane.
The lock-owning primary can preserve an absent registration by its spawn_gen
after reviewing the checkout and outstanding work. This writes only a review
record in STATE/worker-dispositions. It never closes or parks a worker.
--defer-to-pass leaves a launch or relaunch younger than three ages, which the
running worker pass has not sampled yet, to that pass.
The overseer role this file was named for is retired; the name stays for its
caller.
"""
import argparse
import datetime as dt
import fcntl
import functools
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


def cursor_age(state):
    cursor = state / '.watch-worker-inventory.cursor'
    try:
        published = int(cursor.stat().st_mtime)
    except OSError:
        return None
    return int(time.time()) - published


def read_sample(state, task, max_age, evidence=None):
    """Time each read after publication. Retry a stale snapshot once during rotation."""
    path = state / 'worker-inventory' / task
    for _ in range(2):
        if path.parent.is_symlink() or path.is_symlink():
            raise ValueError('invalid observation path')
        row = path.read_text().rstrip('\n').split('\t')
        sampled = int(row[0])
        cursor = cursor_age(state)
        now = int(time.time())
        # A rotating producer can renew the tail of a long pass later.
        limit = 3 * max_age if cursor is not None and 0 <= cursor <= max_age else max_age
        if 0 <= now - sampled <= limit:
            if len(row) == 7 and row[3] in ('cwd-mismatch', 'reused'):
                terminal = row.pop()
                if terminal == '-' or not re.fullmatch(r'[a-zA-Z0-9_.:-]+', terminal):
                    raise ValueError('invalid observed terminal')
                if evidence is not None:
                    evidence['terminal'] = terminal
            return row
    raise ReviewRequired(f'observation expired (sample={sampled} read={now} age={now - sampled} '
                         f'cursor_age={cursor if cursor is not None else "unavailable"} limit={limit})')


def park_refusal(state, task, generation):
    """Read only the watcher-recorded refusal for this launch, never pane output."""
    path = state / ('.obligation-park-' + task)
    if path.is_symlink() or not path.is_file():
        return ''
    lines = path.read_text().splitlines()
    if len(lines) >= 3:
        launch, _, detail = lines[2].partition(':')
        code, _, message = detail.partition(':')
        if launch == generation and code.isdecimal() and message.startswith('error:') and message.isprintable():
            return f'last refusal (exit {code}): {message[:240]}'
    return ''


def live_pane_identity(state, task, fields, timeout=5):
    """Read the live terminal and directory independently, without control.

    Return None for a confirmed absent pane, else (terminal, directory) with
    None for a value Herdr did not report usably. Nothing read here is bound
    to the launch or trusted for control.
    """
    session, _, pane = fields.get('window', '').partition(':')
    result = subprocess.run(['bash', '-c', '''
. "$1/fm-backend.sh" && fm_backend_validate_task_endpoint "$2" "$3" >/dev/null &&
    [ "$FM_BACKEND_VALIDATED_TARGET" = "$4:$5" ] &&
    . "$1/backends/herdr.sh" && fm_backend_herdr_worker_pane_identity "$4" "$5"
''', '_', str(BIN), str(state / (task + '.meta')), task, session, pane],
                            capture_output=True, text=True, timeout=timeout)
    line = result.stdout
    if result.returncode or not line.endswith('\n') or line.count('\n') != 1:
        raise ReviewRequired('live pane identity unavailable')
    line = line[:-1]
    if line == 'dead':
        return None
    terminal, separator, cwd = line.partition('\t')
    if not separator or '\t' in cwd or not terminal:
        raise ReviewRequired('live pane identity unavailable')
    return (None if terminal == '-' else terminal, None if cwd == '-' else cwd)


def identity_reader(state):
    """Share one short fallback budget across older inventory records."""
    results, stalled = {}, set()
    deadline = None

    def read(task, fields):
        nonlocal deadline
        if deadline is None:
            deadline = time.monotonic() + 2.0
        remaining = deadline - time.monotonic()
        session = fields.get('window', '').partition(':')[0]
        if task not in results:
            if session in stalled or remaining <= 0:
                results[task] = ReviewRequired('live pane identity unavailable')
            else:
                try:
                    results[task] = live_pane_identity(state, task, fields, remaining)
                except subprocess.TimeoutExpired:
                    stalled.add(session)
                    results[task] = ReviewRequired('live pane identity unavailable')
                except (ReviewRequired, OSError, subprocess.SubprocessError):
                    results[task] = ReviewRequired('live pane identity unavailable')
        if isinstance(results[task], Exception):
            raise results[task]
        return results[task]
    return read


def mismatch_reason(task, fields, presence, bound, identity, sampled=None):
    """Report the live terminal and directory separately for a mismatched sample.

    Return (reason or None for a verified return, live evidence, whether a
    directory wait may be recorded). The watcher keeps the terminal bound to
    the launch in the sample even when the directory differs, so only a live
    read shows a terminal replaced behind a directory mismatch.
    """
    directory_reason = 'pane foreground directory differs from the registered worktree'
    terminal_reason = 'pane terminal changed within the same launch'
    base = directory_reason if presence == 'cwd-mismatch' else terminal_reason
    if sampled:
        # The watcher has already read both fields from one Herdr response.
        # The extra identity must never become the terminal bound to this launch.
        if presence == 'reused' or bound not in ('', '-', sampled):
            reason = terminal_reason
            if presence == 'cwd-mismatch':
                reason += ', and its foreground directory is outside the registered worktree'
            return reason + '; verify the pane owner, a wait cannot rebind it', sampled, False
        return directory_reason, sampled, True
    try:
        live = identity(task, fields)
    except ReviewRequired:
        # The wait path verifies the live pane itself before recording.
        return base + '; live terminal identity unavailable', 'unavailable', presence == 'cwd-mismatch'
    if live is None:
        return base + '; the pane is now absent, recheck after the next observation', 'absent', False
    terminal, cwd = live
    tree = fields.get('worktree', '')
    try:
        inside = bool(cwd and os.path.isabs(tree) and Path(cwd).resolve() == Path(tree).resolve())
    except (OSError, RuntimeError):
        inside = False
    directory = 'unavailable' if cwd is None else 'registered' if inside else 'elsewhere'
    bound = bound if bound and bound != '-' else None
    if terminal is None:
        status = 'unavailable'
    elif bound is None:
        status = 'unbound'
    else:
        status = 'bound' if terminal == bound else 'changed'
    evidence = [status, terminal, directory]
    if presence == 'reused' or status == 'changed':
        reason = terminal_reason
        if directory != 'registered':
            reason += ', and its foreground directory is outside the registered worktree'
        return reason + '; verify the pane owner, a wait cannot rebind it', evidence, False
    if status == 'unavailable':
        return directory_reason + '; live terminal identity unavailable', evidence, False
    if directory == 'registered' and status == 'bound':
        # The same live evidence the watcher accepts as present.
        return None, evidence, False
    if directory == 'registered' or directory == 'unavailable':
        return base + '; no verified terminal and directory pair', evidence, False
    return directory_reason, evidence, True


def worker_review_gaps(state, max_age, defer_to_pass, pane_present, observed=None, identity=None):
    """Return all gaps and the observations eligible for an explicit review.

    observed, when given, collects each task's hold, fresh sample and live
    identity for the once-per-evidence Stop record.
    """
    gaps = []
    candidates = {}
    observed = {} if observed is None else observed
    identity = identity or identity_reader(state)
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    held = held_workers(home, state)
    scope_gone = scope_checker(state)
    for task, disposition in held.items():
        observed.setdefault(task, {})['hold'] = disposition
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
        reason = 'missing observation'
        entry = observed.setdefault(task, {})
        try:
            fields_sample = read_sample(state, task, max_age, entry)
            entry['sample'] = fields_sample
            _, generation, target, presence, _, *bound = fields_sample
            terminal = bound[0] if len(bound) == 1 else ''
            parked = state / (task + '.parked')
            saved = {}
            if parked.is_file() and not parked.is_symlink():
                try:
                    saved = worker_fields(parked, park_receipt=True)
                except (OSError, ValueError, UnicodeError):
                    gaps.append((task, 'unreadable or ambiguous park receipt'))
                    continue
                if saved.get('park_phase') != 'parked':
                    reason = 'worker parking is incomplete, verify the preserved checkpoint'
                    if (saved.get('park_phase') == 'stopping' and presence == 'dead'
                            and generation == expected_generation and target == fields.get('window')
                            and len(fields_sample) == 6):
                        candidates[task] = (fields, fields_sample, 'stopping')
                        refusal = park_refusal(state, task, generation)
                        if refusal:
                            reason += '. ' + refusal
                    gaps.append((task, reason))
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
            elif presence in ('cwd-mismatch', 'reused'):
                reason, entry['live'], eligible = mismatch_reason(
                    task, fields, presence, terminal, identity, entry.get('terminal'))
                if reason is None:
                    if held.get(task) != 'parked' and not confirmed_park:
                        continue
                    reason = 'parked worker still has a pane'
                elif eligible and not saved and len(fields_sample) == 6 and not parked.is_symlink():
                    candidates[task] = (fields, fields_sample, 'cwd-mismatch')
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
            if presence == 'dead' and reason != 'endpoint or launch changed':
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
                        candidates[task] = (fields, fields_sample, 'absent')
        except FileNotFoundError:
            pass
        except ReviewRequired as exc:
            reason = str(exc)
        except (OSError, ValueError, UnicodeError):
            reason = 'unreadable observation'
        # The running pass samples a new launch itself. Holding the primary's
        # turn for it made the primary repeat the pass by hand: 15 forced
        # reconciliations in one 85-minute session on 9 Dec.
        if defer_to_pass and reason in ('missing observation', 'endpoint or launch changed'):
            try:
                cursor = cursor_age(state)
                started = int(record.stat().st_mtime)
                if cursor is not None and 0 <= cursor <= max_age and 0 <= int(time.time()) - started <= 3 * max_age:
                    continue
            except OSError:
                pass
        gaps.append((task, reason))
    return gaps, candidates


def primary_owner(state):
    lock = state / '.lock'
    if state.is_symlink() or lock.is_symlink() or not lock.is_file():
        raise ValueError('a primary session lock is required')
    result = subprocess.run(['bash', '-c', '''
. "$1/fm-session-lock-lib.sh" && . "$1/fm-wake-lib.sh" &&
fm_session_lock_owned_by_self "$2"
''', '_', str(BIN), str(state)], capture_output=True, timeout=5)
    if result.returncode:
        raise ValueError('only the current primary can record a worker review')


def note_valid(note):
    return isinstance(note, str) and len(note) <= 500 and note.isprintable() and bool(note.strip())


def disposition_path(state, task):
    folder = state / 'worker-dispositions'
    path = folder / (task + '.json')
    if folder.is_symlink() or path.is_symlink():
        raise ValueError('unsafe disposition path')
    return path


def write_disposition(path, receipt):
    if len(json.dumps(receipt)) + 1 > 32768:
        raise ValueError('worker review exceeds the receipt size limit')
    path.parent.mkdir(mode=0o700, exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix='.review-')
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(receipt, stream)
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


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def reviewed_text(path, stamp):
    """Compare file content and permissions, independent of a touch or atomic rewrite."""
    from fm_delivery import read_text
    if stamp is None:
        return None
    text = read_text(path.parent, path.name)
    if input_stamp(path) != stamp or '\0' in text:
        raise ValueError('review input unreadable or changed while reading')
    return stamp[2:5], hashlib.sha256(text.encode()).hexdigest()


def linked_status(path, stamp):
    """Keep actionable declarations even when a routine update follows one."""
    from fm_delivery import read_text
    text = read_text(path.parent, path.name)
    if '\0' in text or tuple(input_stamp(path) or ()) != stamp:
        raise ValueError('linked status unreadable or changed while reading')
    result = subprocess.run(['bash', '-c', r'''
. "$1/fm-classify-lib.sh" || exit 1
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in *[![:space:]]*) ;; *) continue ;; esac
  status_line_verb "$line" verb || exit 1
  # An ordinary-looking pause can be a request to the primary. The shared
  # verb reader resolves it. A local review delivery has its own action.
  if [[ "${line%%:*}" == *'[review-action='* ]]; then
    verb=review
  else
    if [ "$verb" = working ] || status_is_paused "$line"; then continue; fi
    if [ "$verb" = note ] && ! status_is_captain_relevant "$line"; then continue; fi
  fi
  printf '%s\t%s\n' "$verb" "$line"
done
''', 'worker-review-status', str(BIN)], input=text, capture_output=True, text=True, timeout=5, check=True)
    # Only a known status verb may reach the reminder. Keep the
    # digest of every actionable event, including ones before the latest.
    event = 'routine'
    if result.stdout:
        event = result.stdout.rstrip('\n').rpartition('\n')[2].partition('\t')[0]
        if event not in ('done', 'failed', 'blocked', 'needs-decision', 'captain-held', 'resolved', 'review'):
            event = 'other'
    return [event, digest([stamp[2:5], result.stdout])]


def linked_evidence(key, row, paths, stamps, classify):
    """A repair can start or relaunch without clearing the prerequisite."""
    label = f'linked task {key}'
    binding = None
    if stamps[1]:
        fields = worker_fields(paths[1])
        if (fields.get('endpoint_task_id', key) != key or not SLUG.fullmatch(fields.get('spawn_gen', ''))
                or (row.get('kind') and fields.get('kind') != row['kind']) or input_stamp(paths[1]) != stamps[1]):
            raise ReviewRequired(f'{label} registration could not be verified')
        assignment = {name: fields.get(name) for name in ('kind', 'project', 'worktree', 'remote_host')}
        binding = digest([stamps[1][2:5], assignment])
    status = None
    if stamps[0]:
        status = classify(paths[0], tuple(stamps[0]))
        if status is None:
            raise ReviewRequired(f'{label} status could not be verified')
    facts = {
        'registration': binding,
        'backlog state': row.get('state'),
        'start date': digest(row['created']) if row.get('created') else None,
        'hold': digest(row.get('hold')),
        'assignment': digest({k: v for k, v in row.items() if k not in ('state', 'raw', 'hold', 'created')}),
        'status': status,
    }
    for name, path, stamp in zip(('acceptance', 'report', 'brief'), paths[2:], stamps[2:]):
        facts[name] = digest(reviewed_text(path, stamp)) if stamp else None
    if stamps != [input_stamp(path) for path in paths]:
        raise ReviewRequired(f'{label} changed during verification')
    return facts


def linked_observations(path, receipt):
    """Only the first verified additions under this decision are reusable."""
    from fm_delivery import read_text
    try:
        saved = json.loads(read_text(path.parent, path.name, 32768))
    except FileNotFoundError:
        return {}
    except (ValueError, OSError) as exc:
        raise ReviewRequired('linked launch observation could not be verified') from exc
    if not isinstance(saved, dict) or not isinstance(saved.get('review'), str):
        raise ReviewRequired('linked launch observation could not be verified')
    links = saved.get('links')
    if not isinstance(links, dict) or saved.get('digest') != digest([saved['review'], links]):
        raise ReviewRequired('linked launch observation could not be verified')
    if saved['review'] != digest(receipt):
        return {}  # A new primary review supersedes the old observations.
    for key, values in links.items():
        original = receipt['evidence']['linked'].get(key)
        if (not original or not isinstance(values, dict)
                or set(values) - {'brief', 'registration', 'backlog state', 'start date'}
                or any(name in values and original.get(name) is not None for name in ('brief', 'registration'))
                or ('backlog state' in values and
                    (original.get('backlog state') != 'queued' or values['backlog state'] != 'in_flight'))):
            raise ReviewRequired('linked launch observation conflicts with the reviewed assignment')
    return links


def remember_launches(state, receipt, path, previous, additions):
    """Never update the review itself. Reject a concurrent review or observation."""
    review = disposition_path(state, receipt['task'])
    primary_owner(state)
    with os.fdopen(os.open(review, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)) as stream:
        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if (json.load(stream) != receipt or linked_observations(path, receipt) != previous
                or not os.path.samestat(os.fstat(stream.fileno()), review.lstat())
                or not receipt['recorded_at'] <= time.time() < receipt['review_at']):
            raise ReviewRequired('worker review changed while checking the linked launch')
        links = dict(previous)
        for key, update in additions.items():
            links[key] = {**links.get(key, {}), **update}
        identity = digest(receipt)
        write_disposition(path, dict(review=identity, links=links, digest=digest([identity, links])))


def changed_evidence(previous, current, observed):
    """Report safe categories and separate the first ordinary launch from later changes."""
    changes = [name for name, value in current.items() if name != 'linked' and previous.get(name) != value]
    additions = {}
    for key in sorted(previous['linked'].keys() - current['linked'].keys()):
        changes.append(f'linked task {key} removed')
    for key, facts in current['linked'].items():
        old = previous['linked'].get(key)
        if old is None:
            changes.append(f'new linked task {key}')
            continue
        old = {**old, **observed.get(key, {})}
        starting = (old['backlog state'] == 'queued' and facts['backlog state'] == 'in_flight'
                    and facts['registration'] is not None)
        for label, value in facts.items():
            if old.get(label) == value:
                continue
            if ((label == 'registration' and old[label] is None)
                    or (label == 'brief' and old[label] is None and old['registration'] is None
                        and old['backlog state'] == 'queued')
                    or (label in ('backlog state', 'start date') and starting)):
                additions.setdefault(key, {})[label] = value
                continue
            if label == 'backlog state':
                label += ' is ' + ('in flight' if value == 'in_flight' else value or 'unavailable')
            if label == 'registration' and value is None:
                label += ' removed'
            if label == 'status' and value:
                if old.get(label) is None and value[0] == 'routine':
                    continue
                label += ' (' + value[0] + ')'
            changes.append(f'linked task {key} {label}')
    return changes, additions


def board_use(home, state, task, boards):
    """An owned board can stay open without a live listener."""
    if not boards:
        return []
    result = subprocess.run(['bash', str(BIN / 'fm-lavish-watch.sh'), 'in-use', task],
                            env=dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state)),
                            capture_output=True, text=True, timeout=5)
    active = sorted(result.stdout.splitlines())
    owned = {entry[0] for entry in boards}
    if result.returncode != (0 if active else 1) or not set(active).issubset(owned):
        raise ReviewRequired('board use unavailable, check the board before retrying')
    return [sorted(boards), active]


def foreground_identity(state, task, fields, sample):
    """Bind a mismatch to the live terminal and directory without controlling it."""
    worktree = Path(fields.get('worktree', ''))
    if not worktree.is_absolute() or not worktree.is_dir():
        raise ReviewRequired('verify the registered checkout before recording a directory wait')
    live = live_pane_identity(state, task, fields)
    if live is None:
        raise ReviewRequired('the live pane disappeared, recheck the launch')
    terminal, cwd = live
    if terminal is None:
        raise ReviewRequired('live terminal identity unavailable, verify the terminal identity before retrying')
    if sample[5] not in ('-', terminal):
        raise ReviewRequired('live terminal differs from the one bound to this launch, '
                             'verify the pane owner; a wait cannot rebind it')
    if cwd is None or Path(cwd).resolve() == worktree.resolve():
        raise ReviewRequired('foreground directory changed or unavailable, refresh the observation')
    return terminal, cwd


def interrupted_park(state, data, task, fields, row):
    path = state / (task + '.parked')
    stamp = input_stamp(path)
    note = data / task / 'park-note.md'
    if not stamp or not input_stamp(note) or not note.stat().st_size:
        raise ReviewRequired('keep the checkpoint intact, verify the journal and saved park note before retrying')
    saved = worker_fields(path, park_receipt=True)
    if (saved.get('park_phase') != 'stopping' or not fields.get('worktree')
            or any(saved.get(key) != fields[key] for key in ('spawn_gen', 'window', 'worktree'))
            or any(saved.get(key, fields.get(key)) != fields.get(key)
                   for key in ('backend', 'endpoint_task_id', 'herdr_session', 'herdr_pane_id'))):
        raise ReviewRequired('verify the interrupted checkpoint belongs to this launch before retrying')
    if (row.get('hold') or {}).get('kind') != 'parked':
        raise ReviewRequired('verify the parked backlog hold before deferring this checkpoint')
    return stamp, park_refusal(state, task, fields['spawn_gen'])


def review_context(home, state, data):
    """Share the read-only board lookup and slot index across preserved rows."""
    result = subprocess.run(['bash', str(BIN / 'fm-lavish-watch.sh'), 'owned'],
                            env=dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state)),
                            capture_output=True, text=True, timeout=5, check=True)
    owners = {}
    for line in result.stdout.splitlines():
        owner, artifact, status, pending = line.split('\t')
        owners.setdefault(owner, []).append((artifact, status, pending))
    rows = {row['id']: row for row in backlog_rows(home, data)}
    slots = {}
    for meta in sorted(state.glob('*.meta')):
        if meta.is_symlink() or not meta.is_file():
            continue
        for line in meta.read_text().splitlines():
            field, _, value = line.partition('=')
            if field in ('worktree', 'home') and value and os.path.isabs(value):
                slots.setdefault(os.path.realpath(value), []).append((meta.name, field))

    linked = {}

    # Several waits may share a prerequisite. A stalled or faulty classifier
    # gets one attempt per version and a fresh attempt on the next inventory.
    @functools.lru_cache(maxsize=None)
    def classify(path, stamp):
        try:
            return linked_status(path, stamp)
        except (OSError, ValueError, subprocess.SubprocessError):
            return None

    def fingerprint(task, fields, sample, wait=None, detailed=False):
        if not wait and task in owners:
            raise ReviewRequired('task owns an open review board')
        folder = data / task
        if folder.is_symlink() or (state / (task + '.inbox')).is_symlink():
            raise ValueError('unsafe task directory')
        paths = [(state / (task + suffix), label) for suffix, label in (
            ('.meta', 'worker registration'), ('.status', 'worker status'), ('.turn-ended', 'worker turn'))]
        paths.extend((folder / name, label) for name, label in (
            ('brief.md', 'brief'), ('acceptance.json', 'acceptance'), ('report.md', 'report'),
            ('park-note.md', 'park note'), ('handoff.md', 'handoff')))
        inbox = state / (task + '.inbox')
        try:
            paths.extend((path, 'inbox') for path in sorted(inbox.iterdir()) if path.name.endswith('.msg'))
        except FileNotFoundError:
            pass
        except OSError as exc:
            raise ReviewRequired('worker inbox could not be verified') from exc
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
                paths.append((tree.parent / '.fm-slot-owner', 'slot ownership'))
        # The sample time advances even when nothing else changes. Its age
        # and the current pane list are verified separately on every read.
        # Keep the original ordered digest for both kinds of older receipt.
        # New waits also bind each category separately, without saving paths,
        # messages or task content. A turn marker is itself a timed event.
        payload = [str(state.resolve()), task, fields, sample[1:], rows.get(task), slot]
        evidence = {}
        if detailed:
            evidence.update({'linked': {}, 'worker identity': digest(payload[:2]), 'pane observation': digest(sample[1:]),
                             'worker backlog': digest(rows.get(task)), 'checkout assignment': digest(slot)})
        stamps, messages = [], []
        for path, label in paths:
            try:
                stamp = input_stamp(path)
                stamps.append((str(path), stamp))
                if detailed:
                    if label == 'inbox':
                        messages.append((path.name, reviewed_text(path, stamp)))
                    elif label in ('worker turn', 'slot ownership'):
                        evidence[label] = digest(stamp)
                    else:
                        evidence[label] = digest(reviewed_text(path, stamp))
            except (ValueError, OSError) as exc:
                raise ReviewRequired(f'{label} could not be verified') from exc
        payload.append(stamps)
        if detailed:
            evidence['steering inbox'] = digest(messages)
        deadlines = []
        if wait:
            kind = wait['kind']
            if kind == 'stopping':
                payload.append(interrupted_park(state, data, task, fields, rows.get(task, {})))
                evidence['park checkpoint or refusal'] = digest(payload[-1])
            elif kind == 'cwd-mismatch':
                payload.append(foreground_identity(state, task, fields, sample))
                evidence['foreground terminal or directory'] = digest(payload[-1])
            payload.extend([kind, wait['requirement'], wait['owner'], wait['condition'],
                            board_use(home, state, task, owners.get(task))])
            evidence['wait terms'] = digest(payload[-5:-1])
            evidence['board use'] = digest(payload[-1])
            # Follow-up and owner work can be held or completed independently.
            dependencies = set(filter(None, re.split(r'[,\s]+', fields.get('followup_keys', ''))))
            if wait['owner'] != 'none' and wait['owner'] in rows:
                dependencies.add(wait['owner'])
            for key in sorted(dependencies | {task}):
                if not SLUG.fullmatch(key) or (data / key).is_symlink():
                    raise ReviewRequired('verify the linked follow-up record')
                row = rows.get(key, {})
                until = (row.get('hold') or {}).get('until')
                if until and dt.date.fromisoformat(until) > dt.date.today():
                    deadlines.append(int(dt.datetime.fromisoformat(until).timestamp()))
                if key != task:
                    inputs = [state / (key + '.status'), state / (key + '.meta'),
                              data / key / 'acceptance.json', data / key / 'report.md', data / key / 'brief.md']
                    try:
                        versions = [input_stamp(p) for p in inputs]
                        payload.append([key, row, versions])
                        if detailed:
                            if key not in linked or linked[key][0] != versions:
                                linked[key] = versions, linked_evidence(key, row, inputs, versions, classify)
                            evidence['linked'][key] = linked[key][1]
                    except ReviewRequired:
                        raise
                    except (OSError, ValueError, subprocess.SubprocessError) as exc:
                        raise ReviewRequired(f'linked task {key} evidence could not be verified') from exc
        return digest(payload), min(deadlines) if deadlines else None, evidence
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


def verify_pane(task, fields, kind, pane_present):
    session, _, pane = fields['window'].partition(':')
    if (fields.get('endpoint_task_id') != task or fields.get('herdr_session') != session
            or fields.get('herdr_pane_id') != pane):
        raise ReviewRequired('unverified pane registration')
    live = pane_present(fields['window'])
    if live is None:
        raise ReviewRequired('current pane state unavailable')
    if kind == 'cwd-mismatch':
        if not live:
            raise ReviewRequired('the live pane disappeared, recheck the launch')
    elif live:
        raise ReviewRequired('recorded pane is present again, verify its current owner')


def unchanged(state, task, fields, sample, kind, max_age):
    """A fresh timestamp alone is expected as the watcher rotates."""
    meta = state / (task + '.meta')
    return (not meta.is_symlink() and worker_fields(meta) == fields
            and read_sample(state, task, max_age)[1:] == sample[1:]
            and (input_stamp(state / (task + '.parked')) is not None) == (kind == 'stopping'))


def wait_summary(receipt):
    deadline = dt.datetime.fromtimestamp(receipt['review_at'], dt.timezone.utc).isoformat()
    return (f"requirement={receipt['requirement']}, owner={receipt['owner']}, "
            f"condition={receipt['condition']}, review_at={deadline}")


def record_review(args, candidates):
    state, task = args.state, args.task
    waiting = args.action == 'worker-wait'
    if task not in candidates:
        raise ValueError('verify a fresh matching pane or checkpoint observation before retrying')
    fields, sample, kind = candidates[task]
    if not SLUG.fullmatch(args.generation) or fields['spawn_gen'] != args.generation:
        raise ValueError('launch changed, review the current registration')
    receipt = dict(schema=1, task=task, generation=args.generation)
    if waiting:
        if not all(map(note_valid, [args.requirement, args.owner, args.condition])) or args.review_in <= 0:
            raise ValueError('supply the requirement, an owner or none, a condition and a positive review interval')
        receipt.update(schema=2, kind=kind, requirement=args.requirement, owner=args.owner, condition=args.condition)
    elif kind != 'absent' or not note_valid(args.reason):
        raise ValueError('only verified absences can be preserved, use worker-wait for pending work')
    else:
        receipt.update(reason=args.reason)

    primary_owner(state)
    path = disposition_path(state, task)
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    context = review_context(home, state, data)
    wait = receipt if waiting else None
    fingerprint, hold, evidence = context(task, fields, sample, wait, waiting)
    if not waiting:
        check_acceptance(home, state, data, task, fields['kind'])
    verify_pane(task, fields, kind, pane_checker())
    primary_owner(state)
    fresh_context = review_context(home, state, data)
    if ((fingerprint, hold, evidence) != fresh_context(task, fields, sample, wait, waiting)
            or not unchanged(state, task, fields, sample, kind, args.max_age)):
        raise ValueError('worker changed during review, recheck before retrying')
    now = int(time.time())
    receipt.update(recorded_at=now, fingerprint=fingerprint)
    if waiting:
        receipt.update(evidence=evidence, evidence_digest=digest([fingerprint, evidence]))
        deadline = now + args.review_in
        receipt['review_at'] = min(deadline, hold) if hold else deadline
        message = 'waiting: ' + wait_summary(receipt)
    else:
        message = 'preserved registration for ' + args.generation
    write_disposition(path, receipt)
    print(f'{task}: {message}, no task or checkout changes')


def read_disposition(path, task, generation, kind):
    if not path.is_file() or path.stat().st_size > 32768:
        return None
    receipt = json.loads(path.read_text())
    if (not isinstance(receipt, dict) or receipt.get('task') != task
            or receipt.get('generation') != generation or type(receipt.get('recorded_at')) is not int):
        raise ValueError('invalid worker disposition')
    if receipt.get('schema') == 1 and kind == 'absent' and note_valid(receipt.get('reason')):
        return receipt
    if (receipt.get('schema') == 2 and receipt.get('kind') == kind
            and all(note_valid(receipt.get(key)) for key in ('requirement', 'owner', 'condition'))
            and type(receipt.get('review_at')) is int and receipt['review_at'] > receipt['recorded_at']):
        wait_summary(receipt)  # Reject unrepresentable deadlines before rendering a reminder.
        if 'evidence' in receipt or 'evidence_digest' in receipt:
            evidence = receipt.get('evidence')
            if (not isinstance(evidence, dict) or not isinstance(evidence.get('linked'), dict)
                    or any(not SLUG.fullmatch(key) or not isinstance(facts, dict)
                           or not {'registration', 'backlog state', 'brief'}.issubset(facts)
                           for key, facts in evidence['linked'].items())
                    or receipt.get('evidence_digest') != digest([receipt.get('fingerprint'), evidence])):
                raise ValueError('invalid wait evidence')
        return receipt
    raise ValueError('invalid worker disposition')


def reviewed_gaps(state, gaps, candidates, pane_present, blocking, max_age, at_stop=False):
    """Leave every gap actionable unless all evidence still agrees."""
    home = Path(os.environ.get('FM_HOME') or state.parent)
    data = Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data')
    context = None
    for task, reason in gaps:
        if task not in candidates:
            yield task, reason
            continue
        fields, sample, kind = candidates[task]
        generation = fields['spawn_gen']
        wait = None
        try:
            path = disposition_path(state, task)
            receipt = read_disposition(path, task, generation, kind)
            if receipt:
                wait = receipt if receipt['schema'] == 2 else None
                verify_pane(task, fields, kind, pane_present)
                if context is None:
                    # A failed board query must not cost one timeout per worker.
                    context = False
                    context = review_context(home, state, data)
                if not context:
                    raise ValueError('board state unavailable')
                detailed = bool(wait and 'evidence' in wait)
                fingerprint, _, evidence = context(task, fields, sample, wait, detailed)
                if detailed:
                    linked_path = path.with_name('.linked-' + path.name)
                    observed = linked_observations(linked_path, receipt)
                    changes, additions = changed_evidence(wait['evidence'], evidence, observed)
                else:
                    changes = [] if fingerprint == receipt.get('fingerprint') else [
                        'legacy fingerprint cannot identify the changed input']
                if not unchanged(state, task, fields, sample, kind, max_age):
                    changes.append('worker registration, pane or park changed during verification')
                if wait and not wait['recorded_at'] <= time.time() < wait['review_at']:
                    reason += ' [review due]'
                elif not changes:
                    if detailed and at_stop and additions:
                        remember_launches(state, receipt, linked_path, observed, additions)
                    if not blocking:
                        detail = 'waiting: ' + wait_summary(wait) if wait else 'preserved: ' + receipt['reason']
                        yield task, reason + ' [' + detail + ']'
                    continue
                if changes:
                    reason += ' [reviewed evidence changed: ' + ', '.join(changes) + ']'
        except ReviewRequired as exc:
            reason = str(exc)
        except (OSError, ValueError, OverflowError, subprocess.SubprocessError):
            reason += ' [review could not be verified]'
        if wait:
            reason += ' [previous wait: ' + wait_summary(wait) + ']'
        if blocking and SLUG.fullmatch(generation):
            reason += ' [spawn_gen=' + generation + ']'
        yield task, reason


STOP_NOTICES = '.worker-review-stop-notices'
# The evidence behind these could not be read, or a reviewed deadline passed.
# They keep holding every Stop until resolved.
UNSETTLED = ('observation expired', 'missing observation', 'unreadable observation',
             'could not be verified', '[review due]', 'changed during')


def read_private(path, limit):
    """Read a small regular file without following a link or blocking."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError('not a regular file')
        content = stream.read(limit + 1)
    if len(content) > limit:
        raise ValueError('file too large')
    return content


def stop_session(state):
    """Identify the primary session holding the lock, or None when unproven."""
    try:
        lock = read_private(state / '.lock', 4096)
    except (OSError, ValueError):
        return None
    if not lock.strip():
        return None
    try:
        session = read_private(state / '.lock-session', 4096)
    except FileNotFoundError:
        session = b''
    except (OSError, ValueError):
        return None
    return hashlib.sha256(lock + b'\0' + session).hexdigest()


def notice_key(state, task, reason, observed):
    """Digest the evidence behind one finding, or None when it is unsettled."""
    if (not reason.startswith(('pane foreground directory differs', 'pane terminal changed',
                               'registered worker pane is absent, no matching park receipt'))
            or any(marker in reason for marker in UNSETTLED)):
        return None
    try:
        registration = hashlib.sha256(read_private(state / (task + '.meta'), 65536)).hexdigest()
    except FileNotFoundError:
        registration = None
    except (OSError, ValueError):
        return None
    entry = observed.get(task, {})
    sample = entry.get('sample')
    # The sample time and the worker's routine status verb change every pass.
    stable = None if sample is None else [sample[1:4], sample[5:]]
    # A review invalidated by changing evidence is a fresh obligation.
    if '[reviewed evidence changed:' in reason:
        return None
    return digest([task, reason, registration, stable, entry.get('live'), entry.get('hold')])


def stop_notices(state, findings, observed):
    """Deliver each settled finding once per primary session and evidence.

    A finding that clears and returns is delivered again. Any doubt about the
    session or the record delivers everything, as before.
    """
    # A deliberate hold silences an absent worker's reminder. No receipt is
    # synthesized and an explicit inventory still reports the discrepancy.
    findings = [(task, reason) for task, reason in findings if not (
        observed.get(task, {}).get('hold') in ('parked', 'captain', 'standby')
        and reason.startswith('registered worker pane is absent, no matching park receipt')
        and not any(marker in reason for marker in ('[review', '[previous wait:', 'unverified')))]
    session = stop_session(state)
    path = state / STOP_NOTICES
    if session is None or state.is_symlink() or path.is_symlink():
        return findings
    saved = None
    try:
        saved = json.loads(read_private(path, 1 << 20))
    except FileNotFoundError:
        pass
    except (OSError, ValueError, UnicodeError):
        saved = False
    seen = set()
    if (isinstance(saved, dict) and saved.get('schema') == 1 and saved.get('session') == session
            and isinstance(saved.get('notices'), list)):
        seen = {key for key in saved['notices'] if isinstance(key, str)}
    delivered, current = [], set()
    for task, reason in findings:
        key = notice_key(state, task, reason, observed)
        if key is None or key not in seen:
            delivered.append((task, reason))
        if key is not None:
            current.add(key)
    record = dict(schema=1, session=session, notices=sorted(current))
    if record != saved and (current or saved):
        try:
            if stop_session(state) != session:
                return findings
            fd, temporary = tempfile.mkstemp(dir=state, prefix='.worker-review-stop-')
            try:
                with os.fdopen(fd, 'w') as stream:
                    json.dump(record, stream)
                    stream.write('\n')
                os.replace(temporary, path)
            finally:
                Path(temporary).unlink(missing_ok=True)
        except OSError:
            return findings
    return delivered


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = parser.add_subparsers(dest='action', required=True)
    review = actions.add_parser('worker-review')
    holds = actions.add_parser('notice-holds')
    holds.add_argument('state', type=Path)
    review.add_argument('state', type=Path)
    review.add_argument('max_age', type=int)
    review.add_argument('--defer-to-pass', action='store_true')
    review.add_argument('--blocking', action='store_true')
    review.add_argument('--at-stop', action='store_true',
                        help='for a verified primary Stop: record first linked launches and deliver each finding once per evidence')
    preserve = actions.add_parser('worker-preserve')
    wait = actions.add_parser('worker-wait')
    for action in (preserve, wait):
        action.add_argument('state', type=Path)
        action.add_argument('task')
        action.add_argument('generation')
        action.set_defaults(max_age=900, defer_to_pass=False)
    preserve.add_argument('--reason', required=True)
    wait.add_argument('--requirement', required=True)
    wait.add_argument('--owner', required=True)
    wait.add_argument('--condition', required=True)
    wait.add_argument('--review-in', type=int, required=True, metavar='SECONDS')
    args = parser.parse_args()
    args.state = args.state.absolute()
    if args.action == 'notice-holds':
        # Use the canonical adapter's structured disposition. The supervisor
        # may read these again on release without clearing a single record.
        home = Path(os.environ.get('FM_HOME') or args.state.parent)
        dispositions = held_workers(home, args.state)
        print(' '.join(sorted(task for task, kind in dispositions.items()
                              if kind in ('parked', 'standby') and SLUG.fullmatch(task))))
        return
    if args.action == 'worker-review' and args.at_stop and not args.blocking:
        parser.error('--at-stop requires --blocking')
    pane_present = pane_checker()
    observed = {}
    gaps, candidates = worker_review_gaps(args.state, args.max_age, args.defer_to_pass, pane_present, observed)
    if args.action != 'worker-review':
        record_review(args, candidates)
        return
    findings = list(reviewed_gaps(args.state, gaps, candidates, pane_present,
                                  args.blocking, args.max_age, args.at_stop))
    if args.at_stop:
        findings = stop_notices(args.state, findings, observed)
    for task, reason in findings:
        print(task + '\t' + reason)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, OverflowError, subprocess.SubprocessError) as exc:
        sys.exit(f'worker review failed: {exc}')
