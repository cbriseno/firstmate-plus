#!/usr/bin/env bash
# tests/fm-fleet-ledger.test.sh - the opt-in fleet activity ledger, driven
# through the real producers: bin/fm-spawn.sh (fake tmux, real git worktree),
# the real watcher through bin/fm-watch-checkpoint.sh, bin/fm-pr-check.sh,
# bin/fm-merge-local.sh, the shared PR merge outcome in bin/fm-merge-outcome-lib.sh, and
# bin/fm-teardown.sh. docs/fleet-ledger.md owns the record contract.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fleet-ledger)

make_fakebin() {  # <dir>
  local fakebin
  fakebin=$(fm_fakebin "$1")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
window_file="$(dirname "$0")/.spawn-window"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  capture-pane) printf 'esc to interrupt\n' ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    ;;
  kill-window) : > "$window_file" ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse no-mistakes
  printf '%s\n' "$fakebin"
}

# Sets HOME_DIR PROJ_DIR WT_DIR FAKEBIN TASK for one isolated case.
make_case() {  # <name> <on|off>
  local dir="$TMP_ROOT/$1"
  HOME_DIR="$dir/home"
  PROJ_DIR="$dir/sample"
  TASK="$1-t1"
  WT_DIR="$dir/wt"
  mkdir -p "$HOME_DIR/data/$TASK" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/user-home"
  printf 'claude\n' > "$HOME_DIR/config/crew-harness"
  # These fixtures use fake lanes. Host admission policy belongs to the capacity suite.
  : > "$HOME_DIR/config/lane-capacity-policy"
  printf '%s\n' "$$" > "$HOME_DIR/state/.lock"
  touch "$HOME_DIR/state/.last-watcher-beat"
  [ "$2" = off ] || : > "$HOME_DIR/config/fleet-ledger"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "fm/$TASK"
  cat > "$HOME_DIR/data/$TASK/brief.md" <<EOF
# Task
## Captain's intent
Exercise the fleet ledger for $TASK.

## Firstmate spec
Nothing to build.
EOF
  FAKEBIN=$(make_fakebin "$dir")
}

in_home() {  # <command...>: run one real script against the case home
  env -u FM_TRACE_CONTEXT FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    HOME="$HOME_DIR/user-home" CLAUDE_CONFIG_DIR='' \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    PATH="$FAKEBIN:$PATH" "$@"
}

# Spawn, write status lines, poll once, land locally, clean up.
run_lifecycle() {
  local out
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --model claude-test --effort high --mode local-only --yolo off 2>&1) \
    || fail "spawn failed: $out"
  {
    printf 'working [at=1790000000]: setup done\n'
    printf 'needs-decision [key=pick-one]: choose "a"\\b or c\n'
    printf 'resolved: [key=pick-one]  chose a\n'
    printf 'partial line without its newline'
  } >> "$HOME_DIR/state/$TASK.status"
  # Leave time for startup and one real poll on a loaded test host.
  out=$(in_home env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 120 2>&1)
  case "$out" in *"checkpoint:"*|*"signal:"*|*"check: progress reconciliation required"*) ;; *) fail "watcher checkpoint did not run: $out" ;; esac
  LEDGER_AFTER_POLL=$(cat "$HOME_DIR/state/fleet-ledger.jsonl" 2>/dev/null || true)
  printf ' finished\ndone: ready in branch\n' >> "$HOME_DIR/state/$TASK.status"
  printf 'landed\n' > "$WT_DIR/landed.txt"
  git -C "$WT_DIR" add landed.txt
  git -C "$WT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'landed'
  out=$(in_home "$ROOT/bin/fm-merge-local.sh" "$TASK" 2>&1) || fail "local merge failed: $out"
  out=$(in_home "$ROOT/bin/fm-teardown.sh" "$TASK" 2>&1) || fail "teardown failed: $out"
}

ledger_rows() {  # <jq filter>: print one compact row per ledger record
  # These assertions concern task lifecycle order, not independent agent/usage entities.
  jq -c "select(.event != \"agent.activity\" and .event != \"agent.retired\" and .event != \"agent.liveness\" and .event != \"task.usage\") | $1" "$HOME_DIR/state/fleet-ledger.jsonl"
}

wait_for_ledger_drainer() {
  python3 - "$HOME_DIR/data/.work-ledger/.drainer.lock" <<'PY'
import fcntl, sys, time

with open(sys.argv[1], 'a') as lock:
    for _ in range(600):
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            time.sleep(0.1)
        else:
            sys.exit(0)
sys.exit('work ledger drainer did not release its slot')
PY
}

test_flag_on_records_the_task_lifecycle() {
  local rows
  make_case on-lifecycle on
  run_lifecycle

  jq -e -s 'all(.[]; .v == 1 and (.ts | type) == "number" and (.task | type) == "string")' \
    "$HOME_DIR/state/fleet-ledger.jsonl" >/dev/null \
    || fail "every record must carry v, ts, event, and task: $(cat "$HOME_DIR/state/fleet-ledger.jsonl")"
  rows=$(ledger_rows '[.event, .task] + (del(.v, .ts, .event, .task, .home, .declared_at, .observation, .status_token) | to_entries | map(.value))')
  assert_equals "$(cat <<EOF
["task.dispatched","$TASK","ship","sample","claude","claude-test"]
["task.status","$TASK","working",null," setup done"]
["task.status","$TASK","needs-decision","pick-one"," choose \"a\"\\\\b or c"]
["task.status","$TASK","resolved","pick-one"," [key=pick-one]  chose a"]
["task.status","$TASK",null,null,"partial line without its newline finished"]
["task.status","$TASK","done",null," ready in branch"]
["task.merged","$TASK","local"]
["task.cleaned_up","$TASK"]
EOF
)" "$rows" "ledger rows"
  jq -e 'select(.event == "task.status" and .state == "working") | .declared_at == 1790000000' "$HOME_DIR/state/fleet-ledger.jsonl" >/dev/null || fail "declared status time was lost"
  jq -e 'select(.event == "task.status" and .state == "done") | .declared_at == null' "$HOME_DIR/state/fleet-ledger.jsonl" >/dev/null || fail "unstamped status acquired a declared time"
  assert_not_contains "$LEDGER_AFTER_POLL" "partial line" "the poll recorded a line before its newline arrived"
  assert_contains "$LEDGER_AFTER_POLL" '"state":"needs-decision"' "the watcher poll did not record the status lines"
  assert_absent "$HOME_DIR/state/.$TASK.fleet-ledger-offset" "cleanup left the task's ledger offset behind"
  pass "flag on: dispatch, polled status lines, the local merge after its task's pending lines, and cleanup are recorded in order"
}

test_flag_on_records_a_pr_merge_once() {
  local pr_url=https://github.com/acme/sample/pull/7 rows
  make_case on-pr on
  mkdir -p "$HOME_DIR/state"
  printf 'done: PR %s checks green\n' "$pr_url" > "$HOME_DIR/state/$TASK.status"
  (
    # shellcheck source=bin/fm-merge-outcome-lib.sh
    . "$ROOT/bin/fm-merge-outcome-lib.sh"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" self \
      || fail "the merge outcome was not recorded"
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" fm_merge_outcome_report "$HOME_DIR" "$HOME_DIR/state" "$TASK" "$pr_url" poll \
      || fail "the repeated merge outcome failed"
  ) || exit 1
  rows=$(ledger_rows '[.event, .state, .via, .pr]')
  assert_equals "$(cat <<EOF
["task.status","done",null,null]
["task.merged",null,"pr","$pr_url"]
EOF
)" "$rows" "PR merge rows"
  pass "flag on: a PR merge is recorded once, after the task's pending status lines"
}

