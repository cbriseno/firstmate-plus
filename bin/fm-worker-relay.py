#!/usr/bin/env python3
"""Worker turn-end adapter for relay-lite; Python 3.9/stdlib, Linux/macOS.

Usage: fm-worker-relay.py HOME STATE ID BUSY_GEN CHECKER
       fm-worker-relay.py --status HOME HARNESS MODEL
       fm-worker-relay.py --checker HOME  (print the available worker checker)
       fm-worker-relay.py --resume-check HOME STATE ID  (exit 0: resume fresh, reason printed)
Claude Stop and Codex notify call this with the current launch generation.
CHECKER selection honors FM_RELAY_CHECK. Homes with local configuration keep
their PATH or previously installed checker. Fresh homes use the bundled checker.
Thresholds and measurement belong exclusively to that checker. Missing inputs
emit the existing diagnostic event and leave the worker running.
Status probes the same checker with disposable worker measurements and reports
configured thresholds, not successful activation or a live measurement.

At the first reached limit, request the manual handoff note through fm-send.
At its next completed turn, a nonempty launch-specific note permits fm-control
relaunch with the recorded profile. Never act on terminal/held/parked work or a
retired generation. The hook publishes state/ID.relay-ready; the owning watcher
uses --dispatch HOME STATE to start control outside the retiring worker scope.
The request lock spans the control command. ID.relay-ready survives until
the generation's data/ID/relay-outcome-GEN.json and ID.relay-result are
published. After interruption --dispatch reconciles the existing attempt,
without repeating control. Only a matching transaction, one fresh active
session and a live validated endpoint confirm a successor. That proves endpoint
creation, not startup: the relay is launched only after the busy classifier
reports a harness-owned busy or idle record of the successor's generation (or,
for a Codex launch without rollout evidence, a turn end after arming). A
successor at a recognized startup dialog or still unverified stays starting:
ready marker, note and inbox stay pending, the same successor is rechecked
without repeating control or sending keys, and each blocker is announced once
(an unverified start only after a grace period). A done or failed task closes
its relay quietly so completed work is not reopened. A failed outcome
hands its note and checkpoint to supervision. A deferred outcome can retry
from the same generation. A parked worker uses the ordinary resume path.
An attempt still holding the request after five minutes gets one review
notice. This never signals the holder or authorizes a concurrent replacement.
A relay parked by native plan alignment has its own checked primary action.
A safe-point note with unavailable activity emits one actionable failure per
verdict through the existing request marker; busy waits, idle recovers.
Dispatch isolates malformed task records and markers. A timed-out activity
probe never authorizes control or interrupts another task's handoff.
fm-control exit 75 is retryable. A native Stop can retry immediately while
the watcher revisits a deferred relay from verified idle after a cooldown.
A blocked Herdr route reports once per change of reason in this generation.
A launch failure after exit points to the retained control checkpoint.
A turn that never ends never runs the callback: --dispatch checks each busy
Claude worker and every Codex worker at most once a minute (--midturn) and may
send the request; only a completed turn publishes the safe point.
Replacement spawn retires only obsolete automatic relay inbox requests.
sessions.jsonl owns history. Internal --request/--control
PID modes continue after the native callback exits, without reevaluating usage.
"""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from fm_relay_config import local_config, read_config

ROOT = Path(__file__).resolve().parent
DEFERRED_RETRY_SECS = 30
CONTROL_REVIEW_SECS = 300
STARTUP_RECHECK_SECS = 15
STARTUP_NOTICE_SECS = 120
# Sources written only by the harness itself after it accepted input. Seeds,
# recovery resets and classifier-only verdicts never prove a usable startup.
FIRST_INPUT_SOURCES = ('claude-hook', 'codex-rollout', 'codex-runtime', 'codex-hook', 'codex-appserver')


def deferred_retry_due(marker):
    try:
        return time.time() - marker.stat().st_mtime >= DEFERRED_RETRY_SECS
    except FileNotFoundError:
        return True


def checker_path(home):
    selected = os.environ.get('FM_RELAY_CHECK')
    if selected:
        return selected
    bundled = ROOT / 'fm_relay_check.py'
    has_bundle = bundled.is_file()
    override = local_config(home)
    if has_bundle and not override.is_file():
        return str(bundled)
    selected = shutil.which('relay-check')
    if selected:
        return selected
    installed = (Path(os.environ.get('XDG_DATA_HOME') or Path.home() / '.local/share')
        / 'firstmate-extensions/runtime/context-relay-lite/relay-check')
    extension_config = Path(home) / 'config/relay-lite.json'
    if installed.is_file() and (not has_bundle or override == extension_config):
        return str(installed)
    return str(bundled)


