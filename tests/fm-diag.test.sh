#!/usr/bin/env bash
# Behavior tests for the always-on diagnostic log (bin/fm-diag.sh): schema
# filtering and anonymization, hook timing that keeps the hook's exit status,
# and the per-worker process and zombie sample.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-diag)
export FM_DIAGNOSTICS_HOME="$TMP_ROOT/diag"
LOG="$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl"
DIAG="$ROOT/bin/fm-diag.sh"

test_emit_keeps_only_schema_tokens() {
  "$DIAG" emit hook.run hook=pretool-cd harness=claude ms=12 rc=2 extra=1 role='free text' \
    || fail "emit exits nonzero"
  "$DIAG" emit worker.procs task=secret-task-name procs=3 zombies=1
  "$DIAG" emit not.an.event ms=1
  [ "$(wc -l < "$LOG" | tr -d ' ')" = 2 ] || fail "expected two records, got: $(cat "$LOG")"
  jq -e -s '
    (.[0] | .c == "firstmate" and .e == "hook.run" and .hook == "pretool-cd" and .ms == 12 and .rc == 2
       and (has("extra") | not) and (has("role") | not) and (.t | test("^[0-9-]+T[0-9:.]+\\+00:00$")))
    and (.[1] | .task | test("^live-[0-9a-f]{16}$"))
  ' "$LOG" >/dev/null || fail "records do not match the schema: $(cat "$LOG")"
  grep -q secret-task-name "$LOG" && fail "raw task id reached the log"
  [ "$(jq -r -s '.[1].task' "$LOG")" = "$("$DIAG" id secret-task-name)" ] \
    || fail "fm-diag.sh id does not reproduce the logged task id"
  FM_DIAGNOSTICS=0 "$DIAG" emit hook.run ms=1
  [ "$(wc -l < "$LOG" | tr -d ' ')" = 2 ] || fail "FM_DIAGNOSTICS=0 still recorded"
  pass "emit keeps schema fields and short tokens, hashes task ids, honors FM_DIAGNOSTICS=0"
}

test_hook_timing_keeps_exit_status() {
  local hook="$TMP_ROOT/hook.sh" rc
  : > "$LOG"
  cat > "$hook" <<SH
#!/usr/bin/env bash
. "$DIAG"
fm_diag_hook_begin pretool-arm
trap fm_diag_hook_end EXIT
exit 3
SH
  chmod +x "$hook"
  "$hook"; rc=$?
  [ "$rc" -eq 3 ] || fail "hook exit status changed to $rc"
  printf '{}' | "$ROOT/bin/fm-cd-pretool-check.sh" --command 'ls' >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ] || fail "cd guard exit status changed to $rc"
  jq -e -s 'length == 2 and .[0].hook == "pretool-arm" and .[0].rc == 3 and (.[0].ms | type) == "number"
    and .[0].outcome == "failed" and .[0].event == "PreToolUse"
    and .[1].hook == "pretool-cd" and .[1].rc == 0 and .[1].outcome == "completed"
    and (.[1].harness | type) == "string"' "$LOG" >/dev/null \
    || fail "hook.run records missing or wrong: $(cat "$LOG")"
  pass "hook timing records each run and keeps its exit status"
}

test_hook_protocol_outcomes() (
  local rc
  : > "$LOG"
  # shellcheck source=bin/fm-diag.sh
  . "$DIAG"
  fm_diag_hook_begin stop-guard
  rc=0; fm_diag_hook_end 2 || rc=$?
  [ "$rc" = 2 ] || fail 'guard status changed'
  fm_diag_hook_begin stop-autoarm
  fm_diag_hook_end 0 waiting || fail 'waiting status changed'
  fm_diag_hook_begin stop-autoarm
  rc=0; fm_diag_hook_end 2 waiting || rc=$?
  [ "$rc" = 2 ] || fail 'recovery status changed'
  fm_diag_hook_begin pretool-write
  rc=0; fm_diag_hook_end 2 deny || rc=$?
  [ "$rc" = 2 ] || fail 'policy status changed'
  jq -es 'map(.outcome) == ["continuation","wait-ended","recovery","policy-denied"]
    and map(.event) == ["Stop","Stop","Stop","PreToolUse"]
    and all(.[]; .e=="hook.run" and (.ms|type)=="number")' "$LOG" >/dev/null ||
    fail 'the same hook return code lost its protocol outcome'
  pass 'guard feedback, asynchronous waits, recovery and policy refusals retain distinct outcomes'
)

