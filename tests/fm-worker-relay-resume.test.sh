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