def relay_status(home, harness, model):
    """Ask the installed checker about this worker, independently of primary settings."""
    checker = checker_path(home)
    if harness not in ('claude', 'codex'):
        return 'unsupported harness'
    if not Path(checker).is_file():
        return 'checker missing'
    try:
        config = read_config(home)
    except (OSError, ValueError) as error:
        return 'configuration unavailable: ' + str(error)
    if config is None:
        return 'worker thresholds disabled (configuration absent)'
    if config.get('enabled') is False:
        return 'worker thresholds disabled'
    if not model or model == 'default':
        return 'requested model unknown; readiness unknown'
    with tempfile.TemporaryDirectory(prefix='fm-relay-status-') as tmp:
        transcript = Path(tmp) / 'session.jsonl'
        if harness == 'claude':
            transcript.write_text(json.dumps({'type': 'assistant', 'sessionId': 'probe',
                'message': {'model': model or 'claude', 'usage': {'input_tokens': 10,
                'cache_read_input_tokens': 0, 'cache_creation_input_tokens': 0, 'output_tokens': 1}}}) + '\n')
            payload = {'cwd': tmp, 'transcript_path': str(transcript), 'statusline': {
                'session_id': 'probe', 'transcript_path': str(transcript),
                'model': {'id': model or 'claude'}, 'context_window': {'context_window_size': 200000}}}
        else:
            transcript.write_text(json.dumps({'type': 'session_meta', 'payload': {'id': 'probe', 'cwd': tmp}}) + '\n' +
                json.dumps({'type': 'turn_context', 'payload': {'model': model}}) + '\n' +
                json.dumps({'type': 'event_msg', 'payload': {'type': 'token_count', 'info': {
                    'total_token_usage': {'input_tokens': 10, 'cached_input_tokens': 0, 'output_tokens': 1,
                                          'reasoning_output_tokens': 0, 'total_tokens': 11},
                    'last_token_usage': {'input_tokens': 10, 'cached_input_tokens': 0, 'output_tokens': 1,
                                         'reasoning_output_tokens': 0, 'total_tokens': 11},
                    'model_context_window': 200000}}}) + '\n')
            payload = {'cwd': tmp, 'transcript_path': str(transcript)}
        try:
            result = subprocess.run([sys.executable, checker, '--json', home], input=json.dumps(payload),
                text=True, capture_output=True, timeout=10,
                env=dict(os.environ, FM_TASK_ID='relay-status-probe'))
            data = json.loads(result.stdout)
            if result.returncode or not isinstance(data, dict) \
                    or data.get('schema') != 'relay-lite.check.v1' or data.get('role') != 'worker' \
                    or data.get('harness') != harness or data.get('state') not in ('below', 'reached'):
                return 'checker unavailable or incompatible'
            if any(isinstance(data.get(k), (int, float)) and not isinstance(data.get(k), bool)
                   and data[k] > 0 for k in ('threshold_tokens', 'threshold_percent')):
                return 'ready for requested model; actual session measurement required'
            return 'worker thresholds disabled'
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return 'checker unavailable or incompatible'


def meta(state, task):
    return fields(state / (task + '.meta'))


def held_or_finished(state, task):
    if (state / (task + '.parked')).exists():
        return True
    status = state / (task + '.status')
    lines = status.read_text().splitlines() if status.exists() else []
    return bool(lines and re.match(r'^(done|failed|blocked|needs-decision|captain-held)\b', lines[-1]))


def task_closed(state, task):
    """A terminal report outranks a late relay verdict; never reopen it."""
    status = state / (task + '.status')
    if status.is_symlink() or not status.is_file():
        return False
    for line in reversed(status.read_text().splitlines()):
        if line.strip() and not re.match(r'^(note|resolved)\b', line):
            return bool(re.match(r'^(done|failed)\b', line))
    return False


def eligible(state, task, gen):
    record = meta(state, task)
    if (record.get('busy_gen') != gen or record.get('kind') not in ('ship', 'scout', 'host')
            or held_or_finished(state, task)):
        return None
    return record


def event(env, task, result, reason):
    try:
        subprocess.run(['bash', str(ROOT / 'fm-diag.sh'), 'emit', 'context.relay',
                        'task=' + task, 'result=' + result, 'reason=' + reason],
                       env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.SubprocessError):
        pass  # Diagnostics cannot overturn an already published result.


def publish_marker(path, message, *, only_missing=False):
    """Readers must see a complete generation even if the writer is interrupted."""
    with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, prefix='.relay-', delete=False) as stream:
        pending = Path(stream.name)
        try:
            stream.write(message)
            stream.flush()
            os.fsync(stream.fileno())
            if only_missing:
                try:
                    os.link(pending, path)
                except FileExistsError:
                    pass  # The native callback published its own safe point.
            else:
                os.replace(pending, path)
        finally:
            pending.unlink(missing_ok=True)


def status(state, task, message):
    # Session mechanics do not change the worker's declared intent or wait.
    publish_marker(state / (task + '.relay-result'), 'working: context relay ' + message)


def relay_data(home, state, task):
    try:
        record = meta(state, task)
    except FileNotFoundError:
        record = {}
    if record.get('sessions_file'):
        return Path(record['sessions_file']).parent
    return Path(os.environ.get('FM_DATA_OVERRIDE') or home / 'data') / task