test_codex_native_hook_diagnostics() {
  mkdir -p "${LOG%/*}"
  : > "$LOG"
  python3 -IB - "$ROOT/bin" "$LOG" "$TMP_ROOT/hooks.zip" <<'PY' || fail "native hook diagnostics"
import json
import os
from pathlib import Path
import subprocess
import sys
import zipfile

scripts, log, archive = sys.argv[1:]
sys.path.insert(0, scripts)
from fm_codex_hooks import completed, emit, inventory, observe, script_name, tool_name

private = 'REDACTED_FIXTURE'
workspace = '/project/' + private
source = workspace + '/.codex/hooks.json'
definition = dict(handlerType='command', source='project', sourcePath=source, eventName='preToolUse',
                  timeoutSec=5, displayOrder=3, matcher='^Bash$', enabled=True, trustStatus='trusted',
                  command=f'bash "{workspace}/review-input.sh" --arg {private}', statusMessage=private)
def slots(*hooks):
    return inventory({'data': [dict(cwd=workspace, hooks=hooks, errors=[])]}, workspace)
active = slots(definition)
run = dict(handlerType='command', source='project', sourcePath=source, eventName='preToolUse',
           displayOrder=3, executionMode='sync', durationMs=5027, status='failed',
           entries=[{'kind': 'error', 'text': 'hook timed out after 5s'}], id=private)
def finish(**values):
    message = dict(method='hook/completed', params=dict(threadId=private, run=dict(run, **values)))
    assert completed(message, 'other-thread', active) is None
    return completed(message, private, active)
event = finish()
assert event == dict(hook='review-input.sh', tool='Bash', event='PreToolUse', timeout_s=5, ms=5027, outcome='timeout')
assert not slots(definition, definition)
for changes in (dict(enabled=False), dict(trustStatus='modified'), {'async': True}, dict(timeoutSec=True)):
    assert not slots(dict(definition, **changes))
for changes in (dict(sourcePath='/other'), dict(displayOrder=2), dict(executionMode='async'),
                dict(eventName='stop'), dict(durationMs=None), dict(handlerType='agent')):
    assert finish(**changes) is None
assert finish(entries=[dict(kind='error', text=private)])['outcome'] == 'failed'
assert finish(entries=[dict(kind='error', text='hook timed out after 8s')])['outcome'] == 'failed'
assert finish(status='blocked')['outcome'] == 'blocked'
# A policy denial keeps its verdict, and a long run is not a timeout.
assert finish(status='blocked', durationMs=9000)['outcome'] == 'blocked'
assert finish(entries=[], durationMs=60000)['outcome'] == 'failed'
assert finish(status='completed', durationMs=9)['outcome'] == 'completed'
assert script_name("bash -lc 'exec python3 -B /path/guard.py --arg input.sh'") == "guard.py"
assert script_name('echo input.sh') is None and script_name('bash -c "echo input.sh"') is None
for name in ('gh-axi', 'chrome-devtools-axi'):
    assert script_name(name) == script_name('/tools/' + name) == name
    assert script_name('echo ' + name) is None
    assert script_name('bash -lc "echo ' + name + '"') is None
    assert script_name(name + ' --argument ' + private) is None
assert script_name(private) is None
project_hooks = json.loads((Path(scripts).parent / '.codex/hooks.json').read_bytes())['hooks']
for kind, name in [('SessionStart', 'fm-sessionstart-run.sh'), ('PreToolUse', 'fm-pretool-check.sh')]:
    command = project_hooks[kind][0]['hooks'][0]['command']
    assert script_name(command) == name, kind
    assert script_name(command.replace(name, private + '.sh')) is None
    assert script_name(command[:-1] + '; echo ' + private + "'") is None
    assert next(iter(slots(dict(definition, command=command)).values()))[0] == name
assert script_name(project_hooks['Stop'][0]['hooks'][0]['command']) is None
assert tool_name('^(Bash|apply_patch)$') == 'unknown'
assert tool_name('apply_patch') == 'apply_patch'
assert tool_name(private) == 'unknown'

class Ineligible:
    sequence = 0

    def upgrade(self):
        pass

    def request(self, method, params, **kwargs):
        if method == 'initialize':
            return {}
        if method == 'thread/loaded/list':
            return {'data': [private]}
        assert method == 'thread/read' and params == {'threadId': private, 'includeTurns': False}
        return dict(cwd=workspace, parent=None, ephemeral=False, status='active') | self.change

    def send(self, message):
        assert message['method'] in ('initialized', 'hooks/list'), 'attempted to join an ineligible worker'

    def line(self):
        return {'id': self.sequence, 'result': {'data': [dict(cwd=workspace, hooks=[definition])]}}

for change in [dict(parent='other'), dict(cwd='/different'), dict(ephemeral=True), dict(status='notLoaded'), {}]:
    stub = Ineligible()
    stub.change = change
    checks = iter([True, False])
    observe(stub, private, workspace, os.getpid(), lambda: next(checks))

emit(event, os.getpid())
os.environ['FM_DIAGNOSTICS'] = '0'
emit(event, os.getpid())
subprocess.run(['bash', str(Path(scripts) / 'fm-diag.sh'), 'export', archive], check=True, stdout=subprocess.DEVNULL)
with zipfile.ZipFile(archive) as saved:
    for raw in (Path(log).read_text(), saved.read('events.jsonl').decode()):
        assert private not in raw
        row = json.loads(raw)
        assert row['e'] == 'hook.run' and row['role'] == 'worker' and row['harness'] == 'codex'
        assert all(row[k] == value for k, value in event.items())
        assert not set(row).intersection({'command','prompt','text','entries','sourcePath','rc'})
PY
  pass "Codex worker hook summaries retain a named native timeout without commands, prompts or output"
}

