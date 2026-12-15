#!/usr/bin/env bash
# tests/fm-worker-relay-resume.test.sh - a parked chat already past its context
# relay point resumes fresh with the saved progress note; one below it, or a
# home with relay disabled, resumes the same chat.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-relay-resume)
home="$TMP_ROOT/home"; state="$home/state"; data="$home/data/demo"
mkdir -p "$home/config" "$state" "$data"
printf '{"thresholds":{}}\n' > "$home/config/relay-lite.json"
printf '{"type":"session_meta"}\n' > "$data/chat.jsonl"
printf '{"launch":"g1","harness":"codex","session":"%s"}\n' "$data/chat.jsonl" > "$data/sessions.jsonl"
printf 'worktree=%s\nharness=codex\nsessions_file=%s\nspawn_gen=g1\n' "$home" "$data/sessions.jsonl" > "$state/demo.parked"
checker="$TMP_ROOT/relay-check"
cat > "$checker" <<'PY'
#!/usr/bin/env python3
import json, os, sys
payload = json.load(sys.stdin)
assert os.environ['FM_TASK_ID'] == 'demo' and payload['transcript_path'].endswith('chat.jsonl')
state = os.environ['RELAY_STATE']
print(json.dumps({'schema': 'relay-lite.check.v1', 'state': state,
                  'reached': ['compacted'] if state == 'reached' else []}))
PY
chmod +x "$checker"

resume_check() {
  FM_RELAY_CHECK="$checker" RELAY_STATE=$1 python3 "$ROOT/bin/fm-worker-relay.py" --resume-check "$home" "$state" demo
}

out=$(resume_check reached) || fail 'a chat past its relay point was resumed'
assert_contains "$out" 'reached its context relay point (compacted)' 'the fresh resume gave no reason'
! resume_check below >/dev/null || fail 'a chat below its relay point resumed fresh'
printf '{"enabled":false}\n' > "$home/config/relay-lite.json"
! resume_check reached >/dev/null || fail 'a home with relays disabled resumed fresh'
pass 'a parked chat past its relay point resumes fresh; others keep their chat'

# A safe point left by an earlier launch is dropped at dispatch instead of
# holding off parking and closing; the current launch's keeps its relaunch.
printf 'kind=scout\nharness=codex\nbusy_gen=g2\nsessions_file=%s\n' "$data/sessions.jsonl" > "$state/demo.meta"
printf '["g1", "%s", 0]' "$checker" > "$state/demo.relay-ready"
printf '["g1", "%s", 0]' "$checker" > "$state/gone.relay-ready"
FM_DIAGNOSTICS=0 python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$home" "$state" ||
  fail 'dispatch failed on stale safe points'
[ ! -e "$state/demo.relay-ready" ] || fail 'a safe point from an earlier launch stayed'
[ ! -e "$state/gone.relay-ready" ] || fail 'a safe point without a task record stayed'
pass 'dispatch drops safe points whose launch is gone'

# Codex reports only completed turns, so a Codex worker is checked mid-turn even
# while its record reads idle; a Claude worker waits for its busy hook.
for task in codexmid claudemid; do
  mkdir -p "$home/data/$task"
  printf '{"launch":"g3","harness":"%s","session":"%s","status":"active"}\n' "${task%mid}" "$data/chat.jsonl" > "$home/data/$task/sessions.jsonl"
  printf 'kind=scout\nharness=%s\nbusy_gen=g3\nworktree=%s\nsessions_file=%s\n' "${task%mid}" "$home" "$home/data/$task/sessions.jsonl" > "$state/$task.meta"
  printf 'v1 gen=g3 seq=2 state=idle source=fixture event=turn-complete ts=1\n' > "$state/$task.busy-state"
done
printf '{"thresholds":{}}\n' > "$home/config/relay-lite.json"
FM_DIAGNOSTICS=0 FM_RELAY_CHECK="$checker" RELAY_STATE=below python3 "$ROOT/bin/fm-worker-relay.py" --dispatch "$home" "$state" ||
  fail 'dispatch failed on mid-turn candidates'