def fields(path):
    """Reject ambiguous identities. Parking appends its final phase."""
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise ValueError('untrusted record')
    result = {}
    for line in path.read_text().splitlines():
        name, sep, value = line.partition('=')
        if sep:
            if name in result and name in ('task', 'phase', 'spawn_gen', 'busy_gen', 'relay_generation',
                                           'relaunch_tx', 'control_relaunch_tx', 'harness', 'window',
                                           'sessions_file', 'worktree', 'backend', 'endpoint'):
                raise ValueError('ambiguous record')
            result[name] = value
    return result


def confirmed_successor(env, state, task, data, attempt):
    """Require one new, current launch for this exact control transaction."""
    journal = state / (task + '.control-relaunch')
    checkpoint = fields(journal)
    previous = fields(state / (task + '.control-relaunch.meta-prior'))
    path = state / (task + '.meta')
    saved = fields(path)
    token = state / (task + '.busy-gen')
    gen = attempt['generation']
    new_gen, launch = saved.get('busy_gen'), saved.get('spawn_gen')
    tx = checkpoint.get('relaunch_tx')
    history = data / 'sessions.jsonl'
    if (checkpoint.get('task') != task or checkpoint.get('relay_generation') != gen
            or checkpoint.get('phase') not in ('complete', 'launching', 'failed:launching')
            or not tx or saved.get('control_relaunch_tx') != tx
            or previous.get('busy_gen') != gen or previous.get('spawn_gen') != attempt.get('source_launch')
            or not new_gen or new_gen == gen or token.read_text().strip() != new_gen
            or not launch or launch == previous.get('spawn_gen')
            or saved.get('harness') != previous.get('harness')
            or saved.get('worktree') != previous.get('worktree')
            or saved.get('worktree') != checkpoint.get('worktree')
            or saved.get('backend', 'tmux') != checkpoint.get('backend')
            or checkpoint.get('phase') == 'complete' and checkpoint.get('endpoint') != saved.get('window')
            or saved.get('sessions_file') != str(history) or history.is_symlink()
            or (state / (task + '.parked')).exists()):
        return None

    def one_launch():
        rows = [json.loads(line) for line in history.read_text().splitlines()]
        return (len(rows) == attempt['session_count'] + 1
                and rows[-1].get('launch') == launch and rows[-1].get('harness') == saved['harness']
                and rows[-1].get('status') == 'active'
                and not any(row.get('status') == 'active' or row.get('launch') == launch for row in rows[:-1]))

    if not one_launch():
        return None
    probe = subprocess.run(['bash', '-c',
        'source "$1/fm-backend.sh" && fm_backend_validate_task_endpoint "$2" "$3" >/dev/null && '
        'fm_backend_agent_state "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"',
        '_', str(ROOT), str(path), task], env=env, text=True, capture_output=True, timeout=15)
    if (probe.returncode or probe.stdout.strip() != 'alive' or not one_launch()
            or fields(path) != saved or fields(journal) != checkpoint or token.read_text().strip() != new_gen):
        return None
    return dict(spawn_gen=launch, busy_gen=new_gen, transaction=tx, endpoint=saved['window'])


def successor_readiness(env, state, task, successor):
    """Return ready, startup-dialog or startup-unverified for a confirmed successor.

    Only the shared busy classifier decides; the pane tail feeds its own
    launch-prompt backstop. Nothing here writes to the endpoint.
    """
    path = state / (task + '.meta')
    token = state / (task + '.busy-gen')
    gen = successor['busy_gen']
    try:
        saved = fields(path)
        if saved.get('busy_gen') != gen or token.read_text().strip() != gen:
            return 'startup-unverified'
        armed = token.stat().st_mtime
        probe = subprocess.run(['bash', '-c',
            'source "$1/fm-backend.sh" && source "$1/fm-busy-lib.sh" || exit 1\n'
            'fm_backend_validate_task_endpoint "$2" "$3" >/dev/null || exit 1\n'
            'tail=$(fm_backend_capture "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" 40 2>/dev/null) || tail=\n'
            'fm_busy_classify_meta "$2" "$3" "$4" "$tail"',
            '_', str(ROOT), str(path), task, str(state)], env=env, text=True, capture_output=True, timeout=20)
        verdict = probe.stdout.strip()
        turn = state / (task + '.turn-ended')
        notified = (saved.get('harness', '').startswith('codex') and not turn.is_symlink()
                    and turn.is_file() and turn.stat().st_mtime > armed)
        if probe.returncode or fields(path) != saved or token.read_text().strip() != gen:
            return 'startup-unverified'
    except (OSError, ValueError, subprocess.SubprocessError):
        return 'startup-unverified'
    if verdict == 'unknown launch-prompt':
        return 'startup-dialog'
    activity, _, source = verdict.partition(' ')
    if activity in ('busy', 'idle') and source in FIRST_INPUT_SOURCES:
        return 'ready'
    # Arming clears the turn notification; a Codex client without qualified
    # rollout evidence still reports each completed turn there.
    if verdict == 'unknown codex-unverified' and notified:
        return 'ready'
    return 'startup-unverified'


