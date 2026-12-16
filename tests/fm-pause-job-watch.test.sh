#!/usr/bin/env bash
# The watcher resumes paused workers when their declared dependency clears.
set -u
# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# Used by make_case in watch-triage-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-pause-job-watch)
[ -z "${FM_TEST_WATCH_OVERRIDE:-}" ] || WATCH=$FM_TEST_WATCH_OVERRIDE
round() {
  local expected=${1:-} i
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · parked' \
    FM_WATCH_HANDLING_SUCCESSOR=1 FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" >> "$dir/watch.out" 2>&1 &
  local watcher=$!
  if [ -n "$expected" ]; then
    # A primary wake can end this watcher while its delivery is still in flight.
    # The durable inbox is the completion signal for the send. Remote
    # dependencies may wait for a slot before the attached request can run.
    for ((i=0; i<1200; i++)); do
      [ ! -f "$expected" ] || break
      sleep 0.1
    done
    [ -f "$expected" ] || { reap "$watcher"; cat "$dir/watch.out"; return 1; }
  else
    wait_poll_cycle "$state" "$watcher" 600 || { reap "$watcher"; return 1; }
  fi
  reap "$watcher"
}

report_status() {
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" "$@"
}

test_delegated_child_wait() {
  local dir state window FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_FAKE_TMUX_WINDOWS
  dir=$(make_case delegated-child)
  state="$dir/state"
  window=test:fm-parked
  mkdir -p "$dir/data/.delegations" "$dir/data/producer" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure delegated wait fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_FAKE_TMUX_WINDOWS=$'fm-parked\nfm-producer'
  printf 'building\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=scout\nharness=claude\nbackend=tmux\nspawn_gen=explicit-wait\nspawned_at=2000-01-01T00:00:00Z\n' \
    "$window" > "$state/parked.meta"
  printf 'window=test:fm-producer\nkind=scout\nharness=claude\nbackend=tmux\n' > "$state/producer.meta"
  printf 'parked\n' > "$dir/data/.delegations/producer"
  printf '# Accepted delegated result\n' > "$dir/data/producer/report.md"
  report_status parked paused '[wait-task=producer] wait for the delegated result' || fail 'could not declare an explicit child wait'
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-captain-hold.sh" followups producer --none >/dev/null ||
    fail 'could not record the scout result inventory'
  report_status producer 'done' 'accepted delegated result' || fail 'could not report the child result'
  prime_status_seen "$state" "$state/producer.status"
  printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
  round "$state/parked.inbox/001.msg" || fail 'the explicit child wait received no immediate result'
  assert_grep 'accepted delegated result' "$state/parked.inbox/001.msg" 'the child result was missing from the dependency notice'
  assert_grep "Report: $dir/data/producer/report.md" "$state/parked.inbox/001.msg" 'the child report was missing from the dependency notice'
  assert_contains "$(FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-primary-action.sh" outcomes parked)" \
    'Delegated task: producer' 'the primary lost the delegated evidence'
  mv "$state/parked.inbox/001.msg" "$state/parked.inbox/handled/"
  round || fail 'the watcher did not complete its next pass'
  assert_absent "$state/parked.inbox/002.msg" 'staged evidence or retry duplicated the awaited child result'
  pass 'a declared child wait delivers once through the dependency watcher and retains the primary evidence'
}