test_codex_hook_results_during_join() {
  : > "$LOG"
  python3 -IB - "$ROOT/bin" "$LOG" <<'PY' || fail "hook results delivered during the join were lost"
import json
import os
from pathlib import Path
import runpy
import sys
from unittest.mock import Mock

scripts, log = sys.argv[1:]
sys.path.insert(0, scripts)
from fm_codex_hooks import coverage, observe

private = 'REDACTED_FIXTURE'
workspace = '/project/' + private
source = workspace + '/.codex/hooks.json'
definition = dict(handlerType='command', source='project', sourcePath=source, eventName='preToolUse',
                  timeoutSec=5, displayOrder=3, matcher='^Bash$', enabled=True, trustStatus='trusted',
                  command=f'bash "{workspace}/review-input.sh" --arg {private}')
run = dict(handlerType='command', source='project', sourcePath=source, eventName='preToolUse',
           displayOrder=3, executionMode='sync', durationMs=5027, status='failed',
           entries=[{'kind': 'error', 'text': 'hook timed out after 5s'}], id=private)
def result(thread=private, **values):
    return dict(method='hook/completed', params=dict(threadId=thread, run=dict(run, **values)))

class Joining:
    sequence = 0
    pending = b'frame'

    def __init__(self):
        self.queue, self.sent = [], []

    def upgrade(self):
        pass

    def request(self, method, params, **kwargs):
        if method == 'initialize':
            return {}
        if method == 'thread/loaded/list':
            return {'data': [private]}
        assert method == 'thread/read' and params == {'threadId': private, 'includeTurns': False}
        return dict(cwd=workspace, parent=None, ephemeral=False, status='active')

    def send(self, message):
        self.sent.append(message['method'])
        if message['method'] == 'hooks/list':
            self.queue.append({'id': message['id'], 'result': {'data': [dict(cwd=workspace, hooks=[definition])]}})
        elif message['method'] == 'thread/resume':
            assert message['params'] == {'threadId': private, 'excludeTurns': True}
            # The subscription starts before Codex writes the join response.
            self.queue += [result(), result(thread='other-thread', status='blocked'),
                           {'id': message['id'], 'result': {'thread': {'id': private, 'cwd': workspace}}},
                           {'id': 90, 'method': 'item/commandExecution/requestApproval', 'params': {}},
                           result(status='blocked', entries=[], durationMs=12),
                           {'method': 'thread/closed', 'params': {'threadId': private}}]

    def line(self):
        return self.queue.pop(0)

client = Joining()
observe(client, private, workspace, os.getpid(), lambda: True,
        coverage_report=lambda verdict: coverage(os.getpid(), verdict))
assert client.sent == ['initialized', 'hooks/list', 'thread/resume'], client.sent
assert not client.queue
# A local resume can bind correctly without exposing a native result stream.
binding = runpy.run_path(str(Path(scripts) / 'fm-codex-activity.py'))['bind_open_session']
record = Mock()
binding.__globals__.update(metadata=lambda *_: dict(busy_gen='launch', harness='codex'),
                           open_rollout=lambda *_: private, bind=record)
assert binding(Path(log).parent, 'worker', 'launch', workspace, os.getpid(), alive=lambda: True)
record.assert_called_once()
raw = Path(log).read_text()
assert private not in raw
rows = [json.loads(line) for line in raw.splitlines()]
routes = [r['outcome'] for r in rows if r['e'] == 'hook.observer']
assert routes == ['subscribed', 'local-no-stream'], rows
rows = [r for r in rows if r['e'] == 'hook.run']
assert [(r['hook'], r['event'], r['tool'], r['timeout_s'], r['ms'], r['outcome']) for r in rows] == [
    ('review-input.sh', 'PreToolUse', 'Bash', 5, 5027, 'timeout'),
    ('review-input.sh', 'PreToolUse', 'Bash', 5, 12, 'blocked')], rows
PY
  pass "Codex worker hook results that precede the join response keep their timeout and denial verdicts"
}