@contextmanager
def marker_guard(state):
    # A generation's request lock cannot serialize its marker with the next
    # generation. Hold this short lock only for local publication/retirement,
    # never while calling control, a backend or diagnostics.
    fd = os.open(state / '.worker-relay-markers.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'r+') as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        yield


def valid_generation(gen):
    return isinstance(gen, str) and bool(re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', gen))


def read_ready(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 65536:
        raise ValueError('invalid ready marker')
    row = json.loads(path.read_text())
    if (not isinstance(row, list) or len(row) != 3 or not valid_generation(row[0])
            or not isinstance(row[1], str) or '\0' in row[1]
            or type(row[2]) is not int or not 0 <= row[2] < 2**31):
        raise ValueError('invalid ready marker')
    return row


def publish_ready(ready, gen, checker, pid):
    with marker_guard(ready.parent):
        publish_marker(ready, json.dumps([gen, checker, pid]), only_missing=True)


def retire_ready_locked(ready, gen):
    try:
        with ready.open() as source:
            if json.load(source)[0] == gen and os.path.samestat(os.fstat(source.fileno()), ready.lstat()):
                ready.unlink(missing_ok=True)
    except FileNotFoundError:
        pass


def retire_ready(ready, gen):
    with marker_guard(ready.parent):
        retire_ready_locked(ready, gen)


class RelayOutcome:
    """One durable generation outcome. The ready marker covers interrupted publication."""

    def __init__(self, state, task, gen, data):
        self.task, self.gen = task, gen
        self.path = data / ('relay-outcome-' + gen + '.json')
        self.request = data / ('relay-request-' + gen)
        self.ready = state / (task + '.relay-ready')
        self.result = state / (task + '.relay-result')
        self.log = data / ('relay-control-' + gen + '.log')
        self.note = data / ('relay-note-' + gen + '.md')
        self.deferred = data / ('relay-deferred-' + gen)
        self.journal = state / (task + '.control-relaunch')
        self.record = dict(schema='fm-worker-relay.v1', task=task, generation=gen)
        if self.path.is_symlink() or (self.path.exists() and not self.path.is_file()):
            raise ValueError('invalid relay record')
        if self.path.exists():
            value = json.loads(self.path.read_text())
            if (not isinstance(value, dict) or any(value.get(k) != v for k, v in self.record.items())
                    or value.get('state') not in ('controlling', 'deferred', 'starting', 'launched', 'parked',
                                                  'failed', 'closed')
                    or 'notice' in value and not isinstance(value['notice'], str)):
                raise ValueError('unrelated relay record')
            self.record = value

    def write(self):
        publish_marker(self.path, json.dumps(self.record, sort_keys=True) + '\n')

    def finish(self, state, reason, message, **details):
        self.record.pop('review_required', None)
        self.record.update(state=state, reason=reason, **details)
        if message:
            self.record['notice'] = message
        with marker_guard(self.ready.parent):
            self.write()
            self.deliver_locked()

    def hold(self, reason, successor, message):
        """Keep the ready marker and pending handoff; announce each blocker once."""
        now = int(time.time())
        since = self.record.get('starting_since')
        announced = self.record.get('announced')
        if type(since) is not int or self.record.get('successor') != successor:
            since, announced = now, []
        if not isinstance(announced, list):
            announced = []
        due = message and reason not in announced and (
            reason == 'startup-dialog' or now - since >= STARTUP_NOTICE_SECS)
        self.record.pop('review_required', None)
        self.record.update(state='starting', reason=reason, successor=successor, starting_since=since,
                           announced=announced)
        with marker_guard(self.ready.parent):
            if due:
                publish_marker(self.result, message)
                announced.append(reason)
            self.write()

    def deliver_locked(self):
        if 'notice' in self.record:
            message = self.record.pop('notice')
            publish_marker(self.result, message)
            self.write()
        retire_ready_locked(self.ready, self.gen)

    def review_if_due(self):
        if (self.record.get('state') != 'controlling' or self.record.get('review_required')
                or time.time() - self.path.stat().st_mtime < CONTROL_REVIEW_SECS):
            return
        with marker_guard(self.ready.parent):
            # A controller that finished during the check owns the verdict.
            if json.loads(self.path.read_text()) != self.record:
                return
            message = (f'failed: worker context relay {self.task} needs review; generation={self.gen}; '
                       f'control still pending; check the endpoint and controller before any retry; '
                       f'note={self.note}; diagnostic={self.log}')
            publish_marker(self.result, message)
            self.record.update(review_required=True, reason='control-still-pending')
            self.write()

    def missing_source(self):
        if not self.request.is_file() or not self.note.is_file() or held_or_finished(self.ready.parent, self.task):
            return None
        try:
            if not meta(self.ready.parent, self.task).get('busy_gen'):
                return 'source-generation-missing'
        except FileNotFoundError:
            return 'source-metadata-missing'
        return None

    def fail(self, reason):
        diagnostic = self.log if self.log.is_file() else self.path
        message = (f'failed: worker context relay {self.task} incomplete; diagnostic={diagnostic}; '
                   f'generation={self.gen}; reason={reason}; verify the endpoint before retrying; note={self.note}')
        try:
            if fields(self.journal).get('relay_generation') == self.gen:
                message += '; checkpoint=' + str(self.journal)
        except (OSError, ValueError):
            pass
        self.finish('failed', reason, message)


def reconcile(outcome, state, data, env, interrupted=False):
    task = outcome.task
    try:
        closed = task_closed(state, task)
    except (OSError, ValueError):
        closed = False
    if closed:
        outcome.deferred.unlink(missing_ok=True)
        outcome.finish('closed', 'task-finished', None)
        event(env, task, 'dropped', 'task-finished')
        return
    try:
        successor = confirmed_successor(env, state, task, data, outcome.record)
    except (OSError, ValueError, KeyError, IndexError, AttributeError, TypeError, subprocess.SubprocessError):
        successor = None
    readiness = successor_readiness(env, state, task, successor) if successor else None
    if readiness == 'ready':
        outcome.deferred.unlink(missing_ok=True)
        outcome.finish('launched', 'verified-successor',
                       f'working: worker context relay {task} replacement launched; first input verified; '
                       f'session history={data / "sessions.jsonl"}',
                       successor=successor)
        event(env, task, 'launched', 'safe-point')
    elif readiness:
        outcome.deferred.unlink(missing_ok=True)
        detail = ('is waiting at a startup dialog; answer it in the worker endpoint'
                  if readiness == 'startup-dialog' else
                  'has no verified first input yet; inspect the worker endpoint')
        prior = outcome.record.get('reason')
        outcome.hold(readiness, successor,
                     f'failed: worker context relay {task} blocked at startup; successor generation='
                     f'{successor["busy_gen"]} {detail}; automation sends no keys and will not relaunch; '
                     f'handoff note and inbox stay pending until it is ready; generation={outcome.gen}; '
                     f'note={outcome.note}')
        if prior != readiness:
            event(env, task, 'starting', readiness)
    else:
        reason = 'control-interrupted' if interrupted else (
            'control-relaunch-failed' if outcome.record.get('exit_code') else 'successor-unverified')
        outcome.fail(reason)
        event(env, outcome.task, 'incomplete', reason)


def run_control(home, state, task, gen, pid, env):
    data = relay_data(home, state, task)
    env['FM_DATA_OVERRIDE'] = str(data.parent)
    ready = state / (task + '.relay-ready')
    request_path = data / ('relay-request-' + gen)
    if not ready.is_file() or read_ready(ready)[0] != gen:
        return
    if not request_path.is_file() or request_path.is_symlink():
        if data.is_dir():
            RelayOutcome(state, task, gen, data).fail('request-unavailable')
        return
    with request_path.open('r') as request:
        try:
            fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        if not ready.is_file() or read_ready(ready)[0] != gen:
            return
        outcome = RelayOutcome(state, task, gen, data)
        prior = outcome.record.get('state')
        if 'notice' in outcome.record or prior in ('failed', 'parked', 'launched', 'closed'):
            with marker_guard(state):
                outcome.deliver_locked()
            return
        if prior in ('controlling', 'starting'):
            # The adapter died after reserving this launch, or its successor
            # has not finished startup. Never repeat the destructive command,
            # even if the old generation is still visible.
            reconcile(outcome, state, data, env, interrupted=prior == 'controlling')
            return
        try:
            record = eligible(state, task, gen)
        except FileNotFoundError:
            record = None
        if not record:
            reason = outcome.missing_source()
            if reason:
                outcome.fail(reason)
            else:
                retire_ready(ready, gen)
            return
        if not pid and not deferred_retry_due(outcome.deferred):
            retire_ready(ready, gen)
            return
        try:
            if not outcome.note.is_file() or outcome.note.is_symlink() or not outcome.note.read_text().strip():
                outcome.fail('handoff-unavailable')
                return
            rows = [json.loads(line) for line in Path(record['sessions_file']).read_text().splitlines()]
            current = [r for r in rows if r.get('status') == 'active']
            if (len(current) != 1 or not current[0].get('session')
                    or current[0].get('launch', record.get('spawn_gen')) != record.get('spawn_gen')):
                outcome.fail('session-unavailable')
                return
            if not wait_hook(pid):
                outcome.fail('hook-still-running')
                return
            if eligible(state, task, gen) != record:
                outcome.fail('launch-changed')
                return
            previous_wait = outcome.deferred.read_text().strip() if outcome.deferred.exists() else ''
            outcome.record.pop('exit_code', None)
            outcome.record.pop('activity', None)
            outcome.record.update(state='controlling', reason='safe-point', source_launch=record.get('spawn_gen'),
                                  session_count=len(rows))
            outcome.write()
            publish_marker(outcome.log, f'worker relay generation={gen} control started\n')
            # The foreground shell holds the same lease until control exits
            # even if this adapter dies. Close it before the worker launch so
            # no terminal server or long-lived successor can inherit it.
            fd = request.fileno()
            control = subprocess.run(['bash', '-c', f'bash "$@" {fd}>&-; exit $?', '_',
                str(ROOT / 'fm-control.sh'), task, 'relaunch', '--harness', record['harness'],
                '--model', record['model'], '--effort', record['effort'], '--relay-generation', gen],
                env=env, text=True, errors='replace', capture_output=True, pass_fds=(fd,))
            outcome.record['exit_code'] = control.returncode
            try:
                safe = subprocess.run([sys.executable, str(ROOT / 'fm-redact-log.py')],
                    input=control.stdout + control.stderr, text=True, capture_output=True, check=True).stdout
                publish_marker(outcome.log, f'worker relay generation={gen} control exit={control.returncode}\n' + safe)
            except (OSError, subprocess.SubprocessError):
                pass  # A log failure cannot replace the independently verified verdict.
            if control.returncode == 75 and eligible(state, task, gen):
                route = re.search(r'^deferred: Herdr relaunch cannot verify (presentation (?:parent|binding)) for ',
                                  control.stderr, re.MULTILINE)
                if route:
                    reason = route.group(1)
                    message = (f'failed: worker context relay {task} deferred; verify Herdr {reason}; '
                               f'worker still running; automatic retry pending; diagnostic={outcome.log}')
                    code = 'herdr-' + reason.replace(' ', '-')
                else:
                    reason = 'deferred'
                    contended = any(line.startswith('deferred: ') for line in control.stderr.splitlines())
                    code = 'relaunch-contended' if contended else 'background-work'
                    detail = ('relaunch deferred while another relaunch finishes' if contended else
                              'waiting for background work to finish')
                    message = f'working: context relay {detail}; diagnostic={outcome.log}'
                publish_marker(outcome.deferred, reason + '\n')
                outcome.finish('deferred', code, message if reason != previous_wait else None)
                event(env, task, 'deferred', code)
                return
            if control.returncode == 0 and control.stdout.strip() in (
                    'relay-parked ' + task, 'relay-parked ' + task + ' backlog-blocked'):
                parked = fields(state / (task + '.parked'))
                if parked.get('park_phase') == 'parked' and parked.get('spawn_gen') == record.get('spawn_gen'):
                    blocked = control.stdout.strip().endswith(' backlog-blocked')
                    code = 'backlog-blocked' if blocked else 'plan-alignment'
                    detail = 'until its backlog blockers clear' if blocked else 'for plan alignment'
                    outcome.deferred.unlink(missing_ok=True)
                    outcome.finish('parked', code, f'working: worker context relay {task} parked {detail}')
                    event(env, task, 'parked', code)
                    return
            reconcile(outcome, state, data, env)
        except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError, subprocess.SubprocessError) as error:
            if outcome.record.get('state') not in ('failed', 'parked', 'launched', 'deferred', 'starting', 'closed'):
                outcome.fail(type(error).__name__)


def wait_hook(pid):
    for _ in range(100):
        if pid == 0:
            return True
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(.1)
    return False


def recover_handoff(home, state, task, record, outcome):
    # Only the recorded request and note for this exact generation can
    # recover a missing native callback. A probe cannot grant a new identity.
    if (outcome.ready.exists() or outcome.note.is_symlink() or not outcome.note.is_file()
            or not outcome.note.read_text().strip() or not deferred_retry_due(outcome.deferred)
            or outcome.record.get('state') in ('failed', 'launched', 'parked', 'starting', 'closed')):
        return
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state))
    try:
        probe = subprocess.run(['bash', '-c',
            'source "$1/fm-backend.sh" && source "$1/fm-busy-lib.sh" && fm_busy_classify_meta "$2" "$3" "$4"',
            '_', str(ROOT), str(state / (task + '.meta')), task, str(state)],
            text=True, capture_output=True, env=env, timeout=15)
        verdict = probe.stdout.strip()
        if probe.returncode or not re.fullmatch(r'(?:idle|busy|unknown) [a-zA-Z0-9._-]{1,64}', verdict):
            verdict = 'probe-failed'
    except subprocess.TimeoutExpired:
        verdict = 'probe-timeout'
    except (OSError, ValueError, subprocess.SubprocessError):
        verdict = 'probe-failed'
    if verdict.startswith('busy ') or eligible(state, task, outcome.gen) != record:
        return
    if verdict.startswith('idle '):
        publish_ready(outcome.ready, outcome.gen, '', 0)
        return
    message = (f'failed: worker context relay {task} incomplete; activity={verdict}; '
               f'generation={outcome.gen}; note={outcome.note}')
    with outcome.request.open('r+') as request:
        try:
            fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        with marker_guard(state):
            if (outcome.ready.exists() or meta(state, task) != record
                    or request.read().strip() == message):
                return
            # Keep the request's existing one-notice-per-verdict contract.
            outcome.record.update(state='deferred', reason='activity-unavailable', activity=verdict)
            outcome.write()
            publish_marker(outcome.result, message)
            request.seek(0)
            request.truncate()
            request.write(message + '\n')
    event(env, task, 'incomplete', 'activity-unavailable')


