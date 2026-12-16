#!/usr/bin/env bash
# tests/fm-worker-relay-resume.test.sh - a parked chat already past its context
# relay point resumes fresh with the saved progress note; one below it, or a
# home with relay disabled, resumes the same chat. Relay outcomes require a
# verified successor startup. FM_TEST_ONLY=relay-startup-readiness runs only that.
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

# A created endpoint is not a usable successor. Drive the real adapter and the
# real busy classifier: only a harness-owned record of the new generation (or a
# post-arm Codex turn end) launches the relay; a dialog, stale or firstmate-owned
# proof keeps the same successor, note and inbox pending with one notice per
# blocker; no keys are sent and control is never repeated; a task that finished
# meanwhile closes quietly.
test_relay_startup_readiness() {
  python3 -B - "$ROOT" "$TMP_ROOT" <<'PY' || fail 'worker relay startup readiness failed'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

root, tmp = map(Path, sys.argv[1:])
scripts, tools = tmp / 'startup-bin', tmp / 'startup-tools'
scripts.mkdir()
tools.mkdir()
for name in ('fm-worker-relay.py', 'fm_relay_config.py', 'fm_config_defaults.py', 'fm-redact-log.py',
             'fm-busy-lib.sh', 'fm-busy-render-lib.sh'):
    shutil.copy(root / 'bin' / name, scripts / name)
(scripts / 'fm-diag.sh').write_text('exit 0\n')
(scripts / 'fm-send.sh').write_text('printf "%s\\n" "$1" >> "$FM_HOME/sent"\n')
(scripts / 'fm-codex-activity.py').write_text(
    'import os\nprint(open(os.path.join(os.environ["FM_HOME"], "codex-verdict")).read().strip())\n')
(scripts / 'fm-backend.sh').write_text(r'''
fm_meta_get() {
  local line value=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$2="*) value=${line#*=} ;; esac
  done < "$1"
  if [ -n "${3:-}" ]; then printf -v "$3" '%s' "$value"; else printf '%s' "$value"; fi
}
fm_backend_of_meta() { printf -v "$2" '%s' tmux; }
fm_backend_target_of_meta() { fm_meta_get "$1" window "$2"; [ -n "${!2}" ]; }
fm_backend_validate_task_endpoint() {
  [ "$2" = worker ] || return 1
  FM_BACKEND_VALIDATED_BACKEND=tmux
  FM_BACKEND_VALIDATED_TARGET=sample:fm-worker
}
fm_backend_agent_state() { echo alive; }
fm_backend_capture() { cat "$FM_HOME/pane"; }
''')
(scripts / 'fm-control.sh').write_text('exec python3 "$(dirname "$0")/control.py" "$@"\n')
(scripts / 'control.py').write_text(r'''
import json, os, sys
from pathlib import Path
home = Path(os.environ['FM_HOME'])
state = home / 'state'
harness = sys.argv[sys.argv.index('--harness') + 1]
assert sys.argv[-2:] == ['--relay-generation', 'old']
with (home / 'calls').open('a') as calls:
    calls.write('relaunch\n')
meta = state / 'worker.meta'
old = meta.read_text()
(state / 'worker.control-relaunch.meta-prior').write_text(old)
(state / 'worker.control-relaunch').write_text('v1\ntask=worker\nphase=complete\nrelay_generation=old\n'
    'relaunch_tx=tx\nbackend=tmux\nendpoint=sample:fm-worker\nworktree=' + str(home) + '\n')
meta.write_text(old.replace('busy_gen=old', 'busy_gen=new').replace('spawn_gen=original', 'spawn_gen=fresh')
                + 'control_relaunch_tx=tx\n')
(state / 'worker.busy-gen').write_text('new\n')
(state / 'worker.turn-ended').unlink(missing_ok=True)
if harness == 'claude':
    (state / 'worker.busy-state').write_text('v1 gen=new seq=1 state=busy source=fm-spawn event=launch ts=1\n')
sessions = home / 'data/worker/sessions.jsonl'
first = dict(json.loads(sessions.read_text()), status='archived')
sessions.write_text(json.dumps(first) + '\n' +
                    json.dumps(dict(status='active', session=None, harness=harness, launch='fresh')) + '\n')
''')
(tools / 'tmux').write_text('#!/bin/sh\necho "$@" >> "$FM_HOME/keys"\nexit 1\n')
(tools / 'tmux').chmod(0o755)
relay = [sys.executable, '-B', str(scripts / 'fm-worker-relay.py')]
DIALOG = ('Quick safety check: Is this a project you created or one you trust?\n'
          ' 1. Yes, I trust this folder\n 2. No, exit\nEnter to confirm\n')

def world(name, harness):
    home = tmp / ('startup-' + name)
    data, state = home / 'data/worker', home / 'state'
    data.mkdir(parents=True)
    state.mkdir()
    (data / 'relay-note-old.md').write_text('handoff note')
    (data / 'relay-request-old').write_text('requested\n')
    sessions = data / 'sessions.jsonl'
    sessions.write_text(json.dumps(dict(status='active', session='first', harness=harness,
                                        launch='original')) + '\n')
    (state / 'worker.meta').write_text(
        f'kind=scout\nworktree={home}\nproject={home}\nwindow=sample:fm-worker\nbusy_gen=old\n'
        f'spawn_gen=original\nsessions_file={sessions}\nharness={harness}\nmodel=m\neffort=high\n')
    (state / 'worker.busy-gen').write_text('old\n')
    (state / 'worker.relay-ready').write_text('["old", "", 0]')
    (state / 'worker.inbox').mkdir()
    (state / 'worker.inbox/0001.msg').write_text('from: lead\n--\nstart the next round\n')
    (home / 'pane').write_text('')
    env = dict(os.environ, FM_HOME=str(home), FM_DATA_OVERRIDE=str(home / 'data'), FM_DIAGNOSTICS='0',
               PATH=str(tools) + os.pathsep + os.environ['PATH'])
    return home, data, state, env

def control(home, state, env, age=True):
    receipt = home / 'data/worker/relay-outcome-old.json'
    if age and receipt.exists():
        os.utime(receipt, (1, 1))
    subprocess.run([*relay, str(home), str(state), 'worker', 'old', '', '--control', '0'],
                   check=True, env=env, timeout=60)

def outcome(data):
    return json.loads((data / 'relay-outcome-old.json').read_text())

def take(state):
    path = state / 'worker.relay-result'
    if not path.exists():
        return ''
    text = path.read_text()
    path.unlink()
    return text

def starting(home, data, state, reason):
    result = outcome(data)
    assert result['state'] == 'starting' and result['reason'] == reason, result
    assert result['successor']['busy_gen'] == 'new' and result['successor']['spawn_gen'] == 'fresh', result
    assert (state / 'worker.relay-ready').is_file(), 'a blocked startup dropped its safe point'
    assert (data / 'relay-request-old').read_text() == 'requested\n'
    assert (data / 'relay-note-old.md').read_text() == 'handoff note'
    assert (state / 'worker.inbox/0001.msg').is_file(), 'the pending instruction was consumed'
    assert (home / 'calls').read_text() == 'relaunch\n', 'control repeated for the same successor'

def untouched(home):
    assert not (home / 'keys').exists(), 'keys were sent to the endpoint'
    assert not (home / 'sent').exists(), 'the relay queued another reminder'

def busy(state, line):
    (state / 'worker.busy-state').write_text(line + '\n')

def launched(home, data, state, env):
    subprocess.run([*relay, '--dispatch', str(home), str(state)], check=True, env=env, timeout=60)
    for _ in range(400):
        if outcome(data)['state'] != 'starting' and not (state / 'worker.relay-ready').exists():
            break
        time.sleep(.05)
    result = outcome(data)
    assert result['state'] == 'launched' and result['successor']['busy_gen'] == 'new', result
    notice = take(state)
    assert 'replacement launched; first input verified' in notice, notice
    saved = (data / 'relay-outcome-old.json').read_bytes()
    (state / 'worker.relay-ready').write_text('["old", "", 0]')
    control(home, state, env, age=False)
    assert not (state / 'worker.relay-ready').exists() and not take(state)
    assert (data / 'relay-outcome-old.json').read_bytes() == saved
    assert (home / 'calls').read_text() == 'relaunch\n'
    assert (state / 'worker.inbox/0001.msg').is_file(), 'the relay consumed the instruction for the successor'
    untouched(home)

# Claude: a real trust dialog, then stale and firstmate-owned proof, then input.
home, data, state, env = world('claude', 'claude')
(home / 'pane').write_text(DIALOG)
control(home, state, env)
starting(home, data, state, 'startup-dialog')
notice = take(state)
assert 'blocked at startup' in notice and 'startup dialog' in notice and 'sends no keys' in notice, notice
control(home, state, env)
starting(home, data, state, 'startup-dialog')
assert not take(state), 'the same dialog was announced twice'
(home / 'pane').write_text('Welcome back\n> \n')
for line in ('v1 gen=new seq=1 state=busy source=fm-spawn event=launch ts=1',
             'v1 gen=old seq=9 state=idle source=claude-hook event=stop ts=9',
             'v1 gen=new seq=2 state=idle source=fm-recovery event=reset ts=2'):
    busy(state, line)
    control(home, state, env)
    starting(home, data, state, 'startup-unverified')
    assert not take(state), ('an unverified start was announced inside its grace period', line)
receipt = data / 'relay-outcome-old.json'
receipt.write_text(json.dumps(dict(outcome(data), starting_since=1)))
control(home, state, env)
notice = take(state)
assert 'blocked at startup' in notice and 'no verified first input' in notice, notice
control(home, state, env)
assert not take(state), 'an unverified start was announced twice'
starting(home, data, state, 'startup-unverified')
busy(state, 'v1 gen=new seq=3 state=busy source=claude-hook event=prompt ts=3')
os.utime(receipt, (1, 1))
launched(home, data, state, env)
print('ok - claude successor waits through its startup dialog and launches on verified input')

# Codex with rollout evidence, and an older client verified only by a turn end after arming.
for name, waiting, ready in (('codex', 'unknown codex-rollout', 'busy codex-rollout'),
                             ('codex-legacy', 'unknown codex-unverified', None)):
    home, data, state, env = world(name, 'codex')
    (home / 'codex-verdict').write_text(waiting)
    control(home, state, env)
    starting(home, data, state, 'startup-unverified')
    assert not take(state)
    if ready:
        (home / 'codex-verdict').write_text(ready)
    else:
        turn = state / 'worker.turn-ended'
        turn.touch()
        os.utime(state / 'worker.busy-gen', (100, 100))
        os.utime(turn, (50, 50))
        control(home, state, env)
        starting(home, data, state, 'startup-unverified')
        os.utime(turn, (200, 200))
    os.utime(data / 'relay-outcome-old.json', (1, 1))
    launched(home, data, state, env)
    print('ok - codex successor launches only on verified first input:', name)

# A reviewer approved while its successor sat at a dialog stays closed.
home, data, state, env = world('approved', 'claude')
(home / 'pane').write_text(DIALOG)
control(home, state, env)
starting(home, data, state, 'startup-dialog')
take(state)
(state / 'worker.status').write_text('working: review\ndone: review approved\nnote: report preserved\n')
control(home, state, env)
result = outcome(data)
assert result['state'] == 'closed' and result['reason'] == 'task-finished', result
assert not take(state), 'a late relay verdict reopened completed review'
assert not (state / 'worker.relay-ready').exists()
(state / 'worker.relay-ready').write_text('["old", "", 0]')
control(home, state, env, age=False)
subprocess.run([*relay, '--dispatch', str(home), str(state)], check=True, env=env, timeout=60)
assert not take(state) and outcome(data)['state'] == 'closed'
assert (home / 'calls').read_text() == 'relaunch\n'
untouched(home)
print('ok - a finished task closes its blocked relay without a notice')
PY
  pass 'worker relay waits for verified successor startup before launching'
}

if [ "${FM_TEST_ONLY:-}" = relay-startup-readiness ]; then
  test_relay_startup_readiness
  exit $?
fi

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

test_relay_startup_readiness