test_operation_stages() {
  local home="$TMP_ROOT/operation-home" archive="$TMP_ROOT/stages.zip" rc
  mkdir -p "$home/state" "$home/config"
  : > "$LOG"
  printf '%s' '{"stop_hook_active":true}' | FM_HOME="$home" bash "$ROOT/bin/fm-turnend-guard.sh" || fail "guard failed"
  FM_HOME="$home" bash "$ROOT/bin/fm-send.sh" absent hello >/dev/null 2>&1; rc=$?
  [ "$rc" -ne 0 ] || fail "missing send target succeeded"
  FM_HOME="$home" bash "$ROOT/bin/fm-teardown.sh" absent >/dev/null 2>&1; rc=$?
  [ "$rc" -ne 0 ] || fail "missing cleanup target succeeded"
  jq -e -s '
    ([.[] | select(.e == "operation.stage" and .operation == "stop-guard" and .stage == "input" and .rc == 0)] | length) == 1
    and ([.[] | select(.e == "operation.stage" and .operation == "protected-send" and .stage == "resolve" and .rc != 0)] | length) == 1
    and ([.[] | select(.e == "operation.stage" and .operation == "cleanup" and .rc != 0)] | length) == 1
    and ([.[] | select(.e == "hook.run" and .hook == "stop-guard") | .run] == ([.[] | select(.e == "operation.stage" and .operation == "stop-guard") | .run] | unique))
    and all(.[] | select(.e == "operation.stage"); (.ms | type) == "number" and .ms >= 0 and (.run | type) == "number")
  ' "$LOG" >/dev/null || fail "operation stage records missing: $(cat "$LOG")"
  "$DIAG" export "$archive" >/dev/null || fail "stage export failed"
  if ! python3 - "$archive" <<'PYTEST'
import json, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    events = [json.loads(line) for line in archive.read('events.jsonl').splitlines()]
assert {e['operation'] for e in events if e['e'] == 'operation.stage'} == {'stop-guard', 'protected-send', 'cleanup'}
PYTEST
  then fail "export dropped operation stages"; fi
  pass "guard, protected send and cleanup record and export stages"
}

test_macos_stage_clock() {
  : > "$LOG"
  DIAG_FILE="$DIAG" bash -c 'OSTYPE=darwin; unset EPOCHREALTIME; . "$DIAG_FILE"; fm_diag_stage_begin fixture wait; sleep 0.2; fm_diag_stage_end' \
    || fail "macOS clock fixture failed"
  jq -e 'select(.e == "operation.stage" and .operation == "fixture" and .stage == "wait" and .ms >= 200)' "$LOG" >/dev/null \
    || fail "macOS clock fixture did not measure the wait: $(cat "$LOG")"
  pass "stage timing works without Bash EPOCHREALTIME on the macOS path"
}

test_worker_sample_counts_unreaped_zombies() {
  local state="$TMP_ROOT/state" pid i
  mkdir -p "$state"
  printf 'harness=codex\n' > "$state/t1.meta"
  : > "$LOG"
  # The scoped parent forks a child that exits at once and is never reaped.
  FM_WORKER_PROCESS_SCOPE="$state/t1:1" python3 -c '
import os, time
if os.fork() == 0:
    os._exit(0)
time.sleep(30)
' &
  pid=$!
  for i in 1 2 3 4 5 6 7 8 9 10; do
    ps -axo ppid=,stat= | awk -v p="$pid" '$1 == p && $2 ~ /^Z/ { found = 1 } END { exit !found }' && break
    sleep 0.2
  done
  python3 "$ROOT/bin/fm-worker-processes.py" sample "$state" || fail "sample exits nonzero"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  jq -e -s --arg task "$("$DIAG" id t1)" 'length == 1 and .[0].e == "worker.procs" and .[0].task == $task
    and .[0].harness == "codex" and .[0].procs >= 1 and .[0].zombies == 1' "$LOG" >/dev/null \
    || fail "worker sample wrong (tries=$i): $(cat "$LOG")"
  pass "worker sample counts a scope's processes and its unreaped zombies"
}