def dispatch_task(home, state, task, checker):
    record = meta(state, task)
    gen = record.get('busy_gen')
    if not valid_generation(gen) or not record.get('sessions_file'):
        return
    data = Path(record['sessions_file']).parent
    request = data / ('relay-request-' + gen)
    if request.exists():
        if request.is_file() and not request.is_symlink() and eligible(state, task, gen):
            recover_handoff(home, state, task, record, RelayOutcome(state, task, gen, data))
        return
    busy = state / (task + '.busy-state')
    if record.get('harness') not in ('claude', 'codex') or not busy.is_file():
        return
    # Codex reports only completed turns. The checker reads its transcript
    # even during long turns, while Claude has a positive busy signal.
    if record.get('harness') == 'claude' and ' state=busy ' not in busy.read_text():
        return
    stamp = data / ('relay-midturn-' + gen)
    if not eligible(state, task, gen) or stamp.exists() and time.time() - stamp.stat().st_mtime < 60:
        return
    stamp.touch()
    env = dict(os.environ)
    env.pop('FM_WORKER_PROCESS_SCOPE', None)
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), home, state, task, gen, checker,
                      '--midturn'], env=env, start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def dispatch_ready(home, state, task, ready):
    gen, checker, pid = read_ready(ready)
    try:
        current = eligible(state, task, gen)
    except FileNotFoundError:
        current = None
    data = relay_data(home, state, task)
    outcome = RelayOutcome(state, task, gen, data)
    phase = outcome.record.get('state')
    if (not current and phase not in ('controlling', 'starting') and 'notice' not in outcome.record
            and not outcome.missing_source()):
        retire_ready(ready, gen)
        event(dict(os.environ, FM_HOME=str(home)), task, 'dropped', 'stale-safe-point')
        return
    if phase == 'starting' and time.time() - outcome.path.stat().st_mtime < STARTUP_RECHECK_SECS:
        return
    if outcome.request.is_file() and not outcome.request.is_symlink():
        with outcome.request.open('r') as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                outcome.review_if_due()
                return
    env = dict(os.environ)
    env.pop('FM_WORKER_PROCESS_SCOPE', None)
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), home, state, task,
                      gen, checker, '--control', str(pid)], env=env, start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def dispatch(home, state):
    checker = checker_path(home)
    for suffix in ('.meta', '.relay-ready'):
        for path in state.glob('*' + suffix):
            task = path.name[:-len(suffix)]
            if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
                continue
            try:
                if suffix == '.meta':
                    dispatch_task(home, state, task, checker)
                else:
                    dispatch_ready(home, state, task, path)
            except FileNotFoundError:
                continue  # A concurrent publication or teardown changed the inventory.
            except (OSError, ValueError, TypeError, KeyError, IndexError, RecursionError, subprocess.SubprocessError) as error:
                # Never trust an unreadable identity or abort unrelated relays.
                print(f'worker context relay {task} unavailable: {type(error).__name__}', file=sys.stderr)