[ -e "$home/data/codexmid/relay-midturn-g3" ] || fail 'a Codex worker whose record reads idle was not checked mid-turn'
[ ! -e "$home/data/claudemid/relay-midturn-g3" ] || fail 'an idle Claude worker was checked mid-turn'
pass 'dispatch checks every Codex worker mid-turn and a Claude worker only while busy'

# Exercise the installed layout with fixture values for the separately owned
# factory configuration. A checkout update supplies the checker and defaults.
python3 - "$ROOT" "$TMP_ROOT" <<'PY' || fail 'factory relay checks failed'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

root, tmp = map(Path, sys.argv[1:])
checkout, home, profile = (tmp / name for name in ('checkout', 'fresh-home', 'profile'))
for path in (checkout / 'bin', checkout / 'defaults/config', home / 'config', profile):
    path.mkdir(parents=True)
adapter = checkout / 'bin/fm-worker-relay.py'
shutil.copy(root / 'bin/fm-worker-relay.py', adapter)
checker = checkout / 'bin/fm_relay_check.py'
for name in (checker.name, 'fm_relay_config.py', 'fm_config_defaults.py'):
    shutil.copy(root / 'bin' / name, checkout / 'bin')
config = home / 'config/relay-lite.json'
defaults = checkout / 'defaults/config/relay-lite.json'
factory = {'thresholds': {'worker': {'codex': {'tokens': 40}, 'claude': {'tokens': 60}}}}
defaults.write_text(json.dumps(factory))
env = dict(os.environ, HOME=str(profile), XDG_DATA_HOME=str(profile / 'share'),
           PATH=str(profile / 'empty-path'))
for key in ('FM_RELAY_CHECK', 'FM_CONFIG_OVERRIDE'):
    env.pop(key, None)

def status(harness='codex', **env_overrides):
    return subprocess.check_output([sys.executable, str(adapter), '--status', str(home),
                                    harness, 'test-model'], text=True, env=dict(env, **env_overrides))

for _ in range(2):
    for harness in ('codex', 'claude'):
        output = status(harness)
        assert 'ready for requested model' in output, output
assert not config.exists()
assert not (profile / 'share').exists()

config.write_text('{}')
assert 'worker thresholds disabled' in status()
config.write_text(json.dumps({'enabled': False, **factory}))
assert 'worker thresholds disabled' in status()
config.write_text('{')
assert 'configuration unavailable' in status()
config.unlink()
config.symlink_to(home / 'missing')
assert 'configuration unavailable' in status()
(home / 'missing').write_text('{}')
assert 'worker thresholds disabled' in status()
config.unlink()

# Check the normal resume path with the factory limit and no manual extension.
state = home / 'state'
state.mkdir()
chat = home / 'chat.jsonl'
sessions = home / 'sessions.jsonl'
sessions.write_text(json.dumps({'launch': 'g1', 'harness': 'codex', 'session': str(chat)}) + '\n')
(state / 'demo.parked').write_text(f'worktree={home}\nharness=codex\nsessions_file={sessions}\nspawn_gen=g1\n')
for tokens, expected in ((39, 1), (40, 0)):
    chat.write_text(json.dumps({'type': 'turn_context', 'payload': {'model': 'test-model'}}) + '\n' +
                    json.dumps({'type': 'event_msg', 'payload': {'type': 'token_count',
                               'info': {'last_token_usage': {'input_tokens': tokens}}}}) + '\n')
    result = subprocess.run([sys.executable, str(adapter), '--resume-check', str(home),
                             str(state), 'demo'], text=True, capture_output=True, env=env)
    assert result.returncode == expected, result

# A retained extension keeps reporting its own threshold, even when the
# bundled checker is unavailable. Explicit overrides keep precedence.
external = profile / 'share/firstmate-extensions/runtime/context-relay-lite/relay-check'
external.parent.mkdir(parents=True)
external.write_text('#!/usr/bin/env python3\n'
                    'print(\'{"schema":"relay-lite.check.v1","role":"worker","harness":"codex",'
                    '"state":"below","threshold_tokens":0}\')')
external.chmod(0o755)
config.write_text(json.dumps(factory))
assert 'worker thresholds disabled' in status()
custom = profile / 'bin/relay-check'
custom.parent.mkdir()
custom.write_text(external.read_text().replace(
    '"threshold_tokens":0', '"threshold_tokens":7'))
