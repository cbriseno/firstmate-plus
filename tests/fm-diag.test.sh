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
    and .[1].hook == "pretool-cd" and .[1].rc == 0 and (.[1].harness | type) == "string"' "$LOG" >/dev/null \
    || fail "hook.run records missing or wrong: $(cat "$LOG")"
  pass "hook timing records each run and keeps its exit status"
}

test_codex_native_hook_diagnostics() {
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

test_emit_keeps_only_schema_tokens
test_hook_timing_keeps_exit_status
test_codex_native_hook_diagnostics
test_operation_stages
test_macos_stage_clock
test_worker_sample_counts_unreaped_zombies
test_watcher_phase_parts
test_wake_presentation_and_acknowledgement
test_pause_does_not_become_delivery_delay
test_unavailable_wake_clock_preserves_delivery

test_export_resalts_and_filters