test_watcher_phase_parts() {
  local home="$TMP_ROOT/phase-home"
  mkdir -p "$home/state" "$home/config" "$home/data"
  : > "$LOG"
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash -c '. "$1"; WATCHER_PHASE=worker-signals WATCHER_PID=$$
      watcher_phase_part slow; sleep 1.2; watcher_phase_part quick; watcher_phase_part ""' _ "$ROOT/bin/fm-watch.sh" \
    || fail "phase parts failed"
  jq -e -s '[.[] | select(.e == "operation.stage")] | length == 1 and .[0].operation == "worker-signals"
    and .[0].stage == "slow" and .[0].ms >= 1000' "$LOG" >/dev/null \
    || fail "a phase did not record exactly its slow part: $(cat "$LOG")"
  pass "a watcher phase records the parts that take a second or more"
}

test_wake_presentation_and_acknowledgement() {
  local home="$TMP_ROOT/wake-home" out seq generation home_id
  local -x FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
  local -x FM_WAKE_QUEUE='' FM_WAKE_QUEUE_LOCK=''
  mkdir -p "$home/state"
  : > "$LOG"
  bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_append check diag-test "test wake"' _ "$ROOT" \
    || fail "wake append failed"
  out=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1)
  seq=$(printf '%s\n' "$out" | awk -F '\t' 'NF >= 5 && $3 ~ /^(signal|stale|check|heartbeat)$/ { print $2 }')
  generation=$(printf '%s\n' "$out" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-]*\).*/\1/p' | sort -u)
  [ -n "$seq" ] && [ -n "$generation" ] || fail "drain printed no complete notice and acknowledgement generation: $out"
  home_id=$("$DIAG" id "home:$(cd "$home" && pwd -P)")
  jq -e -s --arg home "$home_id" '[.[] | select(.e != "operation.stage")] | length == 1 and (first | .e == "wake.present" and
    .home == $home and .actor == "main" and .kind == "check" and (.age_s | type) == "number")' \
    "$LOG" >/dev/null || fail "first drain did not record presentation before acknowledgement: $(cat "$LOG")"
  jq -e -s '([.[] | select(.e == "operation.stage" and .operation == "status-presentation") | .stage] as $parts
    | ($parts | index("lock") != null and index("snapshot") != null and index("annotations") != null))
    and any(.[]; .e == "operation.stage" and .operation == "wake-drain" and .stage == "status-presentation")' \
    "$LOG" >/dev/null || fail "the status presentation was not timed by part: $(cat "$LOG")"
  bash "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail "presentation replay failed"
  sleep 1
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seq" --recovery-generation "$generation" \
    || fail "acknowledgement failed"
  jq -e -s --arg home "$home_id" '[.[] | select(.e != "operation.stage")] | length == 2 and .[1].e == "wake.ack" and
    .[1].home == $home and .[1].row == .[0].row and .[1].after_present_s >= 1 and
    .[1].age_s == .[0].age_s + .[1].after_present_s' "$LOG" >/dev/null \
    || fail "replay or acknowledgement did not preserve the first delivery sample: $(cat "$LOG")"
  assert_absent "$home/state/.wake-presented" "presentation bookkeeping is removed once all wakes are acknowledged"
  pass "first presentation is sampled once and correlated with later acknowledgement"
}

test_pause_does_not_become_delivery_delay() {
  local home="$TMP_ROOT/paused-home"
  local -x FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
  local -x FM_WAKE_QUEUE='' FM_WAKE_QUEUE_LOCK=''
  mkdir -p "$home/state/primary-actions/fixture" "$home/data"
  printf '%s\n' 'test wake' > "$home/state/primary-actions/fixture/notice"
  : > "$LOG"
  printf '%s\n' "$(date +%s)" "test pause" > "$home/state/.pause-general"
  bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_append check primary-action:fixture:notice "test wake"' _ "$ROOT" \
    || fail "wake append during pause failed"
  bash "$ROOT/bin/fm-pause-general.sh" --home-only off >/dev/null || fail "resume failed"
  bash "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail "drain after resume failed"
  jq -e -s '[.[] | select(.e != "operation.stage")] | length == 1 and
    (first | .e == "wake.present" and .proof == "fallback-output" and
      .eligible_age_s >= 0 and .eligible_age_s <= .age_s)' \
    "$LOG" >/dev/null || fail "the elapsed pause was recorded as delivery delay: $(cat "$LOG")"
  pass "a resumed wake records its observed eligible wait separately from its total age"
}