custom.chmod(0o755)
custom_path = str(custom.parent)
assert 'ready for requested model' in status(PATH=custom_path)
assert 'worker thresholds disabled' in status(PATH=custom_path, FM_RELAY_CHECK=str(external))
config.unlink()
assert 'ready for requested model' in status(PATH=str(external.parent))
assert 'worker thresholds disabled' in status(FM_RELAY_CHECK=str(external))
config.write_text(json.dumps(factory))
checker.rename(checker.with_suffix('.unavailable'))
assert 'worker thresholds disabled' in status()
assert 'checker missing' in status(FM_RELAY_CHECK=str(home / 'missing-checker'))
external.unlink()
assert 'checker missing' in status()
checker.with_suffix('.unavailable').rename(checker)
assert 'ready for requested model' in status()
PY
pass 'factory relays are ready without installation and preserve local configuration and checker choices'

# A control exit status cannot prove a replacement. Interrupt the real adapter
# either side of publication and replay the watcher against the saved records.
python3 -B - "$ROOT" "$TMP_ROOT" <<'PY' || fail 'worker relay outcome recovery failed'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

root, tmp = map(Path, sys.argv[1:])
scripts = tmp / 'isolated-bin'
scripts.mkdir()
for name in ('fm-worker-relay.py', 'fm_relay_config.py', 'fm_config_defaults.py', 'fm-redact-log.py'):
    shutil.copy(root / 'bin' / name, scripts / name)