test_desktop_resumes() (
  local dir
  dir=$(make_case desktop-resumes)
  mkdir -p "$dir/config" "$dir/data"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
    FM_USAGE_PROFILE=occasional bash -s -- "$WATCH" <<'SH' || fail 'parked resume pacing or rotation failed'
set -eu
. "$1"
TRIAGE_LOG="$FM_HOME/trace"
printf 'half\n' > "$CONFIG/desktop-reserve"
for name in alpha bravo charlie; do
  : > "$STATE/$name.meta"
  printf 'window=test:fm-%s\n' "$name" > "$STATE/$name.parked"
done
watcher_scan_inputs() { :; }
watcher_scan_lookup() { scan_sig= scan_prior=; }
watcher_poll_progress() { :; }
watcher_scan_record() { :; }
task_lifecycle_busy() { return 1; }
status_declared_wait_line() { printf -v "$2" '%s' 'paused: fixture'; }
status_parked_wait_line() { printf -v "$2" '%s' 'paused: fixture'; }
paused_until_resume() {
  pause_operation_start "$2" '' pause_timed_delivery "order $2" ''
}
pause_timed_delivery() {
  [ "$2" = "order $1" ] && [ "$#" = 3 ] && [ -z "$3" ] || exit 2
  printf '%s\n' "$1" >> "$FM_HOME/delivered"
}
cycle() { task_waits_tick; wait; }
cycle
[ "$(cat "$FM_HOME/delivered")" = alpha ] || { echo 'multiple simultaneous controller starts' >&2; exit 11; }
fm_lock_try_acquire "$STATE/.watch-general-resume.lock"
cycle
fm_lock_release "$STATE/.watch-general-resume.lock"
[ "$(wc -l < "$FM_HOME/delivered")" -eq 1 ] || exit 12
cycle
cycle
cycle
[ "$(cat "$FM_HOME/delivered")" = $'alpha\nbravo\ncharlie\nalpha' ] || exit 13
: > "$FM_HOME/delivered"
rm "$CONFIG/desktop-reserve"
cycle
[ "$(sort "$FM_HOME/delivered")" = $'alpha\nbravo\ncharlie' ] || exit 14
# Consult the real governor against a private reported sample. The earlier
# refusal is a hint only. The retry cannot be skipped on another verdict.
printf 'half\n' > "$CONFIG/desktop-reserve"
printf 'machine: desktop CPU budget in use\n' > "$STATE/alpha.spawn-deferred.reason"
export FM_GOVERNOR_DIR="$FM_HOME/pool" FM_GOVERNOR_FIXTURE="$FM_HOME/hardware"
mkdir -p "$FM_GOVERNOR_DIR/units"
python3 -IB - "$SCRIPT_DIR" <<'PY'
import json, os, sys, time
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import fm_owned_wait as wait
pool = Path(os.environ['FM_GOVERNOR_DIR'])
sample = dict(available=6<<30, outside=3, swapin=0, runnable=20, pressure_level=1)
Path(os.environ['FM_GOVERNOR_FIXTURE']).write_text(json.dumps(dict(
    hardware=dict(cores=4,memory=8<<30,swap=0),sample=sample)))
(pool/'state.json').write_text(json.dumps(dict(level='critical',at=time.time(),sample=sample)))
(pool/'units/reserve-held.json').write_text(json.dumps(dict(id='reserve-held',kind='session',
    state='active',owner='held',expires=time.time()+120)))
state=Path(os.environ['FM_STATE_OVERRIDE'])
now=time.time()
for task,age,extra in [('new',930,''),('old',1500,''),('other',1190,'; another error'),('fresh',15,'')]:
    cause=f'deferred: machine: desktop CPU budget in use; task {task} stays parked and will be retried'
    (state/f'{task}.parked').write_text('spawn_gen=one\npark_phase=parked\n')
    wait.observe(state,'resume',task,'one:key',cause+extra,exit_status=75)
    path=state/'owned-waits'/'resume'/task
    row=wait.read(path)
    wait.write(path,dict(row,since=now-age,cause_since=now-age))
rows=wait.snapshot(state,wait.rows(state),now)
notices=wait.desktop_resume_notices(rows)
assert [i['id'] for i in notices]==['fresh','old','other'],notices
assert notices[1]['grouped_resumes']==1 and 'grouped_resumes' not in rows[2]
assert len(rows)==4 and wait.desktop_resume_notices(rows[:1])==rows[:1]
PY
spawn_desktop_still_full alpha || exit 15
spawn_desktop_still_full another && exit 16
rm "$FM_GOVERNOR_DIR/units/reserve-held.json"
if spawn_desktop_still_full alpha; then exit 17; fi
SH
  pass 'desktop timed resumes share the general resume lock and rotate past a deferred task'
)