test_unavailable_wake_clock_preserves_delivery() {
  local home="$TMP_ROOT/unavailable-clock" output generation
  local -x FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
  local -x FM_WAKE_QUEUE='' FM_WAKE_QUEUE_LOCK=''
  mkdir -p "$home/state/.wake-presented" "$home/data"
  bash -c '. "$1/bin/fm-wake-lib.sh" && fm_wake_append check fixture "deliver despite an unreadable clock"' _ "$ROOT" ||
    fail "unavailable clock blocked enqueue"
  output=$(bash "$ROOT/bin/fm-wake-drain.sh" 2> "$home/drain.err") ||
    fail "unavailable clock blocked presentation"
  assert_contains "$output" 'deliver despite an unreadable clock'
  generation=$(fm_test_wake_generation "$home/drain.err")
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 1 --recovery-generation "$generation" >/dev/null 2>&1 ||
    fail "unavailable clock blocked acknowledgement"
  [ ! -s "$home/state/.wake-queue" ] || fail "acknowledgement did not retire the row"
  pass "an unavailable diagnostic clock preserves enqueue, presentation and acknowledgement"
}

test_export_resalts_and_filters() {
  local out="$TMP_ROOT/export.zip" second="$TMP_ROOT/export2.zip"
  : > "$LOG"
  "$DIAG" emit worker.procs task=private-task procs=3
  printf '%s\n' '{"t":"2026-01-01T00:00:00+00:00","c":"firstmate","e":"worker.procs","task":"live-0123456789abcdef","extra":"private"}' 'bad json' >> "$LOG"
  "$DIAG" export "$out" || fail "export failed"
  "$DIAG" export "$second" || fail "second export failed"
  if ! python3 - "$out" "$second" <<'PYTEST'
import json, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as a, zipfile.ZipFile(sys.argv[2]) as b:
    rows = [json.loads(line) for line in a.read('events.jsonl').splitlines()]
    other = [json.loads(line) for line in b.read('events.jsonl').splitlines()]
    manifest = json.loads(a.read('manifest.json'))
    assert len(rows) == 2 and rows[0]['procs'] == 3
    assert rows[0]['task'].startswith('t-') and rows[0]['task'] != other[0]['task']
    assert 'extra' not in rows[1] and 'private-task' not in str(rows)
    assert manifest['component'] == 'firstmate' and manifest['installed_version']
PYTEST
  then fail "export contents invalid"; fi
  "$DIAG" export "$out" >/dev/null 2>&1 && fail "export replaced an existing file"
  pass "export filters records, re-salts task ids and preserves existing files"
}