test_flag_on_records_a_pr_registration() {
  local pr_url=https://github.com/acme/sample/pull/9 rows out
  make_case on-pr-ready on
  # An unreadable forge answer: no draft refusal and no recorded head.
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/gh"
  chmod +x "$FAKEBIN/gh"
  out=$(in_home "$ROOT/bin/fm-spawn.sh" "$TASK" "$PROJ_DIR" --model claude-test --effort high --mode direct-PR --yolo off 2>&1) \
    || fail "spawn failed: $out"
  printf 'done: PR %s\n' "$pr_url" >> "$HOME_DIR/state/$TASK.status"
  out=$(in_home "$ROOT/bin/fm-pr-check.sh" "$TASK" "$pr_url" 2>&1) || fail "PR registration failed: $out"
  out=$(in_home env FM_PR_CHECK_MERGE=1 "$ROOT/bin/fm-pr-check.sh" "$TASK" "$pr_url" 2>&1) \
    || fail "merge-time PR re-record failed: $out"
  rows=$(ledger_rows '[.event, .state, .pr]')
  assert_equals "$(cat <<EOF
["task.dispatched",null,null]
["task.status","done",null]
["task.pr_ready",null,"$pr_url"]
EOF
)" "$rows" "PR registration rows"
  pass "flag on: registering a PR records task.pr_ready with its full URL after the task's pending status lines, and the merge-time re-record adds nothing"
}