test_dependency_transport() (
  local dir report
  dir=$(make_case dependency-transport)
  mkdir -p "$dir/data" "$dir/config"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_DIAGNOSTICS_HOME="$dir/diag" FM_DIAGNOSTICS=1 bash -s -- "$WATCH" <<'SH' || fail 'dependency transport failed'
set -eu
. "$1"
fm_run_timed() {
  [ "$2" = "$SCRIPT_DIR/fm-on.sh" ] && [ "$3" = fixture ] && [ "$4 $5" = 'fm-remote-file.sh get' ] || return 81
  case "$6" in
    state/private-name.status) [ "$7" = 1048576 ] || return 82 ;;
    data/private-name/report.md) [ "$7" = 262144 ] || return 83 ;;
    *) return 84 ;;
  esac
  printf '%s\n' "$1" >> "$FM_HOME/bounds"
  [ "$1" != 10 ] || return 124
  [ "$1" = 45 ] || return 85
  printf 'private-payload\n'
}
fm_diag_stage_begin outer poll
before=$FM_DIAG_STAGE_START
rc=0
fm_dependency_remote_file fixture state/private-name.status > "$FM_HOME/probe" || rc=$?
[ "$rc" = 124 ] && [ ! -s "$FM_HOME/probe" ] || exit 31
fm_dependency_remote_file fixture state/private-name.status status > "$FM_HOME/status" || exit 32
fetch_document fixture data/private-name/report.md location || exit 33
[ "$FM_DIAG_OPERATION" = outer ] && [ "$FM_DIAG_STAGE_NAME" = poll ] && [ "$FM_DIAG_STAGE_START" = "$before" ] || exit 34
[ "$(cat "$FM_HOME/status")" = private-payload ] && cmp -s "$FM_HOME/status" "$FM_HOME/$location" || exit 35
SH
  assert_equals $'10\n45\n45' "$(cat "$dir/bounds")" 'probe or result read bound changed'
  report="$dir/diag/firstmate/events.jsonl"
  jq -es '[.[] | select(.e == "operation.stage" and .operation == "dependency") | [.stage,.rc,(.ms >= 0)]]
    == [["probe",124,true],["status",0,true],["document",0,true]]' "$report" >/dev/null ||
    fail 'transport timing or timeout lost'
  if grep -Eq 'private-name|private-payload|fixture' "$report"; then fail 'transport telemetry exposed content'; fi
  pass 'bounded discovery and attached reads record time and status without leaking payloads'
)

case "${FM_TEST_ONLY:-}" in
  test_desktop_resumes) test_desktop_resumes; exit $? ;;
  test_dependency_transport) test_dependency_transport; exit $? ;;
  test_delegated_child_wait) test_delegated_child_wait; exit $? ;;
  '') test_desktop_resumes && test_dependency_transport && test_delegated_child_wait || exit $? ;;
  *) fail "unknown test: $FM_TEST_ONLY" ;;
esac

dir=$(make_case job); state="$dir/state"; window=test:fm-parked
mkdir -p "$dir/data" "$dir/config"
fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure backlog fixture'
printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
printf 'window=%s\nkind=scout\nharness=claude\nbackend=tmux\n' "$window" > "$state/parked.meta"
printf 'paused [at=%s]: [wait-job=build] wait for build until 2099-01-01T00:00Z\n' "$(date +%s)" > "$state/parked.status"
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
printf 'building' > "$dir/pane.txt"
mkdir -p "$state/parked.jobs"
sleep 900 & job=$!
trap 'kill "$job" 2>/dev/null || true; wait "$job" 2>/dev/null || true; fm_test_cleanup' EXIT
printf '{"state":"running","pid":%s}\n' "$job" > "$state/parked.jobs/build.json"
round || fail 'watcher failed during live job'
[ ! -f "$state/parked.inbox/001.msg" ] || fail 'live job resumed prematurely'
# A job can keep the turn busy indefinitely, so its result reaches the inbox during that turn.
"$ROOT/bin/fm-busy-event.sh" arm "$state" parked --state busy --source claude-hook --event prompt >/dev/null \
  || fail 'cannot arm busy fixture'