test_timings_and_worker_intervals() {
  local -x FM_DIAGNOSTICS_HOME="$TMP_ROOT/timings" FM_DIAGNOSTICS=1
  local dir="$FM_DIAGNOSTICS_HOME/firstmate" log
  log="$dir/events.jsonl"
  (
    set -eu
    # shellcheck source=bin/fm-diag.sh
    . "$DIAG"
    fm_diag_emit task.state task=private-case state=created
    fm_diag_flow_begin spawn private-case validate
    fm_diag_flow_step checkout
    fm_diag_flow_end 1 checkout-timeout
    fm_diag_flow_end 1 checkout-timeout
    fm_diag_flow_begin suite private-case queue private-suite
    fm_diag_flow_step remote
    fm_diag_flow_end 0
    fm_diag_emit operation.flow operation=private-case stage=private-case reason=private-case item=private-case
  ) || fail "recording a flow changed the caller's status"
  [ -s "$log" ] || fail "no timings were recorded"
  mv "$log" "$dir/events.1.jsonl"
  python3 -IB - "$ROOT/bin" "$dir" "$TMP_ROOT" <<'PY' || fail "timings report"
import datetime, json, os, subprocess, sys, zipfile
from pathlib import Path
from types import SimpleNamespace
scripts, root, tmp = map(Path, sys.argv[1:])
sys.path.insert(0, str(scripts))
import fm_durations as d

diag = ["bash", str(scripts / "fm-diag.sh")]
task = d.identity(root, "private-case")
assert subprocess.check_output(diag + ["id", "private-case"], text=True).strip() == task
old = (root / "events.1.jsonl").read_bytes()
assert b"private-" not in old
rows = [json.loads(line) for line in old.splitlines()]
assert sum(r.get("outcome") == "timeout" for r in rows) == 1
assert rows[2]["previous"] == "validate" and rows[2]["stage"] == "checkout"
assert rows[3]["rc"] == 1 and rows[3]["reason"] == "checkout-timeout"
assert all(r["task"] == task for r in rows[:-1])
assert len({r["item"] for r in rows if "item" in r}) == 1
assert (root / "events.1.jsonl").stat().st_mode & 0o077 == 0

# Durable task job transitions, including spawn errors, never copy command data.
job = tmp / "private-case.jobs" / "private-name.json"
job.parent.mkdir()
(tmp / "private-case.meta").write_text("kind=ship\n")
env = dict(os.environ)
env.pop("FM_WORKER_PROCESS_SCOPE", None)
subprocess.run([sys.executable, "-B", str(scripts / "fm-task-job.py"), str(tmp), "private-case",
                "private-name", "private-command"], env=env, stdout=subprocess.DEVNULL, check=True)
d.job(job, dict(state="starting"))
d.job(job, dict(state="failed", error="private-error"))
log = root / "events.jsonl"
unit = dict(kind="test", owner="private-case", id="private-unit")
usage = SimpleNamespace(ru_utime=0.02, ru_stime=0.01, ru_maxrss=1024)
clock = d.time
try:
    d.time = SimpleNamespace(monotonic=iter([20, 21, 24, 30]).__next__)
    d.governed(unit, "begin")
    unit["wait"] = {"cause": "memory kept for the owner"}
    d.governed(unit, "step")
    d.governed(unit, "step", started=24)
    d.governed(unit, "end", 0, 24, 2, usage, 1048576)
finally:
    d.time = clock
state = {"level": "high"}
for now in (120, 121, 179, 180):
    d.host("agents-first", dict(cores=4), dict(busy=2.25, pool=1.5, available=3 << 30, load1=3),
           [dict(state="queued"), dict(state="active", paused=100)], state, now)
data = d.report(root)
assert data["pressure"] == {"high": 2} and data["host"]["queued"] == data["host"]["paused"] == 1
assert data["host"]["available_mib"] == 3072 and data["host"]["pool_milli"] == 1500
assert data["open_count"] == 0
test = next(r for r in data["recent"] if r["operation"] == "test")
assert (test["ms"], test["wait_ms"], test["exec_ms"], test["paused_ms"]) == (10000, 4000, 4000, 2000)
assert test["reason"] == "memory" and test["cpu_ms"] == 30 and test["peak_kib"] == 1024
assert data["issues"][0]["operation"] == "task-job" and data["issues"][0]["reason"] == "launch"
assert b"private-" not in log.read_bytes()
with log.open("ab") as f:
    f.write(b'broken\n\xff\n[]\n{"e":"host.sample","c":"firstmate","t":null}\n')
    f.write(json.dumps(dict(rows[2], stage="private-stage", reason="private-reason")).encode() + b"\n")
    f.write(b'{"e":')
view = json.loads(subprocess.check_output(diag + ["report", "--task", "private-case", "--json"]))
assert view["host"] is None and len(view["tasks"]) == 1 and view["tasks"][0]["task"] == task
assert view["timings"]["test.wait"]["p95_ms"] == 4000
assert "private-" not in str(view)
assert b"Recent issues" in subprocess.check_output(diag + ["report", "--limit", "2"])
exports = []
for index in (1, 2):
    out = tmp / f"flow{index}.zip"
    subprocess.run(diag + ["export", str(out)], check=True, stdout=subprocess.DEVNULL)
    with zipfile.ZipFile(out) as z:
        raw = z.read("events.jsonl")
    assert b"private-" not in raw and task.encode() not in raw and rows[2]["run"].encode() not in raw
    exports.append([json.loads(line) for line in raw.splitlines()])
for key in ("run", "task"):
    assert exports[0][1][key] == exports[0][2][key] != exports[1][1][key]
assert exports[0][4]["item"] != exports[1][4]["item"]

# Fixed timestamps exercise hours of history without sleeping.
base = 1700000000000
def event(seconds, name, **fields):
    stamp = datetime.datetime.fromtimestamp(base / 1000 + seconds, d.UTC).isoformat()
    return dict(t=stamp, c="firstmate", e=name, task=task, **fields)
def flow(seconds, op, phase, stage, run):
    return event(seconds, "operation.flow", operation=op, stage=stage, phase=phase,
                 run="r" + str(run) * 16, outcome="ok" if phase == "end" else None)
timeline = [
    event(-8000, "task.state", state="failed"),
    event(0, "task.state", state="created"),
    flow(2, "spawn", "end", "commit", 1), flow(5, "park", "end", "publish", 2),
    flow(11, "resume", "end", "confirm", 3), event(14, "task.state", state="done"),
    flow(16, "teardown", "end", "records", 4), flow(17, "spawn", "begin", "checkout", 5),
    flow(18, "test", "begin", "queue", 6), flow(999, "park", "step", "stop-agent", 7)]
log.write_text("".join(json.dumps(row) + "\n" for row in timeline))
data = d.report(root, hours=1, now=base + 1000000)
worker = data["tasks"][0]
assert worker["duration_ms"] == 14000 and worker["launched_ms"] == 8000 and worker["parked_ms"] == 6000
assert data["open_count"] == 3 and not data["issues"]
assert [f["status"] for f in data["open"]] == ["completion-missing", "waiting", "open"]
assert data["open"][0]["stage"] == "checkout" and data["open"][0]["quiet_ms"] == 983000
assert d.report(root, hours=1, stalled_after=2000, now=base + 1000000)["open"][0]["status"] == "open"
steps = [
    flow(0, "suite", "begin", "queue", 8),
    dict(flow(1, "suite", "step", "remote-queue", 8), previous="remote-connect", step_ms=1000),
    dict(flow(19, "suite", "step", "remote-run", 8), previous="remote-queue", step_ms=18000),
    dict(flow(22, "suite", "step", "remote-return", 8), previous="remote-run", step_ms=3000),
    dict(flow(23, "suite", "end", "remote", 8), ms=23000, step_ms=23000)]
log.write_text("".join(json.dumps(row) + "\n" for row in steps[:2]))
assert d.report(root, now=base + 1000000)["open"][0]["status"] == "waiting"
log.write_text("".join(json.dumps(row) + "\n" for row in steps + [steps[-2]]))
data = d.report(root, now=base + 1000000)
assert not data["open"] and data["recent"][0]["exec_ms"] == 3000
assert data["timings"]["suite.wait"]["max_ms"] == 18000
assert data["timings"]["suite.remote-run"]["count"] == 1
samples = [event(n, "disk.sample", total_kib=size, free_kib=free) for n, (size, free) in
           enumerate(((20, 15), (30, 17), (30, 4), (30, 9), (30, 32), (30, "private")))]
log.write_text("".join(json.dumps(sample) + "\n" for sample in samples))
disk = d.report(root, now=base + 1000000)["disk"]
assert (disk["free_kib"], disk["min_free_kib"], disk["samples"], disk["change_kib"]) == (9, 4, 3, -8)
PY
  FM_DIAGNOSTICS=0 FM_DIAGNOSTICS_HOME="$TMP_ROOT/disabled" bash -c \
    '. "$1"; fm_diag_flow_begin spawn sample; fm_diag_flow_step checkout; fm_diag_flow_end 1' _ "$DIAG" ||
    fail "disabled flow changed status"
  [ ! -e "$TMP_ROOT/disabled" ] || fail "disabled diagnostics created files"
  pass "task, worker, job, resource and queue timings survive rotation and separate waits from missing completion"
}