(scripts / 'fm-diag.sh').write_text('exit 0\n')
(scripts / 'fm-busy-lib.sh').write_text('fm_busy_classify_meta() { echo "idle claude-hook"; }\n')
(scripts / 'fm-backend.sh').write_text("""
fm_backend_validate_task_endpoint() {
  [ "$2" = worker ] || return 1
  FM_BACKEND_VALIDATED_BACKEND=tmux
  FM_BACKEND_VALIDATED_TARGET=sample:fm-worker
}
fm_backend_agent_state() {
  [ "$1" = tmux ] && [ "$2" = sample:fm-worker ] || exit 1
  cat "$FM_HOME/endpoint"
}
""")
(scripts / 'fm-control.sh').write_text('exec python3 "$FM_HOME/control.py" "$@"\n')
relay = [sys.executable, '-B', str(scripts / 'fm-worker-relay.py')]
for case in ('no-launch', 'success', 'duplicate', 'foreign', 'dead', 'before', 'after', 'failure', 'defer',
             'lost-token', 'lost-meta', 'stuck', 'new-ready'):
    home = tmp / ('outcome-' + case)
    data, state = home / 'data/worker', home / 'state'
    data.mkdir(parents=True)
    state.mkdir()
    env = dict(os.environ, FM_HOME=str(home), FM_DATA_OVERRIDE=str(home / 'data'), FM_DIAGNOSTICS='0', CASE=case)
    note = data / 'relay-note-old.md'
    note.write_text('PRIVATE_HANDOFF_DATA')
    (data / 'relay-request-old').write_text('requested\n')
    sessions = data / 'sessions.jsonl'
    sessions.write_text(json.dumps(dict(status='active', session='original-session',
                                        harness='claude', launch='original')) + '\n')
    meta = state / 'worker.meta'
    meta.write_text(f'kind=ship\nworktree={home}\nproject={home}\nwindow=sample:fm-worker\n'
                    f'busy_gen=old\nspawn_gen=original\nsessions_file={sessions}\nharness=claude\nmodel=m\neffort=high\n')
    (state / 'worker.busy-gen').write_text('old\n')
    (home / 'endpoint').write_text('alive')
    ready = state / 'worker.relay-ready'
    ready.write_text('["old", "", 0]')
    notice = state / 'worker.relay-result'
    receipt = data / 'relay-outcome-old.json'
    calls = home / 'calls'
    (home / 'control.py').write_text(r"""
import json, os, sys, time
from pathlib import Path
home = Path(os.environ['FM_HOME'])
state = home / 'state'
case = os.environ['CASE']
assert sys.argv[-2:] == ['--relay-generation', 'old']
with (home / 'calls').open('a') as calls:
    calls.write('attempt\n')
if case == 'no-launch':
    sys.exit(0)
if case == 'defer' and not (home / 'retry').exists():
    sys.exit(75)
meta = state / 'worker.meta'
old = meta.read_text()
prior = state / 'worker.control-relaunch.meta-prior'
prior.write_text(old)
journal = state / 'worker.control-relaunch'
def write(phase):
    journal.write_text('v1\ntask=worker\nphase=' + phase + '\nrelay_generation=old\nrelaunch_tx=tx\n'
        'backend=tmux\nendpoint=sample:fm-worker\nworktree=' + str(home) + '\n')
write('launching')
meta.write_text(old.replace('busy_gen=old\n',''))
(state / 'worker.busy-gen').unlink()
(home / 'endpoint').write_text('dead')
if case == 'failure':
    sys.exit(1)
if case != 'before':
    tx = 'different' if case == 'foreign' else 'tx'
    meta.write_text(old.replace('busy_gen=old','busy_gen=new').replace('spawn_gen=original','spawn_gen=fresh')
                    + 'control_relaunch_tx=' + tx + '\n')
    (state / 'worker.busy-gen').write_text('new\n')
    sessions = home / 'data/worker/sessions.jsonl'
    first = dict(json.loads(sessions.read_text()), status='archived')
    second = dict(status='active', session=None, harness='claude', launch='fresh')
    sessions.write_text(json.dumps(first) + '\n' + (json.dumps(second) + '\n') * (2 if case == 'duplicate' else 1))
    if case != 'dead':
        (home / 'endpoint').write_text('alive')
    if case != 'after':
        write('complete')
if case in ('before', 'after', 'stuck', 'new-ready'):
    (home / 'entered').touch()
    for i in range(400):
        if (home / 'release').exists():
            break
        time.sleep(.05)
    (home / 'returned').touch()
""")
    control = [*relay, str(home), str(state), 'worker', 'old', '', '--control', '0']
    dispatch = [*relay, '--dispatch', str(home), str(state)]
    def run(args):
        subprocess.run(args, check=True, env=env, timeout=25)
    def wait_for(predicate, reason):
        for _ in range(200):
            if predicate():
                return
            time.sleep(.05)
        raise AssertionError((case, reason))
    if case in ('lost-token', 'lost-meta'):
        if case == 'lost-token':
            meta.write_text(meta.read_text().replace('busy_gen=old\n', ''))
        else:
            meta.unlink()
        run(dispatch)
        wait_for(lambda: notice.exists() and not ready.exists(), 'missing source failure')
        assert not calls.exists()
    elif case in ('before', 'after', 'stuck', 'new-ready'):
        with subprocess.Popen(control, env=env) as adapter:
            try:
                wait_for((home / 'entered').exists, 'control did not reach interruption point')
                if case in ('before', 'after'):
                    adapter.kill()
                    adapter.wait()
                elif case == 'stuck':
                    os.utime(receipt, (1,1))
                    run(dispatch)
                    assert 'relay worker needs review' in notice.read_text()
                    assert json.loads(receipt.read_text())['review_required'] and ready.exists()
                    notice.unlink()
                    os.utime(receipt, (1,1))
                run(dispatch)
                assert calls.read_text() == 'attempt\n'
                assert not notice.exists(), 'an orphaned controller still owns the handoff'
                if case == 'new-ready':
                    newer = state / 'next-marker'
                    newer.write_text('["new", "", 0]')
                    newer.replace(ready)
            finally:
                (home / 'release').touch()
        wait_for((home / 'returned').exists, 'control did not finish')
        if case == 'new-ready':
            assert json.loads(ready.read_text())[0] == 'new', 'a late completion erased the new relay'
            ready.unlink()
        elif case != 'stuck':
            for _ in range(25):
                run(dispatch)
                if notice.exists():
                    break
                time.sleep(.05)
    else:
        run(control)
    assert receipt.is_file(), (case, 'no durable outcome', notice.read_text() if notice.exists() else 'no notice')
    if case == 'defer':
        assert json.loads(receipt.read_text())['state'] == 'deferred'
        notice.unlink()
        run(dispatch)
        assert not ready.exists() and calls.read_text() == 'attempt\n'
        (home / 'retry').touch()
        os.utime(data / 'relay-deferred-old', (1,1))
        run(dispatch)
    wait_for(lambda: notice.exists() and not ready.exists(), 'missing watcher outcome')
    result = json.loads(receipt.read_text())
    assert result['generation'] == 'old' and result['task'] == 'worker'
    assert 'PRIVATE_HANDOFF' not in receipt.read_text() + notice.read_text() and note.read_text() == 'PRIVATE_HANDOFF_DATA'
    assert (data / 'relay-request-old').read_text() == 'requested\n'
    assert not result.get('review_required')
    if case in ('success', 'after', 'defer', 'stuck', 'new-ready'):
        assert result['state'] == 'launched' and result['successor']['spawn_gen'] == 'fresh', result
        assert 'replacement launched' in notice.read_text()
    else:
        assert result['state'] == 'failed' and result['reason'], result
        assert notice.read_text().startswith('failed: worker context relay worker incomplete') and str(note) in notice.read_text()
    assert not ready.exists(), case
    saved = receipt.read_bytes()
    notice.unlink()
    ready.write_text('["old", "", 0]')
    run(control)
    run(dispatch)
    if case in ('lost-token', 'lost-meta'):
        assert result['reason'].startswith('source-') and not calls.exists()
    else:
        assert calls.read_text().splitlines() == ['attempt'] * (2 if case == 'defer' else 1), case
    assert not ready.exists() and not notice.exists() and receipt.read_bytes() == saved, case
    print('ok - durable worker relay outcome:', case)