kill "$job"; wait "$job" 2>/dev/null || true
round "$state/parked.inbox/001.msg" || fail 'watcher failed after job exit during a turn'
[ -f "$state/parked.inbox/001.msg" ] || fail 'job completion did not reach the busy worker inbox'
"$ROOT/bin/fm-busy-event.sh" apply "$state" parked idle --current-gen --source claude-hook --event stop >/dev/null \
  || fail 'cannot end busy fixture turn'
round || fail 'watcher failed after job exit'
[ ! -f "$state/parked.inbox/002.msg" ] || fail 'ending the turn duplicated the job notice'
mv "$state/parked.inbox/001.msg" "$state/parked.inbox/handled/"
printf 'paused: waiting for an old background command\n' > "$state/parked.status"
set_mtime "$(( $(date +%s) - 120 ))" "$state/parked.status"
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
round "$state/parked.inbox/002.msg" || fail 'watcher failed during legacy migration'
[ -f "$state/parked.inbox/002.msg" ] || fail 'legacy pause was not rechecked'
mv "$state/parked.inbox/002.msg" "$state/parked.inbox/handled/"
round || fail 'watcher failed after legacy recheck'
[ ! -f "$state/parked.inbox/003.msg" ] || fail 'legacy recheck repeated for the same wait'
pass 'watcher resumes a dead job and rechecks a legacy pause once'

target=separate-front
project="$dir/project"
fm_git_init_commit "$project" || fail 'cannot initialize the dependency project'
git -C "$project" checkout -qb "fm/$target" || fail 'cannot create dependency branch'
printf 'dependency result\n' > "$project/result"
git -C "$project" add result || fail 'cannot stage the dependency result'
git -C "$project" commit -qm 'finish dependency' || fail 'cannot commit the dependency'
git -C "$project" checkout -q main || fail 'cannot return to the integration branch'
printf 'kind=ship\nmode=local-only\nproject=%s\nbranch=fm/%s\nbase_branch=main\n' \
  "$project" "$target" > "$state/$target.meta"
FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" "$target" 'done' 'ready for integration' ||
  fail 'cannot report dependency ready'
FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" parked paused \
  "[wait-task=$target] waiting for $target to land in main" || fail 'cannot declare the task wait'
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
round "$state/parked.inbox/003.msg" || fail 'watcher failed before integration'
assert_contains "$(cat "$state/parked.inbox/003.msg" 2>/dev/null)" 'ready for integration' 'a ready branch did not reach the waiter'
# The observer can deliver the branch report before it finishes retiring the
# previous legacy pause's marker. Check for release of this declaration.
notice=$(cat "$state/.pause-notice-parked" 2>/dev/null || true)
case "$notice" in
  *":$target") fail 'a ready branch released the wait before integration' ;;
esac
[ ! -f "$state/parked.inbox/004.msg" ] || fail 'a ready branch sent a resume before integration'
mv "$state/parked.inbox/003.msg" "$state/parked.inbox/handled/"
FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-merge-local.sh" "$target" ||
  fail 'cannot integrate the dependency'
round "$state/parked.inbox/004.msg" || fail 'watcher failed after integration'
[ -f "$state/parked.inbox/004.msg" ] || fail 'integrating the named task did not deliver a resume notice'
assert_contains "$(cat "$state/parked.inbox/004.msg")" 'Your declared pause condition has been reached.' \
  'the notice is not from the pause watcher'
mv "$state/parked.inbox/004.msg" "$state/parked.inbox/handled/"
round || fail 'watcher failed after task wait acknowledgement'
[ ! -f "$state/parked.inbox/005.msg" ] || fail 'the same task wait sent a duplicate resume notice'
pass 'watcher resumes a task wait once after actual local integration'

target=closed-front
"$ROOT/bin/fm-tasks-axi.sh" add "$target" 'A separate host task' --kind host >/dev/null ||
  fail 'cannot register the dependency for the close case'
