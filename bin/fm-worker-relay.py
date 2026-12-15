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
It waits for the hook to exit, then publishes ID.relay-result for the watcher's
event classification. Success is informative; failure wakes supervision.
A relay parked by native plan alignment has its own checked primary action.
A safe-point note with unavailable activity emits one actionable failure per
verdict through the existing request marker; busy waits, idle recovers.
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
    return dict(line.split('=', 1) for line in (state / (task + '.meta')).read_text().splitlines() if '=' in line)


def eligible(state, task, gen):
    record = meta(state, task)
    if record.get('busy_gen') != gen or record.get('kind') not in ('ship', 'scout', 'host'):
        return None
    if (state / (task + '.parked')).exists():
        return None
    status = state / (task + '.status')
    lines = status.read_text().splitlines() if status.exists() else []
    if lines and re.match(r'^(done|failed|blocked|needs-decision|captain-held)\b', lines[-1]):
        return None
    return record


def event(env, task, result, reason):
    subprocess.run(['bash', str(ROOT / 'fm-diag.sh'), 'emit', 'context.relay',
                    'task=' + task, 'result=' + result, 'reason=' + reason],
                   env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)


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
        home, state = sys.argv[2:4]
        # Recover a completed safe point even when the native callback was lost.
        for path in Path(state).glob('*.meta'):
            task = path.stem
            record = meta(Path(state), task)
            gen = record.get('busy_gen', '')
            data = Path(record.get('sessions_file', '/nonexistent')).parent
            note = data / ('relay-note-' + gen + '.md')
            if not gen or not (data / ('relay-request-' + gen)).exists() or not note.exists() or not note.read_text().strip():
                continue
            if not eligible(Path(state), task, gen) or not deferred_retry_due(data / ('relay-deferred-' + gen)):
                continue
            probe = subprocess.run(['bash', '-c',
                'source "$1/fm-backend.sh"; source "$1/fm-busy-lib.sh"; fm_busy_classify_meta "$2" "$3" "$4"',
                '_', str(ROOT), str(path), task, state], text=True, capture_output=True,
                env=dict(os.environ, FM_HOME=home, FM_STATE_OVERRIDE=state), timeout=15)
            if probe.returncode == 0 and probe.stdout.startswith('idle '):
                ready = Path(state) / (task + '.relay-ready')
                if not ready.exists():
                    publish_marker(ready, json.dumps([gen, '', 0]), only_missing=True)
            elif probe.returncode != 0 or not probe.stdout.startswith('busy '):
                message = ('failed: worker context relay ' + task + ' incomplete; activity=' +
                           (probe.stdout.strip() or 'probe-failed') + '; note=' + str(note))
                # Reuse the request lock and marker to report this verdict once.
                with (data / ('relay-request-' + gen)).open('r+') as request:
                    try:
                        fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        continue
                    if (Path(state) / (task + '.relay-ready')).exists():
                        continue  # A completed native callback already supplied the safe point.
                    if request.read().strip() != message:
                        request.seek(0)
                        request.truncate()
                        request.write(message + '\n')
                        publish_marker(Path(state) / (task + '.relay-result'), message)
                        event(dict(os.environ, FM_HOME=home), task, 'incomplete', 'activity-unavailable')
        checker = checker_path(home)
        for path in Path(state).glob('*.meta'):
            task = path.stem
            record = meta(Path(state), task)
            gen = record.get('busy_gen', '')
            busy = Path(state) / (task + '.busy-state')
            if record.get('harness') not in ('claude', 'codex') or not gen or not record.get('sessions_file') \
                    or not busy.exists():
                continue
            # Codex reports only completed turns, so its record never reads busy:
            # every relay on 8-9 Dec was Claude's while one Codex turn ran 13 hours
            # to 775K tokens. The checker's reading of the live transcript decides,
            # and a doorbell reaches a running Codex turn.
            if record.get('harness') == 'claude' and ' state=busy ' not in busy.read_text():
                continue
            data = Path(record.get('sessions_file', '/nonexistent')).parent
            stamp = data / ('relay-midturn-' + gen)
            if (data / ('relay-request-' + gen)).exists() or not eligible(Path(state), task, gen) \
                    or stamp.exists() and time.time() - stamp.stat().st_mtime < 60:
                continue
            stamp.touch()
            env = dict(os.environ)
            env.pop('FM_WORKER_PROCESS_SCOPE', None)
            subprocess.Popen([sys.executable, str(Path(__file__).resolve()), home, state, task, gen, checker,
                              '--midturn'], env=env, start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for ready in Path(state).glob('*.relay-ready'):
            task = ready.name[:-len('.relay-ready')]
            gen, checker, pid = json.loads(ready.read_text())
            try:
                current = eligible(Path(state), task, gen)
            except OSError:
                current = None  # The task record is gone with its launch.
            if not current:
                # A later launch, a park or a final status ended the chat this
                # safe point belonged to. Left in place it would hold off
                # parking and closing forever.
                ready.unlink(missing_ok=True)
                event(dict(os.environ, FM_HOME=home), task, 'dropped', 'stale-safe-point')
                continue
            env = dict(os.environ)
            env.pop('FM_WORKER_PROCESS_SCOPE', None)
            subprocess.Popen([sys.executable, str(Path(__file__).resolve()), home, state, task,
                              gen, checker, '--control', str(pid)], env=env, start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    home, state, task, gen, checker = sys.argv[1:6]
    home, state = Path(home), Path(state)
    if not re.fullmatch(r'[a-zA-Z0-9_-][a-zA-Z0-9._-]*', task):
        return
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(state), FM_TASK_ID=task,
               FM_RELAY_CHECK=checker)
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
    deferred = data / ('relay-deferred-' + gen)
    mode = sys.argv[6:7]
    if mode in ([], ['--midturn']):
        midturn = bool(mode)
        if not midturn and (data / ('relay-request-' + gen)).exists() and note.exists() and note.read_text().strip():
            publish_marker(state / (task + '.relay-ready'), json.dumps([gen, checker, os.getpid()]))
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
                publish_marker(state / (task + '.relay-ready'), json.dumps([gen, checker, os.getpid()]))
            return
        subprocess.Popen([sys.executable, str(Path(__file__).resolve()), *sys.argv[1:6],
                          '--request', str(0 if midturn else os.getpid())], env=env, start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    # Release the native hook before sending the inbox doorbell or exit command.
    for _ in range(100):
        if int(sys.argv[7]) == 0:
            break
        try:
            os.kill(int(sys.argv[7]), 0)
        except ProcessLookupError:
            break
        time.sleep(.1)
    else:
        event(env, task, 'incomplete', 'hook-still-running')
        return
    # Serialize replayed callbacks and retain a successfully sent request for
    # this launch so another callback cannot queue the same handoff again.
    request = (data / ('relay-request-' + gen)).open('a+')
    try:
        fcntl.flock(request, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return
    if mode == ['--control']:
        ready = state / (task + '.relay-ready')
        if not ready.exists():
            return
        ready.unlink()
        if int(sys.argv[7]) == 0 and not deferred_retry_due(deferred):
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
    if mode != ['--control'] or not note.exists() or not note.read_text().strip():
        return
    try:
        previous_wait = deferred.read_text().strip()
    except FileNotFoundError:
        previous_wait = ''
    if not previous_wait:
        status(state, task, 'relaunching from session ' + current['session'] + '; note=' + str(note))
    # Keep command output in memory; logs and transcript content stay out of notices.
    control = subprocess.run(['bash', str(ROOT / 'fm-control.sh'), task, 'relaunch',
                              '--harness', record['harness'], '--model', record['model'],
                              '--effort', record['effort'], '--relay-generation', gen],
                             env=env, text=True, capture_output=True)
    log = data / ('relay-control-' + gen + '.log')
    with log.open('w') as stream:
        subprocess.run([sys.executable, str(ROOT / 'fm-redact-log.py')],
                       input=control.stdout + control.stderr, text=True, stdout=stream, check=True)
    if control.returncode == 75:
        # Keep the safe point, even when completion produces no Stop callback.
        route = re.search(r'^deferred: Herdr relaunch cannot verify (presentation (?:parent|binding)) for ',
                          control.stderr, re.MULTILINE)
        if route:
            reason = route.group(1)
            if previous_wait != reason:
                publish_marker(state / (task + '.relay-result'),
                               f'failed: worker context relay {task} deferred; verify Herdr {reason}; '
                               f'worker still running; automatic retry pending; diagnostic={log}')
                event(env, task, 'deferred', 'herdr-' + reason.replace(' ', '-'))
            publish_marker(deferred, reason + '\n')
            return
        deferred.write_text('deferred\n')
        # A contended lock names itself on a `deferred:` line; the exit picker
        # of background work does not.
        if any(line.startswith('deferred: ') for line in control.stderr.splitlines()):
            status(state, task, 'relaunch deferred while another relaunch finishes; diagnostic=' + str(log))
            event(env, task, 'deferred', 'relaunch-contended')
        else:
            status(state, task, 'waiting for background work to finish; diagnostic=' + str(log))
            event(env, task, 'deferred', 'background-work')
        return
    if control.returncode:
        recovery = ''
        journal = state / (task + '.control-relaunch')
        if journal.is_file() and not journal.is_symlink():
            checkpoint = dict(line.split('=', 1) for line in journal.read_text().splitlines() if '=' in line)
            if (checkpoint.get('task') == task and checkpoint.get('relay_generation') == gen
                    and checkpoint.get('phase') == 'failed:launching' and checkpoint.get('recovery')):
                recovery = '; verify the endpoint before relaunching; checkpoint=' + str(journal)
        publish_marker(state / (task + '.relay-result'),
                       'failed: worker context relay ' + task + ' incomplete; diagnostic=' + str(log) + recovery)
        event(env, task, 'incomplete', 'control-relaunch-failed')
        return
    deferred.unlink(missing_ok=True)
    if control.stdout.strip() == 'relay-parked ' + task + ' backlog-blocked':
        publish_marker(state / (task + '.relay-result'),
                       'working: worker context relay ' + task + ' parked until its backlog blockers clear')
        event(env, task, 'parked', 'backlog-blocked')
        return
    if control.stdout.strip() == 'relay-parked ' + task:
        publish_marker(state / (task + '.relay-result'),
                       'working: worker context relay ' + task + ' parked for plan alignment')
        event(env, task, 'parked', 'plan-alignment')
        return
    publish_marker(state / (task + '.relay-result'),
                   'working: worker context relay ' + task + ' replacement launched; session history=' + record['sessions_file'])
    event(env, task, 'launched', 'safe-point')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError) as error:
        print('worker context relay unavailable: ' + type(error).__name__, file=sys.stderr)
        if len(sys.argv) >= 6 and not sys.argv[1].startswith('--'):
            publish_marker(Path(sys.argv[2]) / (sys.argv[3] + '.relay-result'),
                           'failed: worker context relay ' + sys.argv[3] + ' incomplete: ' + type(error).__name__)