# One bad activity probe, launch record or marker cannot hold up another
# worker. Inject only the OS timeout so this check needs no long-running tool.
import runpy
from unittest.mock import patch
home = tmp / 'mixed'
state = home / 'state'
state.mkdir(parents=True)
sys.path.insert(0, str(scripts))
(scripts / 'fm-control.sh').write_text('touch "$FM_HOME/$1.entered"\nexit 1\n')
for task in ('slow', 'corrupt', 'ambiguous', 'bad-token', 'broken-result', 'good'):
    data = home / 'data' / task
    data.mkdir(parents=True)
    session = data / 'sessions.jsonl'
    session.write_text('{"status":"active","session":"previous","launch":"initial"}\n')
    (state / (task + '.meta')).write_text(
        f'kind=ship\nspawn_gen=initial\nbusy_gen=old\nsessions_file={session}\nharness=claude\nmodel=m\neffort=high\n'
        + ('busy_gen=old\n' if task == 'ambiguous' else ''))
    (data / 'relay-request-old').write_text('requested\n')
    (data / 'relay-note-old.md').write_text('Private handoff')
    if task == 'broken-result':
        (data / 'relay-outcome-old.json').write_text('{bad')
    if task != 'slow':
        (state / (task + '.relay-ready')).write_text(
            '{bad' if task == 'corrupt' else '["old/other","",0]' if task == 'bad-token' else '["old","",0]')
real_run = subprocess.run
def timeout(command, **options):
    if command[-2] == 'slow':
        assert options['timeout'] > 0
        raise subprocess.TimeoutExpired(command, options['timeout'], output='PRIVATE_FAILURE')
    return real_run(command, **options)
def sweep():
    with patch.object(sys, 'argv', [relay[-1], '--dispatch', str(home), str(state)]), \
         patch.object(subprocess, 'run', side_effect=timeout), \
         patch.dict(os.environ, FM_HOME=str(home), FM_DATA_OVERRIDE=str(home / 'data'), FM_DIAGNOSTICS='0'):
        runpy.run_path(relay[-1], run_name='__main__')
sweep()
wait_for(lambda: (state / 'good.relay-result').is_file() and not (state / 'good.relay-ready').exists(),
         'other workers were lost')
assert sorted(p.name for p in home.glob('*.entered')) == ['good.entered']
assert (state / 'corrupt.relay-ready').read_text() == '{bad'
warning = state / 'slow.relay-result'
assert 'worker context relay slow incomplete; activity=probe-timeout' in warning.read_text()
assert 'PRIVATE_FAILURE' not in warning.read_text()
assert json.loads((home / 'data/slow/relay-outcome-old.json').read_text())['state'] == 'deferred'
warning.unlink()
sweep()
assert not warning.exists(), 'the same unavailable probe was announced again'
print('ok - bad markers and timed-out probes leave other generations runnable')
PY