"$ROOT/bin/fm-tasks-axi.sh" 'done' "$target" >/dev/null || fail 'cannot close the dependency'
"$ROOT/bin/fm-tasks-axi.sh" prune --keep 0 >/dev/null || fail 'cannot archive the closed dependency'
grep -Fq -- "- [x] $target " "$dir/data/done-archive.md" || fail 'closed dependency was not archived'
FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" parked paused \
  "[wait-task=$target] waiting for the other task" || fail 'cannot declare a wait after closure'
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
round "$state/parked.inbox/005.msg" || fail 'watcher failed for a task already closed'
[ -f "$state/parked.inbox/005.msg" ] || fail 'a task already closed did not release the wait'
assert_contains "$(cat "$state/parked.inbox/005.msg")" "wait-task=$target" 'the notice names another dependency'
pass 'watcher resumes a task wait declared after the other task closed and was archived'

# A pre-upgrade declaration can still reference a missing dependency.
printf '%s\n' 'paused: [wait-task=missing-front] waiting for another task' > "$state/parked.status"
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
round "$state/parked.inbox/006.msg" || fail 'watcher did not deliver the missing dependency diagnostic'
assert_contains "$(cat "$state/parked.inbox/006.msg" 2>/dev/null)" \
  'missing-front has no open task or completion' 'the missing task did not get a diagnostic'
pass 'watcher detects a named dependency with no exit'
mv "$state/parked.inbox/006.msg" "$state/parked.inbox/handled/"

# Reproduce the recorded policy and pause predating validation of declarations.
printf '12\nmax-load1 40\nmax-load5-per-core 4\n' > "$dir/config/lane-capacity"
printf '#!/usr/bin/env bash\necho 4\n' > "$dir/fakebin/getconf"
chmod +x "$dir/fakebin/getconf"
printf 'paused: resume with load1 < 4 and one test process\n' > "$state/parked.status"
printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
round "$state/parked.inbox/007.msg" || fail 'watcher did not deliver the unreachable load diagnostic'
assert_contains "$(cat "$state/parked.inbox/007.msg" 2>/dev/null)" \
  'threshold 4 is below the admission ceiling 16' 'the old load wait did not produce the policy diagnostic'
pass 'watcher diagnoses the historical load pause under the admission policy in force'


# The old producer history stays out of the inbox on the first poll.
printf '%s
' 'working: obsolete draft' 'working: prior discussion' 'paused: [to=parked] Dictamen listo para revisión' > "$state/producer.status"
printf 'window=test:fm-producer
kind=scout
harness=claude
backend=tmux
' > "$state/producer.meta"
export FM_FAKE_TMUX_WINDOWS=$'fm-parked\nfm-producer'
prime_status_seen "$state" "$state/producer.status"
report_status parked paused '[wait-task=producer] espero el dictamen' || fail 'cannot record local review wait'
round "$state/parked.inbox/008.msg" || fail 'paused review did not reach the consumer'
body=$(cat "$state/parked.inbox/008.msg")
assert_contains "$body" 'Dictamen listo para revisión' 'review delivery omitted the producer status'
[[ "$body" != *'obsolete draft'* ]] || fail 'an old status replayed at the first delivery'
# Replay a publication whose ordinary delivery was interrupted after the status write.
printf '%s\n' 'working: [to=parked] El informe tiene una corrección' >> "$state/producer.status"
prime_status_seen "$state" "$state/producer.status"
round "$state/parked.inbox/009.msg" || fail 'later producer status did not reach the consumer'
assert_contains "$(cat "$state/parked.inbox/009.msg")" 'El informe tiene una corrección' 'new producer status was not forwarded'
round || fail 'watcher failed on repeat poll'
[ ! -f "$state/parked.inbox/010.msg" ] || fail 'poll replay duplicated result'
if report_status producer paused '[wait-task=parked] espera cruzada' > "$dir/cycle.out" 2>&1; then
  fail 'second declaration closed a cycle'