# Scaffold a real brief for TASK and print its status command, filled the way a
# worker fills it.
# Optional arguments are the scaffold's state and config overrides; the
# scaffold runs from the home, so a relative config override names its config/.
worker_status_command() {  # <state> <note> [<state-dir> [<config-dir>]]
  local cmd
  rm -rf "${HOME_DIR:?}/data/$TASK"
  (cd "$HOME_DIR" && in_home env FM_STATE_OVERRIDE="${3:-$HOME_DIR/state}" \
    FM_CONFIG_OVERRIDE="${4:-$HOME_DIR/config}" \
    "$ROOT/bin/fm-brief.sh" "$TASK" sample --mode no-mistakes >/dev/null) \
    || fail "brief scaffold failed"
  printf '## Queued\n\n- [ ] %s - Ledger fixture (repo: sample)\n' "$TASK" > "$HOME_DIR/data/backlog.md"
  printf '%s\n' '- sample [local-only +yolo] - Fixture project' > "$HOME_DIR/data/projects.md"
  # shellcheck disable=SC2016 # Match literal backticks in the generated brief.
  cmd=$(sed -n '/^Status command: `/s/^Status command: `\(.*\)`$/\1/p' "$HOME_DIR/data/$TASK/brief.md" | head -1)
  [ -n "$cmd" ] || fail "the brief carries no status command"
  cmd=${cmd//\{state\}/$1}
  cmd=${cmd//\{what is happening now\}/ledger test in progress}
  printf '%s\n' "${cmd//\{one short line\}/$2}"
}

# A plain status publishes its card only over an existing progress plan
# (fm-task-status.sh header), so cases about card publication declare one.
seed_progress_plan() {
  local out
  printf '%s\n' '{"phase":"implementation","progress":{"steps":[{"label":"Fix","state":"active"}]}}' \
    > "$HOME_DIR/progress-input.json"
  out=$(in_home "$ROOT/bin/fm-tasks-axi.sh" presentation "$TASK" --presentation-file "$HOME_DIR/progress-input.json" 2>&1) \
    || fail "could not seed the progress plan: $out"
}

# Run a filled status command as a worker would: a plain shell with no
# firstmate environment.
run_worker_command() {  # <command>
  cat > "$FAKEBIN/date" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = +%s ]; then printf '%s\n' 1790000000; else exec /bin/date "$@"; fi
SH
  chmod +x "$FAKEBIN/date"
  env -i PATH="$FAKEBIN:$PATH" HOME="$HOME_DIR/user-home" bash -c "$1"
}

test_worker_status_line_is_recorded_when_written() {
  local out
  make_case on-immediate on
  mkdir -p "$HOME_DIR/data"
  out=$(run_worker_command "$(worker_status_command needs-decision 'pick a lamp colour')" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "needs-decision [at=1790000000]: pick a lamp colour" \
    "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  assert_equals '["task.status","needs-decision"," pick a lamp colour"]' \
    "$(ledger_rows 'select(.event == "task.status") | [.event, .state, .text]')" "ledger status right after the append"
  # A plain status without a progress plan publishes no presentation (fm-task-status.sh header).
  assert_equals '' "$(ledger_rows 'select(.event == "task.presentation") | .event')" "no presentation for a plain status"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "backstop capture failed: $out"
  assert_equals 1 "$(wc -l < "$HOME_DIR/state/fleet-ledger.jsonl" | tr -d ' ')" \
    "only the status record after the backstop capture"
  pass "flag on: a worker's status command records its line at once, and the watcher backstop does not record it again"
}

test_worker_status_line_is_recorded_under_a_state_override() {
  local out state_dir
  make_case on-state-override on
  state_dir="$TMP_ROOT/on-state-override/elsewhere/state"
  mkdir -p "$HOME_DIR/data" "$state_dir"
  out=$(run_worker_command "$(worker_status_command blocked 'need a token' "$state_dir")" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals "blocked [at=1790000000]: need a token" "$(cat "$state_dir/$TASK.status")" "status log"
  assert_equals '["task.status","blocked"]' \
    "$(jq -c 'select(.event == "task.status") | [.event, .state]' "$state_dir/fleet-ledger.jsonl" 2>/dev/null)" \
    "ledger rows right after the append"
  pass "flag on, state override outside the home: the worker's status command records its line at once"
}

test_worker_status_line_is_recorded_under_a_relative_config_override() {
  local out
  make_case on-relative-config on
  mkdir -p "$HOME_DIR/data"
  out=$(cd "$PROJ_DIR" && run_worker_command \
    "$(worker_status_command needs-decision 'which lamp' "$HOME_DIR/state" config)" 2>&1) \
    || fail "the worker status command failed: $out"
  assert_equals '["task.status","needs-decision"]' "$(ledger_rows 'select(.event == "task.status") | [.event, .state]')" \
    "ledger rows right after the append"
  pass "flag on, relative config override: a worker running elsewhere still records its line at once"
}

test_worker_status_command_fails_when_the_append_fails() {
  local out rc=0
  make_case on-append-fails on
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state/$TASK.status"
  out=$(run_worker_command "$(worker_status_command failed 'tests broke')" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "the worker status command succeeded although its append failed: $out"
  [ ! -e "$HOME_DIR/state/fleet-ledger.jsonl" ] || fail "a failed append still wrote a ledger record"
  pass "append failing: the worker's status command exits nonzero and records nothing"
}

test_worker_status_line_lands_when_the_ledger_fails() {
  local out cmd
  make_case on-failing on
  mkdir -p "$HOME_DIR/data"
  cmd=$(worker_status_command failed 'tests broke')
  seed_progress_plan
  wait_for_ledger_drainer || fail "could not finish the seed presentation"
  rm -f "$HOME_DIR/state/fleet-ledger.jsonl"
  mkdir -p "$HOME_DIR/state/fleet-ledger.jsonl"
  out=$(run_worker_command "$cmd" 2>&1) || fail "ledger failure delayed the canonical checkpoint: $out"
  printf '%s' "$out" | jq -e '.ok and .state == "published" and .lifecycle.evidence.current' >/dev/null \
    || fail "the saved checkpoint was not confirmed: $out"
  wait_for_ledger_drainer || fail "the failed append did not release the drain slot"
  compgen -G "$HOME_DIR/data/.work-ledger/.committed-*" >/dev/null \
    || fail "the failed append lost the saved checkpoint event"
  [ -s "$HOME_DIR/data/$TASK/presentation.json" ] || fail "ledger failure lost the saved presentation"
  assert_equals "failed [at=1790000000]: tests broke" \
    "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  rmdir "$HOME_DIR/state/fleet-ledger.jsonl"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "backstop capture failed: $out"
  assert_equals '["task.status","failed"]' "$(ledger_rows '[.event, .state]')" \
    "ledger rows after the backstop capture"
  in_home python3 "$ROOT/bin/fm_delivery.py" ledger-task --task "$TASK" || fail "could not replay the owner journal"
  wait_for_ledger_drainer || fail "the recovered journal did not drain"
  assert_equals '"task.presentation"' "$(ledger_rows 'select(.event == "task.presentation") | .event')" \
    "the recovered presentation reached the ledger"
  pass "ledger failure keeps the status and checkpoint, and recovery publishes both"
}

test_worker_status_line_with_the_flag_absent() {
  local out leftovers cmd
  make_case off-immediate off
  mkdir -p "$HOME_DIR/data"
  cmd=$(worker_status_command 'done' 'ready')
  seed_progress_plan
  out=$(run_worker_command "$cmd" 2>&1) \
    || fail "the worker status command failed: $out"
  printf '%s' "$out" | jq -e '.ok == true and .state == "published"' >/dev/null \
    || fail "worker status did not publish its card: $out"
  assert_equals "done [at=1790000000]: ready" "$(cat "$HOME_DIR/state/$TASK.status")" "status log"
  leftovers=$(cd "$HOME_DIR/state" && find . -name '*fleet-ledger*')
  assert_equals "" "$leftovers" "ledger files with the flag absent"
  pass "flag off: the worker's status command publishes its card and leaves no ledger file, offset, or lock"
}

# The ledger write runs after the presentation releases the work lock, so a
# slow ledger never refuses backlog reads: on 10 Dec holds of 12 s at the
# median made 87% of the watcher's reads answer busy.
test_presentation_ledger_write_leaves_the_work_lock_free() {
  local out cmd copy
  make_case lock-free on
  mkdir -p "$HOME_DIR/data"
  cmd=$(worker_status_command working 'probe')
  [ -n "$cmd" ] || fail "no status command to scaffold the task"
  copy="$TMP_ROOT/lock-free/code"
  mkdir -p "$copy" || fail "could not make the code root copy"
  cp -R "$ROOT/bin" "$copy/bin" || fail "could not copy the code root"
  mv "$copy/bin/fm-fleet-ledger.sh" "$copy/bin/fm-fleet-ledger.real.sh"
  cat > "$copy/bin/fm-fleet-ledger.sh" <<'SH'
#!/usr/bin/env bash
python3 -c 'import fcntl, sys
f = open(sys.argv[1], "a")
try:
    fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
    print("free")
except BlockingIOError:
    print("held")' "$FM_HOME/data/.work.lock" >> "$FM_HOME/ledger-lock-probe"
exec bash "$(dirname "$0")/fm-fleet-ledger.real.sh" "$@"
SH
  printf '%s\n' '{"phase":"implementation","progress":{"steps":[{"label":"Fix","state":"active"}]}}' \
    > "$HOME_DIR/progress-input.json"
  out=$(in_home "$copy/bin/fm-tasks-axi.sh" presentation "$TASK" --presentation-file "$HOME_DIR/progress-input.json" 2>&1) \
    || fail "the presentation failed: $out"
  wait_for_ledger_drainer || fail "the presentation did not finish draining"
  assert_equals free "$(cat "$HOME_DIR/ledger-lock-probe" 2>/dev/null)" "the ledger write held the work lock"
  assert_equals '"task.presentation"' "$(ledger_rows 'select(.event == "task.presentation") | .event')" \
    "the presentation reached the ledger"
  pass "a presentation releases the work lock before its ledger write, which still lands"
}

test_flag_off_writes_nothing() {
  local leftovers
  make_case off-lifecycle off
  run_lifecycle
  leftovers=$(cd "$HOME_DIR/state" && find . -name '*fleet-ledger*')
  assert_equals "" "$leftovers" "ledger files with the flag absent"
  pass "flag off: the whole lifecycle leaves no ledger file, offset, or lock"
}

test_backlog_ledger_writes_follow_commit_order() {
  python3 - "$ROOT" "$TMP_ROOT/ordered-mutations" <<'PYTEST' || fail "backlog ledger ordering and lock release"
import contextlib
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

root, home = map(Path, sys.argv[1:])
for folder in ('config', 'data', 'state'):
    (home / folder).mkdir(parents=True)
(home / 'config/fleet-ledger').touch()
(home / '.tasks.toml').write_text('backend="markdown"\n[markdown]\npath="data/backlog.md"\n')
backlog = home / 'data/backlog.md'
backlog.write_text('## In flight\n\n## Queued\n\n## Done\n')
bin_dir = home / 'bin'
shutil.copytree(root / 'bin', bin_dir)
writer = bin_dir / 'fm-fleet-ledger.sh'
writer.rename(bin_dir / 'fm-fleet-ledger.real.sh')
writer.write_text("""#!/usr/bin/env bash
if [ -f "$FM_HOME/stall" ] && mkdir "$FM_HOME/writer-entered" 2>/dev/null; then
  for ((i=0; i<1800; i++)); do
    [ ! -f "$FM_HOME/stall" ] && break
    sleep 0.1
  done
  [ ! -f "$FM_HOME/stall" ] || exit 1
fi
exec bash "$(dirname "$0")/fm-fleet-ledger.real.sh" "$@"
""")
env = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_'))}
env.update(FM_HOME=str(home), FM_LIVE='0', FM_DIAGNOSTICS='0')
cli = ['bash', str(bin_dir / 'fm-tasks-axi.sh')]

def run(command, *args, **kwargs):
    return subprocess.run(command + list(args), cwd=home, env=env,
                          text=True, capture_output=True, check=True, timeout=60, **kwargs)

def wait_until(condition, description):
    for _ in range(900):
        if condition():
            return
        time.sleep(0.1)
    raise AssertionError(description)

@contextlib.contextmanager
def stalled():
    (home / 'stall').touch()
    processes = []

    def start(*args):
        process = subprocess.Popen(cli + list(args), cwd=home, env=env, text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        processes.append(process)
        return process

    try:
        yield start
    finally:
        (home / 'stall').unlink()
        errors = []
        for process in processes:
            try:
                out, error = process.communicate(timeout=120)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                errors.append((process.args, 'did not exit after release'))
            else:
                if process.returncode:
                    errors.append((process.args, out, error))
        entered = home / 'writer-entered'
        if entered.is_dir():
            entered.rmdir()
        assert not errors, errors

def ledger_events(task):
    # A drainer may hand a backlog to a detached drainer; order is the
    # contract, so read once every committed batch has been published.
    wait_until(lambda: not [entry for entry in (home / 'data/.work-ledger').iterdir()
                            if entry.name.isdigit()], 'the work ledger queue never drained')
    rows = (home / 'state/fleet-ledger.jsonl').read_text().splitlines()
    return [row for line in rows if (row := json.loads(line)).get('task') == task]

def work_is_free():
    with (home / 'data/.work.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
    return True

with stalled() as start:
    first = start('add', 'one', 'First title', '--repo', 'alpha')
    wait_until((home / 'writer-entered').is_dir, 'creation never reached the ledger')
    assert work_is_free(), 'the ledger append holds the exclusive work lock'
    assert (home / 'data/one/creation.json').is_file()
    assert (home / 'data/one/presentation.json').is_file()
    start('update', 'one', '--title', 'Second title')
    wait_until(lambda: 'Second title' in backlog.read_text(), 'update did not commit behind creation')
    wait_until(work_is_free, 'update did not release its work lock')
    start('update', 'one', '--title', 'Third title')
    wait_until(lambda: 'Third title' in backlog.read_text(), 'second update did not commit behind creation')
    wait_until(lambda: first.poll() is not None, 'creation waited for the stalled writer')
events = ledger_events('one')
assert [row['event'] for row in events] == ['task.presentation', 'task.changed', 'task.changed', 'task.changed'], events
assert [row['value']['task']['title'] for row in events[1:]] == ['First title', 'Second title', 'Third title'], events

# This task and its ledger row already existed when the queue was introduced.
legacy = json.loads(run(['tasks-axi'], 'add', 'legacy', 'Existing title', '--repo', 'alpha', '--json').stdout)['task']
run(['bash', str(bin_dir / 'fm-fleet-ledger.real.sh')], 'entity', 'task.changed', 'legacy',
    input=json.dumps({'task': legacy}))
with stalled() as start:
    first = start('update', 'legacy', '--title', 'Fourth title')
    wait_until((home / 'writer-entered').is_dir, 'update never reached the ledger')
    assert work_is_free(), 'the ledger append holds the exclusive work lock'
    start('presentation', 'legacy', '--summary', 'Updated progress')
    wait_until(lambda: (home / 'data/legacy/presentation.json').is_file(), 'presentation did not commit')
    wait_until(work_is_free, 'presentation did not release its work lock')
    start('update', 'legacy', '--title', 'Fifth title')
    wait_until(lambda: 'Fifth title' in backlog.read_text(), 'update did not commit behind another update')
    wait_until(lambda: first.poll() is not None, 'update waited for the stalled writer')
events = ledger_events('legacy')
assert [row['event'] for row in events] == ['task.changed', 'task.changed', 'task.presentation', 'task.changed'], events
assert [row['value']['task']['title'] for row in (events[0], events[1], events[3])] == [
    'Existing title', 'Fourth title', 'Fifth title']
assert events[2]['value']['presentation']['summary'] == 'Updated progress'

criteria = home / 'criteria.json'
criteria.write_text(json.dumps([dict(id='part-one', title='First part', kind='ship', owner='Firstmate'),
                               dict(id='part-two', title='Second part', kind='ship', owner='Firstmate')]))
with stalled() as start:
    start('accept', 'parent', 'Accepted task', '--closure-file', str(criteria), '--repo', 'alpha')
    wait_until((home / 'writer-entered').is_dir, 'accept never reached the ledger')
    assert work_is_free(), 'the ledger append holds the exclusive work lock'
    for task in ('parent', 'part-one', 'part-two'):
        assert (home / 'data' / task / 'creation.json').is_file(), task
for task in ('parent', 'part-one', 'part-two'):
    assert [row['event'] for row in ledger_events(task)] == ['task.presentation', 'task.changed'], task

# Even as the first publisher, a close must return its canonical receipt and
# result while its ledger writer is stalled. Keep the receipt through replay.
run(cli, 'add', 'closing', 'Existing delivery', '--repo', 'alpha')
ledger_events('closing')
with stalled() as start:
    close = start('done', 'closing', '--note', 'local main')
    wait_until((home / 'writer-entered').is_dir, 'close never reached the ledger')
    wait_until(lambda: close.poll() is not None, 'close waited for the stalled writer')
    receipt_path = home / 'data/closing/completion.json'
    receipt = json.loads(receipt_path.read_text())
    assert receipt['artifact'] == 'local main' and receipt['valid'] is True, receipt
    result = json.loads((home / 'data/closing/presentation.json').read_text())
    assert result['presentation']['outcome']['role'] == 'step', result
events = ledger_events('closing')
assert [row['event'] for row in events][-3:] == ['task.changed', 'task.completion', 'task.presentation'], events
assert json.loads(receipt_path.read_text()) == receipt
PYTEST
  pass "creation and updates release the work lock before publishing and preserve commit order"
}

# Entity regressions run after the real Linux hook/notify -> ledger -> Deck flow.
test_resulting_entities() {
  local home="$TMP_ROOT/entities"
  mkdir -p "$home/data" "$home/state" "$home/config"
  : > "$home/config/fleet-ledger"
  FM_HOME="$home" python3 - "$ROOT" "$home" <<'PYTEST' || fail "canonical entity publication or replay"
import json, os, pathlib, subprocess, sys, time
root, home = map(pathlib.Path, sys.argv[1:])
env = {k:v for k,v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_'))}
env.update(FM_HOME=str(home), FM_LIVE='0')
def run(script, *args, body=None, success=True):
    r = subprocess.run(['bash',str(root/'bin'/script),*map(str,args)],cwd=home,env=env,
                       input=json.dumps(body) if body else None,text=True,capture_output=True,timeout=120)
    assert (r.returncode == 0) == success, (args,r.stdout,r.stderr)
    return r.stdout
state=home/'state'
gen=run('fm-busy-event.sh','arm',state,'worker').strip()
run('fm-busy-event.sh','apply',state,'worker','idle','--gen',gen,'--source','claude-hook','--event','stop')
def rows():
    for _ in range(600):
        if not any(entry.name.isdigit() for entry in (home/'data/.work-ledger').glob('*')):
            return [json.loads(line) for line in (state/'fleet-ledger.jsonl').read_text().splitlines()]
        time.sleep(0.1)
    raise AssertionError('work ledger queue never drained')
before=rows()
run('fm-busy-event.sh','apply',state,'worker','busy','--gen','old-gen','--source','claude-hook','--event','late',success=False)
assert rows()==before, 'stale incarnation published'
assert before[-1]['value']['seq']==2 and before[-1]['value']['state']=='idle'
run('fm-busy-event.sh','retire',state,'worker','--gen',gen)
assert rows()[-1]['event']=='agent.retired'
(home/'.tasks.toml').write_text('backend="markdown"\n[markdown]\npath="data/backlog.md"\n')
(home/'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
run('fm-tasks-axi.sh','add','one','First task','--repo','alpha')
seed=home/'seed.json'
seed.write_text(json.dumps(dict(schema='fm-work-alias-seed.v1', home=str(home), entries=[
    dict(key='task:one', alias='T-222', primary=True),
    dict(key='task:one', alias='T-223', primary=False)])))
run('fm-tasks-axi.sh','work','aliases-init','--map',seed,'--request-id','contract-alias-init-0001')
aliases=[r['value'] for r in rows() if r['event']=='work.aliases']
assert aliases and aliases[-1] == json.loads((home/'data/work-aliases.json').read_text())
assert len(aliases[-1]['reverse']) >= 2, 'historical alias reservation disappeared'
run('fm-tasks-axi.sh','update','one','--priority','1')
assert rows()[-1]['event']=='task.changed' and rows()[-1]['value']['task']['priority']==1
payload=home/'authored.json'
payload.write_text(json.dumps(dict(summary='Real result',outcome=dict(role='final',review='needed'))))
v=json.loads(run('fm-tasks-axi.sh','presentation','one','--presentation-file',payload))
run('fm-tasks-axi.sh','work','outcome.review',body=dict(target='task:one',occurrence=v['outcome_occurrence'],review='done',expected_review='needed'))
assert rows()[-1]['event']=='task.review' and rows()[-1]['value']['presentation']['outcome']['review']=='done'
# An asynchronous append failure preserves the canonical value and its journal.
ledger=state/'fleet-ledger.jsonl'; ledger.rename(state/'saved.jsonl'); ledger.mkdir()
run('fm-tasks-axi.sh','update','one','--priority','2','--json')
# Wait for the failing drain to release its election so replay really retries.
import fcntl
queue = home/'data/.work-ledger'
for _ in range(600):
    with (queue/'.drainer.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            assert list(queue.glob('.committed-*')), 'failed append lost its journal'
            break
    time.sleep(0.1)
else:
    raise AssertionError('failed drain did not release its slot')
ledger.rmdir(); (state/'saved.jsonl').rename(ledger)
# Explicit replay reads this task's canonical value without repeating the mutation.
r=subprocess.run(['python3',str(root/'bin/fm_delivery.py'),'ledger-task','--task','one'],cwd=home,env=env,capture_output=True,text=True)
assert r.returncode==0, r.stderr
changes = [row['value']['task'].get('priority') for row in rows()
           if row['event'] == 'task.changed' and row['task'] == 'one']
assert changes[-3:] == [1, 2, 2], changes
assert 'priority: 2' in run('fm-tasks-axi.sh','show','one','--full')
run('fm-captain-hold.sh','hold','answer-one','--title','Question','--repo','alpha','--reason','Test original words','--action','fixture','--category','product-design','--challenge','fixture',
    '--question','Proceed?','--option','yes=Proceed','--option','no=Wait','--recommended','yes')
call=json.loads((home/'data/answer-one/captain-call.json').read_text())
answer_file=home/'answer.txt'; answer_file.write_text('Adelante.')
run('fm-captain-hold.sh','answer','answer-one','--decision-file',answer_file,'--expected-identity',call['hold_set']+'#0')
answer=rows()[-1]['value']['answer']
assert answer['text']=='Adelante.' and answer['application']['state']=='pending'
run('fm-inbox.sh','reply',answer['application']['note_id'],'Applied in the fixture')
answer=rows()[-1]['value']['answer']
assert rows()[-1]['event']=='call.application'
assert answer['text']=='Adelante.' and answer['application']['state']=='responded'
assert answer['application']['reply']['body'].strip()=='Applied in the fixture'

PYTEST
  pass "accepted incarnation, task values, review and append failure preserve canonical ownership"
}

test_primary_final_scope() {
  local home="$TMP_ROOT/final-primary" fake="$TMP_ROOT/final-bin"
  mkdir -p "$home/state" "$home/config" "$fake"
  git init -q "$home"
  : > "$home/AGENTS.md"
  : > "$home/config/fleet-ledger"
  ln -s "$ROOT/bin" "$home/bin"
  ln -s /bin/bash "$fake/claude"
  python3 - "$home/payload.json" <<'PYFINAL'
import json,sys
json.dump(dict(hook_event_name='Stop',session_id='session',prompt_id='turn',
               last_assistant_message='¿Pregunta omitida?\n'+'x'*5000),open(sys.argv[1],'w'))
PYFINAL
  # shellcheck disable=SC2016 # The fake harness expands its own session variables.
  FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FINAL_WRITER="$ROOT/bin/fm-primary-final.sh" \
    "$fake/claude" -c 'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; bash "$FINAL_WRITER" claude < "$FM_HOME/payload.json"'
  jq -e '.event == "primary.final" and (.value.text | length) > 5000 and .value.turn == "turn"' \
    "$home/state/fleet-ledger.jsonl" >/dev/null || fail 'final text was lost or truncated'
  [ ! -e "$home/data" ] || fail 'capturing a final invented a call'
  : > "$home/state/fleet-ledger.jsonl"
  printf '99999999\n' > "$home/state/.lock"
  FM_ROOT_OVERRIDE="$home" FM_HOME="$home" bash "$ROOT/bin/fm-primary-final.sh" claude < "$home/payload.json"
  [ ! -s "$home/state/fleet-ledger.jsonl" ] || fail 'nonowner captured a primary final'
  pass "complete primary final is captured only by the session owner and creates no call"
}

test_complete_entity_contract() {
  local home="$TMP_ROOT/complete-entity" event
  mkdir -p "$home/config" "$home/state"
  : > "$home/config/fleet-ledger"
  for event in call.opened call.resolved call.application task.presentation task.changed task.completion task.review task.usage work.structure work.control work.aliases task.dispatch_wait agent.activity agent.retired agent.liveness primary.final; do
    printf '%s\n' '{"forward":{"old":"a","new":"b"},"nested":{"text":"complete value","null":null},"items":[1,2,3]}' |
      FM_HOME="$home" bash "$ROOT/bin/fm-fleet-ledger.sh" entity "$event" example || fail "entity $event failed"
  done
  python3 - "$home/state/fleet-ledger.jsonl" "$home" <<'PYCONTRACT' || fail 'entity value changed or was shortened'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
expected = {"forward": {"old": "a", "new": "b"}, "nested": {"text": "complete value", "null": None}, "items": [1, 2, 3]}
assert len(rows) == 16
for row in rows:
    assert row['v'] == 1 and row['home'] == sys.argv[2] and row['task'] == 'example'
    assert isinstance(row['ts'], int) and row['value'] == expected, row
PYCONTRACT
  pass 'every entity event preserves the complete supplied value'
}

test_large_ledger_values_do_not_use_argument_space() {
  local home="$TMP_ROOT/large-values"
  mkdir -p "$home/config" "$home/state"
  : > "$home/config/fleet-ledger"
  python3 - "$ROOT" "$home" <<'PYLARGE' || fail 'large ledger values must be transported without argv limits'
import json, os, pathlib, subprocess, sys
root, home = map(pathlib.Path, sys.argv[1:])
limit = os.sysconf('SC_ARG_MAX')
payload = {'aliases': {'entries': 'x' * (limit + 65536)}}
env = {k:v for k,v in os.environ.items() if not k.startswith('FM_')}
env['FM_HOME'] = str(home)
result = subprocess.run(['bash', str(root/'bin/fm-fleet-ledger.sh'), 'entity', 'work.aliases', 'large-task'],
                        input=json.dumps(payload), text=True, capture_output=True, env=env, timeout=60)
assert result.returncode == 0, (result.returncode, result.stdout, result.stderr[-500:])
row = json.loads((home/'state/fleet-ledger.jsonl').read_text().splitlines()[-1])
assert row['event'] == 'work.aliases' and row['value'] == payload

# Configuration publishes several complete files through the same append helper.
(home/'config/lane-capacity').write_text('y' * (limit + 65536))
result = subprocess.run(['bash', str(root/'bin/fm-fleet-ledger.sh'), 'configuration'],
                        text=True, capture_output=True, env=env, timeout=60)
assert result.returncode == 0, (result.returncode, result.stdout, result.stderr[-500:])
row = json.loads((home/'state/fleet-ledger.jsonl').read_text().splitlines()[-1])
assert row['event'] == 'home.configuration' and len(row['value']['lane_capacity']) == limit + 65536
PYLARGE
  pass 'entity and configuration values larger than ARG_MAX are preserved through stdin'
}

# The ledger's growth comes from history no reader uses: bootstrap reads only
# the latest record per home, task and event, and for a cleaned-up task only
# its dispatch and what followed its cleanup.
test_hourly_compaction_keeps_what_bootstrap_reads() {
  local home="$TMP_ROOT/compaction" ledger before after got want
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/fleet-ledger"
  ledger="$home/state/fleet-ledger.jsonl"
  r() { printf '{"v":1,"ts":%s,"event":"%s","task":"%s","home":"%s"%s}\n' "$1" "$2" "$3" "$home" "${4:-}"; }
  {
    r 1 task.dispatched gone ',"kind":"ship"'
    r 2 task.presentation gone ',"value":{"n":1}'
    r 3 task.presentation open ',"value":{"n":1}'
    r 4 agent.liveness gone ',"value":{"state":"alive"}'
    r 5 task.cleaned_up gone
    r 6 task.changed gone ',"value":{"n":2}'
    r 7 task.presentation open ',"value":{"n":2}'
    printf 'not json\n'
  } > "$ledger"
  chmod 600 "$ledger"
  before=$(stat -c %i "$ledger" 2>/dev/null || stat -f %i "$ledger")
  # No compaction mark yet: an installation that updates compacts on its next write.
  printf '{"n":3}' | FM_HOME="$home" bash "$ROOT/bin/fm-fleet-ledger.sh" entity task.usage open \
    || fail "entity write failed"
  got=$(jq -rc '[.ts, .event, .task] | @tsv' "$ledger" | tr '\t' ' ')
  want=$(printf '%s\n' '1 task.dispatched gone' '5 task.cleaned_up gone' '6 task.changed gone' '7 task.presentation open')
  # The triggering write itself is the newest record.
  assert_equals "$want" "$(printf '%s\n' "$got" | sed '$d')" "compacted records in their original order"
  assert_contains "$(tail -n 1 "$ledger")" '"event":"task.usage"' "the write that compacted is kept"
  after=$(stat -c %i "$ledger" 2>/dev/null || stat -f %i "$ledger")
  [ "$before" != "$after" ] || fail "compaction must replace the file so followers rebuild from a fresh base"
  assert_equals "600" "$(stat -c %a "$ledger" 2>/dev/null || stat -f %Lp "$ledger")" "ledger mode kept"
  [ -e "$home/state/.fleet-ledger.compacted" ] || fail "no compaction mark"
  # Within the hour a write only appends.
  r 8 task.presentation open ',"value":{"n":4}' >> "$ledger"
  printf '{"n":5}' | FM_HOME="$home" bash "$ROOT/bin/fm-fleet-ledger.sh" entity task.usage open || fail "second write failed"
  assert_equals "7" "$(wc -l < "$ledger" | tr -d ' ')" "no compaction within the hour"
  # An hour later the next write compacts again.
  touch -t 202001010000 "$home/state/.fleet-ledger.compacted"
  printf '{"n":6}' | FM_HOME="$home" bash "$ROOT/bin/fm-fleet-ledger.sh" entity task.usage open || fail "third write failed"
  assert_equals "5" "$(wc -l < "$ledger" | tr -d ' ')" "compacted again after an hour"
  pass "hourly compaction keeps the latest record per task and event and a retired task's dispatch and cleanup"
}

test_compaction_removes_observations_only_after_verified_cleanup() (
  local home="$TMP_ROOT/closed-observations" ledger
  local -a writer=(env FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config"
    bash "$ROOT/bin/fm-fleet-ledger.sh")
  mkdir -p "$home/state" "$home/config"
  : > "$home/config/fleet-ledger"
  ledger="$home/state/fleet-ledger.jsonl"
  cat > "$ledger" <<EOF
{"v":1,"ts":1,"event":"task.dispatched","task":"legacy","kind":"ship","project":"área","harness":"codex","model":null,"observation":{"tasks":[]}}
{"v":1,"ts":2,"event":"task.cleaned_up","task":"legacy","home":"$home"}
{"v":1,"ts":3,"event":"task.dispatched","task":"legacy-pair","kind":"scout","observation":{"tasks":[]}}
{"v":1,"ts":4,"event":"task.cleaned_up","task":"legacy-pair"}
{"v":1,"ts":5,"event":"task.dispatched","task":"unverified","home":"$home","observation":{"tasks":[]}}
{"v":1,"ts":6,"event":"task.merged","task":"unverified","home":"$home","via":"local"}
{"v":1,"ts":7,"event":"task.cleaned_up","task":"unverified","home":"$home/other"}
{"v":1,"event":"task.cleaned_up","task":"unverified","home":"$home"}
{"v":1,"ts":8,"event":"task.dispatched","task":"same-task","home":"$home","observation":{"tasks":[]}}
{"v":1,"ts":9,"event":"task.cleaned_up","task":"same-task","home":"$home"}
{"v":1,"ts":9,"event":"task.dispatched","task":"same-task","home":"$home","observation":{"tasks":[]}}
{"v":1,"ts":10,"event":"task.status","task":"same-task","home":"$home","state":"working","observation":{"tasks":[]}}
EOF
  printf '%s\n' '{"main_inventory":{"valid":true},"tasks":[]}' > "$home/state/.fleet-work-observation.json"
  FM_FLEET_OBSERVATION_REUSE_SECS=3600 "${writer[@]}" dispatched future ship project codex model \
    || fail "future dispatch failed"
  jq -es '
    def dispatch($id): .[] | select(.event == "task.dispatched" and .task == $id);
    (dispatch("legacy") == {"v":1,"ts":1,"event":"task.dispatched","task":"legacy","kind":"ship","project":"área","harness":"codex","model":null}) and
    (dispatch("legacy-pair") | has("observation") | not) and
    (dispatch("unverified") | has("observation")) and
    (dispatch("same-task") | .ts == 9 and has("observation")) and
    (dispatch("future") | .observation.main_inventory.valid == true) and
    any(.[]; .event == "task.status" and has("observation"))
  ' "$ledger" >/dev/null || fail "compaction must strip only verified historical dispatch observations"
  # A future record remains live until cleanup and the next ordinary compaction.
  "${writer[@]}" cleaned_up future || fail "future cleanup failed"
  jq -es 'any(.[]; .task == "future" and .event == "task.dispatched" and has("observation"))' \
    "$ledger" >/dev/null || fail "observation changed within the hour"
  touch -t 202001010000 "$home/state/.fleet-ledger.compacted"
  "${writer[@]}" configuration || fail "second compaction failed"
  jq -es '
    any(.[]; .task == "future" and .event == "task.dispatched" and .kind == "ship" and .project == "project"
        and .harness == "codex" and .model == "model" and (has("observation") | not)) and
    any(.[]; .task == "future" and .event == "task.cleaned_up")
  ' "$ledger" >/dev/null || fail "future dispatch or cleanup lost after compaction"
  jq -c 'select(.event != "home.configuration")' "$ledger" > "$home/expected"
  touch -t 202001010000 "$home/state/.fleet-ledger.compacted"
  "${writer[@]}" configuration || fail "repeated compaction failed"
  jq -c 'select(.event != "home.configuration")' "$ledger" > "$home/actual"
  cmp -s "$home/expected" "$home/actual" || fail "repeated compaction changed retained events"
  pass "compaction removes closed dispatch observations and preserves live and unverified records"
)

test_remote_reply_ingest_does_not_sample_work_observation() (
  local case_root local_home remote_home state empty_hash size
  case_root="$TMP_ROOT/mirrored-reply"
  local_home="$case_root/parent"
  remote_home="$case_root/remote"
  state="$local_home/state"
  mkdir -p "$case_root/bin" "$local_home/config" "$local_home/state" "$remote_home/state"
  python3 - "$ROOT/bin" "$case_root/bin" <<'PY' || fail "the isolated ledger fixture could not be prepared"
from pathlib import Path
import sys

source, fixture = map(Path, sys.argv[1:])
for path in source.iterdir():
    if path.name != 'fm-fleet-snapshot.sh':
        (fixture / path.name).symlink_to(path)
PY
  cat > "$case_root/bin/fm-fleet-snapshot.sh" <<'SH'
[ ! -e "$FM_HOME/slow-snapshot" ] || sleep 4
printf '%s\n' "$1" >> "$FM_HOME/snapshot-calls"
printf '%s\n' '{"main_inventory":{"valid":true},"tasks":[]}'
SH
  : > "$local_home/config/fleet-ledger"
  printf 'needs-decision [key=fixture]: new remote decision\n' > "$remote_home/state/parent-replies.status"
  empty_hash=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
  FM_HOME="$remote_home" bash "$ROOT/bin/fm-remote-delta-read.sh" state/parent-replies.status 0 "$empty_hash" 10 \
    > "$case_root/delta" || fail "the remote delta was not captured"

  FM_HOME="$local_home" FM_ROOT_OVERRIDE="$case_root" FM_STATE_OVERRIDE="$state" \
    FM_CONFIG_OVERRIDE="$local_home/config" FM_DATA_OVERRIDE="$local_home/data" \
    bash "$case_root/bin/fm-procevent-remote-reply.sh" ingest mate "$case_root/delta" \
    || fail "the remote reply was not imported"
  assert_absent "$local_home/snapshot-calls" "mirrored admission must not wait for a fleet observation"
  cmp -s "$remote_home/state/parent-replies.status" "$state/mate.status" \
    || fail "the remote decision was not mirrored byte for byte"
  size=$(LC_ALL=C wc -c < "$state/mate.status" | tr -d ' ')
  assert_grep "offset=$size" "$state/remote-replies/mate.cursor" "mirror cursor did not advance"
  jq -e 'select(.event == "task.status" and .task == "mate" and .state == "needs-decision" and .key == "fixture") | has("observation") | not' \
    "$state/fleet-ledger.jsonl" >/dev/null || fail "the mirrored ledger row was not retained"

  python3 - "$case_root" "$ROOT/bin" <<'PY' || fail "the mirrored declaration lost its deadline in the Deck"
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

lab, code = map(Path, sys.argv[1:])
sys.path.insert(0, str(code))
from fm_work import Owner
from fm_work_projection import Projection, bootstrap, position

parent, remote = lab / 'parent', lab / 'remote'
env = dict(os.environ, FM_HOME=str(parent), FM_ROOT_OVERRIDE=str(lab), FM_LIVE='0',
           FM_STATE_OVERRIDE=str(parent / 'state'), FM_CONFIG_OVERRIDE=str(parent / 'config'),
           FM_DATA_OVERRIDE=str(parent / 'data'))
os.environ.update(env)
(parent / 'data').mkdir(exist_ok=True)
(parent / 'data/backlog.md').write_text('## In flight\n\n- [ ] mate - Remote mate\n')
owner = Owner()
owner.ledger_start, owner.ledger_prefix = position(parent)
owner.load()
projection = Projection(bootstrap(owner, observation={'main_inventory': None, 'tasks': []}))
source = remote / 'state/parent-replies.status'
ledger = parent / 'state/fleet-ledger.jsonl'
for content, expected in (
    ('paused [key=wait]: waiting until 2040-01-01T04:45Z\n', '2040-01-01T04:45:00Z'),
    ('resolved [key=unrelated]: answered\n', '2040-01-01T04:45:00Z'),
    ('paused [key=wait]: waiting until 2040-01-01T05:00Z\n  Additional details\n', '2040-01-01T05:00:00Z'),
    ('resolved [key=wait]: complete\n', None),
):
    before = source.read_bytes()
    with source.open('a', encoding='utf-8') as stream:
        stream.write(content)
    delta = lab / 'delta'
    with delta.open('wb') as output:
        subprocess.run(['bash', str(code / 'fm-remote-delta-read.sh'), 'state/parent-replies.status',
                        str(len(before)), hashlib.sha256(before).hexdigest(), '10'],
                       env=dict(env, FM_HOME=str(remote), FM_STATE_OVERRIDE=str(remote / 'state')),
                       stdout=output, check=True)
    offset = ledger.stat().st_size
    subprocess.run(['bash', str(lab / 'bin/fm-procevent-remote-reply.sh'), 'ingest', 'mate', str(delta)],
                   env=env, check=True)
    for record in ledger.read_bytes()[offset:].splitlines():
        projection.apply(json.loads(record))
    actual = next(row['wait_until'] for row in projection.value['tasks'] if row['key'] == 'task:mate')
    assert actual == expected, (content, actual, expected)
PY
  assert_absent "$local_home/snapshot-calls" "mirrored waits must not sample the fleet"

  printf 'working: local progress\n' > "$state/local.status"
  FM_HOME="$local_home" bash "$case_root/bin/fm-fleet-ledger.sh" appended "$local_home/config" "$state/local.status" \
    || fail "local status publication failed"
  jq -e 'select(.event == "task.status" and .task == "local") | .observation.main_inventory.valid == true' \
    "$state/fleet-ledger.jsonl" >/dev/null || fail "a local append lost its observation"
  assert_equals 1 "$(wc -l < "$local_home/snapshot-calls" | tr -d ' ')" "the first local append samples the fleet once"
  printf 'working: other progress\n' > "$state/other.status"
  FM_HOME="$local_home" bash "$case_root/bin/fm-fleet-ledger.sh" appended "$local_home/config" "$state/other.status" \
    || fail "a second local status publication failed"
  jq -e 'select(.event == "task.status" and .task == "other") | .observation.main_inventory.valid == true' \
    "$state/fleet-ledger.jsonl" >/dev/null || fail "an append that reused the observation lost it"
  assert_equals 1 "$(wc -l < "$local_home/snapshot-calls" | tr -d ' ')" "an append within a minute reuses the last observation"
  printf 'working: fresh progress\n' >> "$state/other.status"
  FM_HOME="$local_home" FM_FLEET_OBSERVATION_REUSE_SECS=0 bash "$case_root/bin/fm-fleet-ledger.sh" appended "$local_home/config" "$state/other.status" \
    || fail "an unreused local status publication failed"
  assert_equals 2 "$(wc -l < "$local_home/snapshot-calls" | tr -d ' ')" "a zero reuse window samples the fleet again"
  # An older observation is recorded at once and refreshed beside the append.
  python3 -c 'import os, sys, time; t = time.time() - 900; os.utime(sys.argv[1], (t, t))' "$state/.fleet-work-observation.json"
  touch "$local_home/slow-snapshot"
  printf 'working: later progress\n' >> "$state/other.status"
  started=$SECONDS
  FM_HOME="$local_home" bash "$case_root/bin/fm-fleet-ledger.sh" appended "$local_home/config" "$state/other.status" \
    || fail "a stale-observation status publication failed"
  [ "$((SECONDS - started))" -lt 3 ] || fail "an append waited for the fleet observation refresh"
  [ "$(jq -sc '[.[] | select(.event == "task.status" and .task == "other")][-1].observation.main_inventory.valid' "$state/fleet-ledger.jsonl")" = true ] \
    || fail "an append with an older observation recorded none"
  for ((i=0; i<100; i++)); do
    [ "$(wc -l < "$local_home/snapshot-calls" | tr -d ' ')" -lt 3 ] || break
    sleep 0.1
  done
  assert_equals 3 "$(wc -l < "$local_home/snapshot-calls" | tr -d ' ')" "an older observation is refreshed beside the append"
  for ((i=0; i<50; i++)); do [ -d "$state/.fleet-work-observation.lock" ] || break; sleep 0.1; done
  assert_absent "$state/.fleet-work-observation.lock" "the background refresh released its lock"
  pass "a mirrored decision advances the ledger and cursor without sampling local work"
)

test_slow_entity_input() {
  # Leave one producer reading stdin while capture publishes a worker's edges.
  python3 - "$ROOT" <<'PY' || fail "slow entity input blocked worker liveness capture"
import json, os, pathlib, subprocess, sys, tempfile, time
root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix='fm-ledger-input-') as directory:
    home = pathlib.Path(directory)
    for part in ('state', 'config'): (home / part).mkdir()
    (home / 'config/fleet-ledger').touch()
    (home / 'state/.fleet-ledger.compacted').touch()
    scope = str(home / 'state/worker') + ':generation'
    (home / 'state/worker.meta').write_text('process_scope=' + scope + '\n')
    env = {k: v for k, v in os.environ.items() if not k.startswith('FM_')}
    env.update(FM_HOME=str(home), DBUS_SESSION_BUS_ADDRESS='disabled:')
    slow = subprocess.Popen(['bash', str(root / 'bin/fm-fleet-ledger.sh'), 'entity', 'task.presentation', 'slow'],
                            stdin=subprocess.PIPE, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    worker = None
    try:
        # More than a pipe buffer proves the writer is reading before we race it.
        slow.stdin.write(b'{"partial":"' + b'x' * 131072); slow.stdin.flush()
        worker = subprocess.Popen([sys.executable, str(root / 'bin/fm-worker-processes.py'), 'run', scope,
                                   'exit 0', str(home), str(home / 'config')], env=dict(env, FM_WORKER_PROCESS_SCOPE=scope),
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 9
        assert worker.wait(timeout=9) == 0
        ledger = home / 'state/fleet-ledger.jsonl'
        assert not ledger.exists(), 'worker published before ledger capture'
        remaining = deadline - time.monotonic()
        assert remaining > 0, 'worker did not stage liveness within the publication budget'
        subprocess.run(['bash', str(root / 'bin/fm-fleet-ledger.sh'), 'capture', '--poll'],
                       env=env, check=True, timeout=remaining)
        assert slow.poll() is None, 'producer unexpectedly finished'
        rows = [json.loads(line) for line in ledger.read_text().splitlines()]
        assert [r['value']['state'] for r in rows if r['event'] == 'agent.liveness'] == ['alive', 'dead'], rows
        slow.stdin.write(b'"}'); slow.stdin.close()
        assert slow.wait(timeout=30) == 0
        rows = [json.loads(line) for line in ledger.read_text().splitlines()]
        assert any(r['event'] == 'task.presentation' and r['value'] == {'partial': 'x' * 131072} for r in rows)
        assert [r['value']['state'] for r in rows if r['event'] == 'agent.liveness'] == ['alive', 'dead'], rows
    finally:
        if worker is not None and worker.poll() is None: worker.kill(); worker.wait()
        if slow.poll() is None: slow.kill(); slow.wait()
PY
  pass "incomplete entity input does not block worker liveness capture"
}

# Hooks, busy-state writers and worker status commands publish entity and
# appended records; a long ledger hold must not stall them.
test_contended_entity_and_status_are_spooled() {
  local out lock spool started elapsed capture_file obs_line holder
  make_case spooled on
  lock="$HOME_DIR/state/.fleet-ledger.lock"
  spool="$HOME_DIR/state/.fleet-ledger-spool"
  bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9; : > "$3"
    while [ ! -e "$4" ]; do sleep 0.1; done; fm_lock_release "$2"' \
    _ "$ROOT" "$lock" "$HOME_DIR/held" "$HOME_DIR/release" &
  # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
  holder=$!
  until [ -e "$HOME_DIR/held" ]; do
    kill -0 "$holder" 2>/dev/null || fail "the ledger lock holder did not start"
    sleep 0.05
  done
  started=$SECONDS
  out=$(printf '{"state":"idle"}\n' | in_home timeout 60 "$ROOT/bin/fm-fleet-ledger.sh" entity agent.activity "$TASK" 2>&1) \
    || fail "a contended entity write failed: $out"
  printf 'working [at=1790000000]: spooled while the ledger was held\n' >> "$HOME_DIR/state/$TASK.status"
  out=$(in_home timeout 60 "$ROOT/bin/fm-fleet-ledger.sh" appended "$HOME_DIR/config" "$HOME_DIR/state/$TASK.status" 2>&1) \
    || fail "a contended status capture failed: $out"
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 30 ] || fail "contended ledger writers waited ${elapsed}s for the lock"
  [ -e "$lock" ] || fail "the ledger lock was released before the writers returned"
  assert_equals 1 "$(find "$spool" -name '*.entity' | wc -l | tr -d ' ')" "spooled entity records"
  assert_equals 1 "$(find "$spool" -name '*.capture' | wc -l | tr -d ' ')" "spooled status captures"
  assert_equals '' "$(cat "$HOME_DIR/state/fleet-ledger.jsonl" 2>/dev/null)" "ledger rows written while the lock was held"
  capture_file=$(find "$spool" -name '*.capture' | head -1)
  obs_line=$(sed -n 3p "$capture_file")
  : > "$HOME_DIR/release"
  wait "$holder" || fail "the ledger lock holder failed"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture --poll 2>&1) || fail "the draining capture failed: $out"
  assert_equals '["agent.activity","idle"]' \
    "$(jq -c 'select(.event == "agent.activity") | [.event, .value.state]' "$HOME_DIR/state/fleet-ledger.jsonl")" "drained entity"
  assert_equals '["task.status","working"," spooled while the ledger was held"]' \
    "$(ledger_rows 'select(.event == "task.status") | [.event, .state, .text]')" "drained status capture"
  if [ -n "$obs_line" ] && [ "$obs_line" != null ]; then
    assert_equals true "$(ledger_rows 'select(.event == "task.status") | has("observation")')" "drained status keeps its observation"
  fi
  assert_equals 0 "$(find "$spool" -type f | wc -l | tr -d ' ')" "spool files left after the drain"
  out=$(in_home "$ROOT/bin/fm-fleet-ledger.sh" capture 2>&1) || fail "backstop capture failed: $out"
  assert_equals 1 "$(ledger_rows 'select(.event == "task.status") | .event' | wc -l | tr -d ' ')" \
    "status records after the backstop capture"
  pass "a held ledger lock spools entity and status records without waiting, and the next writer drains them once"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi

test_backlog_ledger_writes_follow_commit_order
test_compaction_removes_observations_only_after_verified_cleanup

test_remote_reply_ingest_does_not_sample_work_observation

test_large_ledger_values_do_not_use_argument_space

test_hourly_compaction_keeps_what_bootstrap_reads
test_flag_on_records_the_task_lifecycle
test_flag_on_records_a_pr_merge_once
test_flag_on_records_a_pr_registration
test_worker_status_line_is_recorded_when_written
test_worker_status_line_is_recorded_under_a_state_override
test_worker_status_line_is_recorded_under_a_relative_config_override
test_worker_status_command_fails_when_the_append_fails
test_worker_status_line_lands_when_the_ledger_fails
test_worker_status_line_with_the_flag_absent
test_presentation_ledger_write_leaves_the_work_lock_free
test_flag_off_writes_nothing

test_resulting_entities

test_primary_final_scope

test_complete_entity_contract

test_slow_entity_input

test_contended_entity_and_status_are_spooled