def main():
    if sys.argv[1:2] == ['--inflight']:
        for path in Path(sys.argv[2]).glob('relay-request-*'):
            try:
                with path.open('r') as request:
                    try:
                        fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        sys.exit(0)
            except OSError:
                sys.exit(2)
        sys.exit(1)
    if sys.argv[1:2] == ['--resume-check']:
        # A parked chat already past its relay point is not worth resuming:
        # resuming re-sends its whole context and only relays a turn later.
        home, state, task = sys.argv[2:5]
        saved = dict(line.split('=', 1) for line in (Path(state) / (task + '.parked')).read_text().splitlines()
                     if '=' in line)
        rows = [json.loads(line) for line in Path(saved['sessions_file']).read_text().splitlines()]
        row = next((row for row in reversed(rows) if row.get('launch') == saved.get('spawn_gen')
                   and row.get('harness') == saved.get('harness') and row.get('session')), None)
        config = read_config(home)
        checker = checker_path(home)
        if not row or config is None or config.get('enabled') is False or not Path(checker).is_file():
            sys.exit(1)
        check = subprocess.run([sys.executable, checker, '--json', home],
                               input=json.dumps({'cwd': saved['worktree'], 'transcript_path': row['session']}),
                               text=True, capture_output=True, timeout=30,
                               env=dict(os.environ, FM_HOME=home, FM_STATE_OVERRIDE=state, FM_TASK_ID=task))
        result = json.loads(check.stdout) if check.returncode == 0 else {}
        if result.get('schema') == 'relay-lite.check.v1' and result.get('state') == 'reached':
            print('saved chat reached its context relay point (' + ', '.join(result.get('reached') or []) + ')')
            return
        sys.exit(1)
    if sys.argv[1:2] == ['--status']:
        home, harness, model = sys.argv[2:5]
        print('worker context relay (' + harness + ', requested model ' + (model or 'unknown') + '): ' +
              relay_status(home, harness, model))
        return
    if sys.argv[1:2] == ['--checker']:
        home = sys.argv[2]
        checker = checker_path(home)
        config = read_config(home)
        if Path(checker).is_file() and config is not None and config.get('enabled') is not False:
            print(os.path.abspath(checker))
        return
    if sys.argv[1:2] == ['--retire']:
        state, task, current_gen = sys.argv[2:5]
        inbox = Path(state) / (task + '.inbox')
        for message in inbox.glob('*.msg'):
            body = message.read_text().partition('\n--\n')[2]
            match = re.match(r'FIRSTMATE_RELAY_GENERATION=([a-zA-Z0-9._-]+)\n', body)
            # Legacy automatic requests carried generation in the note name.
            if not match and body.startswith('Context relay threshold reached. Finish the current operation safely, then write '):
                match = re.search(r'/relay-note-([a-zA-Z0-9._-]+)\.md ', body)
            if match and match[1] != current_gen:
                (inbox / 'handled').mkdir(exist_ok=True)
                message.rename(inbox / 'handled' / message.name)
        return
    if sys.argv[1:2] == ['--dispatch']:
        dispatch(Path(sys.argv[2]), Path(sys.argv[3]))
        return
    home, state, task, gen, checker = sys.argv[1:6]
    home, state = Path(home), Path(state)
    if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
        return
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state), FM_TASK_ID=task,
               FM_RELAY_CHECK=checker)
    if not valid_generation(gen):
        return
    mode = sys.argv[6:7]
    if mode == ['--control']:
        run_control(home, state, task, gen, int(sys.argv[7]), env)
        return
    record = eligible(state, task, gen)
    if not record:
        return
    rows = [json.loads(line) for line in Path(record['sessions_file']).read_text().splitlines()]
    current = next((row for row in reversed(rows) if row.get('status') == 'active'), {})
    if not current.get('session'):
        event(env, task, 'unknown', 'session-unavailable')
        return
    data = Path(record['sessions_file']).parent
    env['FM_DATA_OVERRIDE'] = str(data.parent)
    note = data / ('relay-note-' + gen + '.md')
    if mode in ([], ['--midturn']):
        midturn = bool(mode)
        if not midturn and (data / ('relay-request-' + gen)).exists() and note.exists() and note.read_text().strip():
            publish_ready(state / (task + '.relay-ready'), gen, checker, os.getpid())
            return
        config = read_config(home)
        if config is None or config.get('enabled') is False:
            return
        checker = checker or checker_path(home)
        payload = {'cwd': record['worktree'], 'transcript_path': current['session']}
        snapshot = state / (task + '.' + gen + '.claude-context.json')
        if record.get('harness') == 'claude' and snapshot.exists():
            payload['statusline'] = json.loads(snapshot.read_text())
        payload = json.dumps(payload)
        check = subprocess.run([sys.executable, checker, '--json', str(home)], input=payload,
                               text=True, capture_output=True, env=env, timeout=10)
        result = json.loads(check.stdout) if check.returncode == 0 else {}
        if result.get('schema') != 'relay-lite.check.v1' or result.get('state') != 'reached':
            if result.get('state', 'unknown') == 'unknown' and not midturn:
                event(env, task, 'unknown', result.get('reason') or 'checker-unavailable')
            return
        if note.exists() and note.read_text().strip():
            if not midturn:
                publish_ready(state / (task + '.relay-ready'), gen, checker, os.getpid())
            return
        subprocess.Popen([sys.executable, str(Path(__file__).resolve()), *sys.argv[1:6],
                          '--request', str(0 if midturn else os.getpid())], env=env, start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    if not wait_hook(int(sys.argv[7])):
        event(env, task, 'incomplete', 'hook-still-running')
        return
    # Serialize replayed callbacks and retain a successfully sent request for
    # this launch so another callback cannot queue the same handoff again.
    request = (data / ('relay-request-' + gen)).open('a+')
    try:
        fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return
    record = eligible(state, task, gen)
    if not record:
        return
    if mode == ['--request']:
        request.seek(0)
        if request.read():
            return
        message = (f'FIRSTMATE_RELAY_GENERATION={gen}\n'
                   f'This request applies only to generation {gen}. If task metadata busy_gen differs, '
                   'acknowledge this obsolete message and continue your assignment without waiting or writing its note. '
                   f'Context relay threshold reached. Finish the current operation safely, then write {note} '
                   'with objective, completed work, worktree/branch, evidence, remaining work, exact steering inbox '
                   'and external actions that must not be repeated. Background tasks still running delay the relaunch until they finish; '
                   'only jobs started through fm-task-job.py continue after it, and other temporary processes end. Acknowledge this message, end your turn and '
                   'start no new operation. The owning watcher will relaunch this task with that note. '
                   'Do not report done unless the actual assignment is complete.')
        sent = subprocess.run(['bash', str(ROOT / 'fm-send.sh'), task, message], env=env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if sent.returncode == 0:
            request.write('requested\n')
            request.flush()
        status(state, task, 'handoff requested' if sent.returncode == 0 else 'incomplete: inbox delivery failed')
        return


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
        print('worker context relay unavailable: ' + type(error).__name__, file=sys.stderr)
        if len(sys.argv) >= 6 and not sys.argv[1].startswith('--'):
            publish_marker(Path(sys.argv[2]) / (sys.argv[3] + '.relay-result'),
                           'failed: worker context relay ' + sys.argv[3] + ' incomplete: ' + type(error).__name__)