fi
assert_contains "$(cat "$dir/cycle.out")" 'espero el dictamen' 'cycle refusal did not include the available response'
report_status parked resolved 'dictamen recibido' || fail 'consumer could not resolve reviewed wait'
report_status parked paused '[wait-job=build] espero mi proceso hasta 2099-01-01T00:00Z' || fail 'cannot declare job wait'
printf '{"state":"running","pid":%s}\n' "$$" > "$state/parked.jobs/build.json"
report_status producer paused '[wait-task=parked] espera respuesta mientras corre el trabajo' || fail 'cannot record wait on task with job'
round "$state/parked.inbox/010.msg" || fail 'task with a job wait did not receive the dependency request'
assert_contains "$(cat "$state/parked.inbox/010.msg")" 'espera respuesta mientras corre el trabajo' 'reverse notice omitted the request'
report_status parked paused '[to=producer] Dictamen al terminar mi parte' || fail 'cannot address review from job waiter'
grep -Fq 'Dictamen al terminar mi parte' "$state/producer.inbox/"*.msg || fail 'addressed pause did not reach the requesting worker'
report_status producer resolved 'dictamen recibido' || fail 'producer could not resolve its wait'
pass 'task and job waiters exchange paused results without forming a wait cycle'

remote="$dir/remote"
export FM_TEST_REMOTE_ACCOUNT="$dir/remote-account"
mkdir -p "$remote/state" "$remote/data/report-front" "$remote/config" "$FM_TEST_REMOTE_ACCOUNT"
printf '%s
' "- laptop - Remote lab (host: laptop-fixture; root: $ROOT; home: $remote; scope: tests; projects: firstmate; added 2026-11-25)" > "$dir/data/secondmates.md"
fm_git_init_commit "$remote/repo" || fail 'cannot initialize remote branch fixture'
git -C "$remote/repo" branch fm/branch-front || fail 'cannot create remote branch'
export FM_TEST_REMOTE_PROJECT="$remote/repo"
export FM_ROOT_OVERRIDE="$ROOT"
export FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT="$dir/remote-jobs"
export FM_SSH_BIN="$dir/fakebin/fake-ssh" FM_TEST_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh"
# Source the production cleanup owner before starting the isolated job worker.
# shellcheck source=bin/fm-remote-job-lib.sh
. "$ROOT/bin/fm-remote-job-lib.sh"
trap '
  if [ -f "$FM_REMOTE_JOB_STATE_ROOT/worker.pid" ]; then
    fm_remote_job_stop_worker_tree "$(cat "$FM_REMOTE_JOB_STATE_ROOT/worker.pid")" || true
  fi
  fm_test_cleanup
' EXIT
cat > "$FM_SSH_BIN" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) break ;; esac
done
[ "$1" = laptop-fixture ] || exit 91
shift
# The entrypoint unsets HOME before resolving the SSH account's login profile.
cd() {
  if [ "${0##*/}" = fm-remote-entrypoint.sh ] && [ -z "${HOME+x}" ] &&
    [ "$#" -eq 1 ] && [ "$1" = ~ ]; then
    builtin cd -- "$FM_TEST_REMOTE_ACCOUNT"
  else
    builtin cd "$@"
  fi
}
export -f cd
case "$1" in
  fm-remote-entrypoint.sh) shift; exec "$FM_TEST_REMOTE_ENTRYPOINT" "$@" ;;
  "git-upload-pack '$FM_TEST_REMOTE_PROJECT'") exec git-upload-pack "$FM_TEST_REMOTE_PROJECT" ;;
  *) exit 92 ;;
esac
SH
chmod +x "$FM_SSH_BIN"
remote_status() {
  FM_HOME="$remote" FM_STATE_OVERRIDE="$remote/state" FM_DATA_OVERRIDE="$remote/data" FM_CONFIG_OVERRIDE="$remote/config"     "$ROOT/bin/fm-task-status.sh" "$@"
}
printf 'laptop
' > "$remote/.fm-secondmate-home"
printf 'working: Preparando dictamen remoto
' > "$remote/state/report-front.status"
printf '# Informe remoto
' > "$remote/data/report-front/report.md"
printf '<h1>Informe remoto</h1>
' > "$remote/data/report-front/report.html"
printf '%s\n' 'paused: [to=parked] Informe remoto listo para revisión' >> "$remote/state/report-front.status"
[ ! -s "$remote/state/parent-replies.status" ] || fail 'remote pause test unexpectedly staged a parent reply'
report_status parked paused '[wait-task=report-front] espero el dictamen remoto' || fail 'cannot resolve the remote producer'
assert_contains "$(tail -1 "$state/parked.status")" '[wait-task=laptop:report-front]' 'remote owner was not resolved at declaration'
round "$state/parked.inbox/011.msg" || fail 'remote paused report did not reach the consumer'
for format in md html; do
  copied="$dir/data/remote-secondmates/laptop/data/report-front/report.$format"
  cmp "$remote/data/report-front/report.$format" "$copied" || fail "remote $format report differs"
  assert_contains "$(cat "$state/parked.inbox/011.msg")" "$copied" "inbox does not name local $format copy"