test_captured_event_epoch() (
  mkdir -p "$FM_DIAGNOSTICS_HOME/firstmate"
  : > "$LOG"
  DIAG_FILE="$DIAG" bash -s <<'SH' || fail 'could not record captured events'
. "$DIAG_FILE"
# Force the path used by the stock macOS shell even on modern Bash.
printf() {
  if [ "$1" = -v ] && [ "$2" = stamp ] && [[ "$3" = *')T' ]]; then return 1; fi
  builtin printf "$@"
}
_fm_event_time=1704067200999 fm_diag_emit operation.stage operation=fixture stage=before run=111 ms=4 rc=0
_fm_event_time=1704067201001 fm_diag_emit operation.stage operation=fixture stage=after run=111 ms=2 rc=0
SH
  jq -es 'map(.t) == ["2024-01-01T00:00:00.999+00:00","2024-01-01T00:00:01.001+00:00"]' "$LOG" >/dev/null ||
    fail 'the fallback mixed current seconds and captured milliseconds'
  pass 'captured milliseconds keep their original second across a clock boundary'
)

if [ "${FM_TEST_ONLY:-}" = hook-outcomes ]; then
  mkdir -p "${LOG%/*}"
  test_hook_timing_keeps_exit_status
  test_hook_protocol_outcomes
  test_codex_native_hook_diagnostics
  test_codex_hook_results_during_join
  exit
fi
if [ "${FM_TEST_ONLY:-}" = captured-clock ]; then
  test_captured_event_epoch
  test_macos_stage_clock
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = codex-hooks ]; then
  test_codex_native_hook_diagnostics
  test_codex_hook_results_during_join
  exit $?
fi
test_captured_event_epoch
test_emit_keeps_only_schema_tokens
test_hook_timing_keeps_exit_status
test_hook_protocol_outcomes
test_codex_native_hook_diagnostics
test_codex_hook_results_during_join
test_operation_stages
test_macos_stage_clock
test_worker_sample_counts_unreaped_zombies
test_watcher_phase_parts
test_wake_presentation_and_acknowledgement
test_pause_does_not_become_delivery_delay
test_unavailable_wake_clock_preserves_delivery

test_export_resalts_and_filters
test_timings_and_worker_intervals