done
report_status parked resolved 'informe remoto recibido' || fail 'cannot resolve remote report wait'
pass 'watcher delivers a remote paused child status and both report formats through the registered route'

printf 'kind=ship
mode=local-only
project=%s
branch=fm/branch-front
' "$remote/repo" > "$remote/state/branch-front.meta"
head=$(git -C "$remote/repo" rev-parse refs/heads/fm/branch-front)
remote_status branch-front 'done' "ready in branch fm/branch-front head=$head" || fail 'cannot report remote branch'
report_status parked paused '[wait-task=laptop:branch-front] espero la rama remota' || fail 'cannot declare remote branch wait'
round "$state/parked.inbox/012.msg" || fail 'remote branch did not reach its consumer'
message=$(cat "$state/parked.inbox/012.msg")
assert_contains "$message" "git fetch ssh://laptop-fixture$remote/repo refs/heads/fm/branch-front" 'message omitted the real repo or ref'
assert_contains "$message" "Commit: $head" 'message omitted the verified head'
pass 'remote inbox provides the verified ref in its actual repository'

printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=pc-fixture\n' > "$remote/.fm-secondmate-parent"
remote_status report-front working '[to=parked] Avance remoto destinado report=data/report-front/report.html' ||
  fail 'could not post addressed working status from the remote worker'
empty_sha=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
FM_HOME="$remote" "$ROOT/bin/fm-remote-delta-read.sh" state/parent-replies.status 0 "$empty_sha" 1 > "$dir/delta" ||
  fail 'addressed working status did not enter the remote parent channel'
PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-procevent-remote-reply.sh" ingest laptop "$dir/delta" ||
  fail 'parent could not ingest addressed working status'
grep -Fq 'Avance remoto destinado' "$state/parked.inbox/013.msg" || fail 'addressed working status did not reach the recipient'
grep -Fq 'report=data/remote-secondmates/laptop/data/report-front/report.html' "$state/parked.inbox/013.msg" ||
  fail 'addressed status did not carry the local HTML report'
PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-procevent-remote-reply.sh" ingest laptop "$dir/delta" ||
  fail 'parent could not repeat addressed delta'
[ ! -f "$state/parked.inbox/014.msg" ] || fail 'replaying addressed status duplicated mailbox delivery'
pass 'a replicated working advance reaches its inbox with a local HTML report'

# A backlog hold gates dispatch; it does not silence a live worker whose own
# declared job ended. A parked worker keeps it (fm-host-task.test.sh).
"$ROOT/bin/fm-tasks-axi.sh" add parked 'Live worker with a follow-up hold' --kind scout >/dev/null ||
  fail 'cannot register the live worker task'
"$ROOT/bin/fm-tasks-axi.sh" hold parked --reason 'measure after landing' --kind future --until 2099-01-01 >/dev/null ||
  fail 'cannot hold the live worker task'
printf '{"state":"failed","pid":999999}\n' > "$state/parked.jobs/check.json"
report_status parked paused '[wait-job=check] espero la comprobación' || fail 'cannot declare the held job wait'
round "$state/parked.inbox/014.msg" || fail 'a follow-up hold silenced a live worker whose job ended'
assert_contains "$(cat "$state/parked.inbox/014.msg")" 'Your declared pause condition has been reached.' \
  'the held live worker got another notice'
pass 'a follow-up hold does not silence a live worker whose declared job ended'
