#!/usr/bin/env bash
# The captain's general pause (bin/fm-pause-general.sh): launches are held by
# admission without touching the lane cap, the watcher parks idle workers with
# no date or threshold and resumes exactly those when the pause lifts, and
# declared-wait expiry stays quiet while it stands.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pause-general)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT
PAUSE="$ROOT/bin/fm-pause-general.sh"
CAPACITY="$ROOT/bin/fm-capacity.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

test_record_lifecycle() {
  local home out header rc
  home=$(make_home record)
  out=$(FM_HOME="$home" bash "$PAUSE" status) || fail "$out"
  [ "$out" = running ] || fail "fresh home is not running: $out"
  out=$(FM_HOME="$home" bash "$PAUSE" on 'hasta orden del capitán') || fail "$out"
  [ "$(sed -n 2p "$home/state/.pause-general")" = 'hasta orden del capitán' ] || fail 'reason not recorded'
  out=$(FM_HOME="$home" bash "$PAUSE" status); assert_contains "$out" 'paused:' 'status reports the pause'
  header=$(head -n 2 "$home/state/.pause-general")
  printf 'first\n--except\nsecond\n--except\n' >> "$home/state/.pause-general"
  FM_HOME="$home" bash "$PAUSE" on || fail 'retry failed to clean the legacy record'
  [ "$(cat "$home/state/.pause-general")" = "$header"$'\nfirst\nsecond' ] || fail 'retry retained invalid exemptions'
  FM_HOME="$home" bash "$PAUSE" on --except first --except third fourth || fail 'repeated --except rejected'
  [ "$(cat "$home/state/.pause-general")" = "$header"$'\nfirst\nsecond\nthird\nfourth' ] || fail 'a stale --except list dropped a current exemption'
  FM_HOME="$home" bash "$PAUSE" on --except || fail 'empty --except rejected'
  [ "$(cat "$home/state/.pause-general")" = "$header"$'\nfirst\nsecond\nthird\nfourth' ] || fail 'empty --except cleared current exemptions'
  rc=0; FM_HOME="$home" bash "$PAUSE" on --except first --unknown >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" 'an unknown flag is not a task id'
  rc=0; FM_HOME="$home" bash "$PAUSE" on --remove >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" 'removal requires an explicit task id'
  [ "$(cat "$home/state/.pause-general")" = "$header"$'\nfirst\nsecond\nthird\nfourth' ] || fail 'invalid input modified the pause'
  FM_HOME="$home" bash "$PAUSE" on --remove second || fail 'explicit removal failed'
  FM_HOME="$home" bash "$PAUSE" on --remove second || fail 'explicit removal could not be retried'
  [ "$(cat "$home/state/.pause-general")" = "$header"$'\nfirst\nthird\nfourth' ] || fail 'explicit removal modified other exemptions or the pause header'
  FM_HOME="$home" bash "$PAUSE" off >/dev/null || fail 'off failed'
  [ ! -e "$home/state/.pause-general" ] || fail 'off left the record'
  pass 'pause record: on, status and off'
}

test_admission_holds_without_touching_the_cap() {
  local home rc out FM_TEST_LOCK_DIR
  home=$(make_home admit)
  export FM_TEST_LOCK_DIR="$home"
  rc=0; FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" 'no config and no pause admits'
  FM_HOME="$home" bash "$PAUSE" on 'pausa de prueba' >/dev/null
  rc=0; out=$(FM_HOME="$home" "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 75 "$rc" 'a general pause defers even without config/lane-capacity'
  assert_contains "$out" 'general pause: pausa de prueba' 'deferral names the pause'
  printf '12\nmax-load1 100000\n' > "$home/config/lane-capacity"
  rc=0; out=$(FM_HOME="$home" "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 75 "$rc" 'a general pause defers with a cap that has free lanes'
  out=$(FM_HOME="$home" "$CAPACITY" --json 2>/dev/null) || fail 'json failed'
  [ "$(jq -r '.cap.target' <<< "$out")" = 12 ] || fail 'the pause changed the published cap'
  [ "$(jq -r '.verdict.admit' <<< "$out")" = false ] || fail 'verdict admits during a pause'
  jq -r '.verdict.reasons[]' <<< "$out" | grep -q 'general pause' || fail 'verdict lacks the pause reason'
  [ "$(sed -n 1p "$home/config/lane-capacity")" = 12 ] || fail 'the pause edited config/lane-capacity'
  FM_HOME="$home" bash "$PAUSE" off >/dev/null
  rc=0; out=$(FM_HOME="$home" "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 0 "$rc" "lifting the pause restores admission with the same cap: $out"
  pass 'admission: a general pause holds launches and leaves the cap alone'
}

# watch_fn <home> <function-and-args...>: run one watcher function against a
# scratch scripts dir whose fm-control.sh records its arguments.
watch_fn() {
  local home=$1 lib; shift
  mkdir -p "$home/scripts"
  cp "$ROOT/bin/fm-watch-inputs.py" "$home/scripts/"
  # Load the real backlog readers from their own directory so their
  # sibling libraries stay available while control and capacity are fake.
  for lib in fm-tasks-axi-lib fm-backlog-transition-lib; do
    printf '. %q\n' "$ROOT/bin/$lib.sh" > "$home/scripts/$lib.sh" || return 1
  done
  cat > "$home/scripts/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*${FM_PARK_REVIEWED_IDLE:+ reviewed=$FM_PARK_REVIEWED_IDLE}${FM_PARK_WAIT_JOB:+ wait-job}" >> "$FM_TEST_CONTROL_LOG"
[ -z "${FM_TEST_CONTROL_OUT:-}" ] || printf '%s\n' "$FM_TEST_CONTROL_OUT" >&2
exit "${FM_TEST_CONTROL_RC:-0}"
SH
  printf 'import sys\nsys.exit(0)\n' > "$home/scripts/fm-worker-processes.py"
  cat > "$home/scripts/fm-capacity.sh" <<'SH'
#!/usr/bin/env bash
exit "${FM_TEST_ADMIT_RC:-0}"
SH
  chmod +x "$home/scripts/fm-control.sh" "$home/scripts/fm-capacity.sh"
  FM_TEST_CONTROL_LOG="$home/control.log" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash -c '
      . "$1/bin/fm-watch.sh"
      SCRIPT_DIR="$2/scripts"
      shift 2
      "$@" || exit $?
      # The Bash timeout fallback already reaped its watchdog. Wait only
      # for operations the watcher left to the caller, checking each exit.
      jobs -p > "$FM_HOME/watch.jobs" || exit 1
      while IFS= read -r pid; do
        wait "$pid" || exit $?
      done < "$FM_HOME/watch.jobs"
    ' _ "$ROOT" "$home" "$@"
}

test_backlog_blocked_park_resumes_when_ready() {
  local home
  home=$(make_home backlog-blocked)
  printf 'kind=ship\nharness=codex\n' | tee "$home/state/blocked.meta" > "$home/state/idle.meta"
  printf 'park_phase=parked\npark_cause=backlog-blocked\npark_wait=Open backlog blockers: call.\n' > "$home/state/blocked.parked"
  printf 'park_phase=parked\npark_cause=reviewed-idle\n' > "$home/state/idle.parked"
  watch_fn "$home" ready_launch_start rev unblocked:blocked unblocked:idle || fail 'ready launch failed'
  [ "$(cat "$home/control.log")" = 'blocked resume' ] || fail "unexpected resumes: $(cat "$home/control.log")"
  : > "$home/control.log"
  printf 'park_phase=stopping\npark_cause=backlog-blocked\n' > "$home/state/blocked.parked"
  watch_fn "$home" ready_launch_start rev unblocked:blocked || fail 'ready launch failed for an incomplete park'
  [ ! -s "$home/control.log" ] || fail 'an incomplete backlog park was resumed'
  pass 'a worker parked on backlog blockers resumes once its row is ready again'
}

test_workers_checkpoint_before_parking() {
  local home task header out
  home=$(make_home park)
  mkdir "$home/scripts"
  for task in working waiting exempt delegated; do
    printf 'kind=ship\n' > "$home/state/$task.meta"
    mkdir "$home/data/$task"
  done
  mkdir "$home/data/.delegations"
  printf 'closed-parent\n' > "$home/data/.delegations/delegated"
  printf 'working: operation in progress\n' > "$home/state/working.status"
  printf 'paused: waiting without a date\n' > "$home/state/waiting.status"
  cp "$PAUSE" "$home/scripts/"
  local lib
  for lib in fm-autodispatch-pause-lib fm-backend fm-timeout-lib fm-wake-lib fm-pr-lib fm-path-lib; do
    cp "$ROOT/bin/$lib.sh" "$home/scripts/"
  done
  cat > "$home/scripts/fm-control.sh" <<'SH'
set -eu
[ "$2" = park ]
[ "$FM_GENERAL_PAUSE_EPOCH" = "$(head -n 1 "$FM_HOME/state/.pause-general")" ]
if [ -f "$FM_HOME/state/$1.status" ]; then
  cat "$FM_HOME/state/$1.status" > "$FM_HOME/data/$1/park-note.md"
fi
printf 'park_phase=parked\n' > "$FM_HOME/state/$1.parked"
SH
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" on pilot --except exempt closed-parent || fail 'settling failed'
  for task in working waiting; do
    [ -s "$home/state/$task.parked" ] && [ -s "$home/data/$task/park-note.md" ] || fail "missing checkpoint and park: $task"
  done
  header=$(head -n 2 "$home/state/.pause-general")
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" on --also new || fail 'grant failed'
  [ ! -e "$home/state/exempt.parked" ] && [ ! -e "$home/state/delegated.parked" ] || fail 'grant parked a previously exempt worker'
  [ "$(head -n 2 "$home/state/.pause-general")" = "$header" ] || fail 'grant changed the pause header'
  out=$(FM_HOME="$home" bash "$PAUSE" status) || fail 'cannot inspect exemptions'
  assert_contains "$out" 'inherited exception: delegated' 'status shows the exception inherited from a closed parent'
  watch_fn "$home" worker_wait_park exempt 'working: continuing' || fail 'exempt watch tick failed'
  [ ! -e "$home/control.log" ] || fail 'parking attempted on an exempt worker doing work'
  watch_fn "$home" worker_wait_park exempt 'paused: waiting [wait-task=review]' || fail 'exempt dependency tick failed'
  grep -Fxq 'exempt park --when-idle' "$home/control.log" || fail 'exemption kept a blocked worker running'
  FM_HOME="$home" bash "$PAUSE" off >/dev/null || fail 'cannot resume'
  watch_fn "$home" worker_wait_park exempt 'needs-decision: waiting for review' || fail 'ordinary wait tick failed'
  grep -Fxq 'exempt park --when-idle' "$home/control.log" || fail 'ordinary parking did not resume'
  pass 'working and waiting workers checkpoint and park, the exempt worker continues'
}

# Repeating the order or the watcher's settle pass must not stop again a worker
# already parked under this pause, and the watcher must be able to tell that
# the pause is settled without starting a process per worker.
test_settled_workers_are_not_parked_again() {
  local home lib task
  home=$(make_home settled)
  mkdir "$home/scripts"
  for task in a b exempt; do printf 'kind=ship\n' > "$home/state/$task.meta"; done
  printf 'kind=secondmate\n' > "$home/state/mate.meta"
  cp "$PAUSE" "$home/scripts/"
  for lib in fm-autodispatch-pause-lib fm-backend fm-timeout-lib fm-wake-lib fm-pr-lib fm-path-lib; do
    cp "$ROOT/bin/$lib.sh" "$home/scripts/"
  done
  cat > "$home/scripts/fm-control.sh" <<'SH'
set -eu
printf '%s\n' "$1" >> "$FM_HOME/control.log"
printf 'park_phase=parked\npark_pause_epoch=%s\n' "$FM_GENERAL_PAUSE_EPOCH" > "$FM_HOME/state/$1.parked"
SH
  unsettled() {
    FM_HOME="$home" bash -c '. "$1/bin/fm-autodispatch-pause-lib.sh"; fm_general_pause_unsettled "$2/state"' _ "$ROOT" "$home"
  }
  unsettled && fail 'a home without a pause reported workers to settle'
  printf 'park_phase=parked\n' > "$home/state/a.parked"
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" on drill --except exempt >/dev/null || fail 'settling failed'
  [ "$(sort "$home/control.log" | tr '\n' ' ')" = 'a b ' ] || fail "the pause parked the wrong workers: $(cat "$home/control.log")"
  unsettled && fail 'a pause whose covered workers are parked under it still reported workers to settle'
  : > "$home/control.log"
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" on >/dev/null || fail 'repeating the pause failed'
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" --settle || fail 'the settle pass failed'
  [ ! -s "$home/control.log" ] || fail "workers already parked under this pause were parked again: $(cat "$home/control.log")"
  printf 'kind=scout\n' > "$home/state/c.meta"
  unsettled || fail 'a new covered worker did not need settling'
  # An explicit pause may still be checking the same list while the next
  # watcher tick runs. A competing pass must neither park c nor claim success.
  FM_HOME="$home" bash -s -- "$ROOT" "$home" <<'SH' || fail 'competing settlement duplicated the current pass'
set -eu
. "$1/bin/fm-wake-lib.sh"
lock="$2/state/.pause-general.settle.lock"
fm_lock_try_acquire "$lock"
trap 'fm_lock_release "$lock"' EXIT
rc=0
bash "$2/scripts/fm-pause-general.sh" --settle || rc=$?
[ "$rc" = 75 ] && [ ! -s "$2/control.log" ] && [ -f "$lock/pid" ] || exit 1
SH
  FM_HOME="$home" bash "$home/scripts/fm-pause-general.sh" --settle || fail 'the settle pass failed'
  [ "$(cat "$home/control.log")" = c ] || fail "the settle pass did not park only the new worker: $(cat "$home/control.log")"
  mkdir "$home/state/a.jobs"
  unsettled || fail 'a parked worker whose jobs were not stopped under this pause counted as settled'
  printf 'park_jobs_stopped_epoch=%s\n' "$(head -n 1 "$home/state/.pause-general")" >> "$home/state/a.parked"
  unsettled && fail 'a parked worker whose jobs were stopped under this pause still needed settling'
  pass 'a settled pause parks no worker again and is confirmed without a process per worker'
}

test_old_park_receipts_share_the_machine_budget() {
  local home task scripts
  home=$(make_home old-park-receipts)
  scripts="$home/scripts"
  mkdir -p "$scripts" "$home/pool"
  cp "$PAUSE" "$ROOT/bin/"{fm-autodispatch-pause-lib.sh,fm-timeout-lib.sh,fm-backend.sh,fm-governor.py,fm_governor.py,fm-wake-lib.sh,fm-path-lib.sh} "$scripts/"
  printf '10\nfixture\nexempt\n' > "$home/state/.pause-general"
  for task in a b c d e f exempt; do
    printf 'kind=ship\n' > "$home/state/$task.meta"
    printf 'park_phase=parked\npark_pause_epoch=9\n' > "$home/state/$task.parked"
  done
  printf 'kind=ship\n' > "$home/state/z-active.meta"
  printf '%s\n' '{"hardware":{"cores":2,"memory":8589934592},"sample":{"available":6442450944}}' > "$home/hardware"
  cat > "$scripts/fm-control.sh" <<'SH'
set -eu
exec python3 - "$1" <<'PY'
import fcntl, os, sys, time
from pathlib import Path
home = Path(os.environ["FM_HOME"])
task = sys.argv[1]
def event(label):
    with (home / "events").open("a") as log:
        fcntl.flock(log, fcntl.LOCK_EX)
        print(label, task, file=log, flush=True)
event("begin")
if task == "a":
    # A live park and the second host slot must progress independently.
    deadline = time.monotonic() + 20
    while True:
        log = (home / "events").read_text().splitlines()
        if "end z-active" in log and "begin b" in log:
            break
        assert time.monotonic() < deadline, "the next slot or the live stop was starved"
        time.sleep(.05)
    # An exemption granted while waiting must be honored before e starts.
    with (home / "state/.pause-general").open("a") as order:
        print("e", file=order)
elif task == "b":
    deadline = time.monotonic() + 20
    while "begin a" not in (home / "events").read_text().splitlines():
        assert time.monotonic() < deadline, "first slot did not start"
        time.sleep(.05)
event("end")
(home / "state" / (task + ".parked")).write_text(
    "park_phase=parked\npark_pause_epoch=" + os.environ["FM_GENERAL_PAUSE_EPOCH"] + "\n")
PY
SH
  FM_HOME="$home" FM_GOVERNOR_DIR="$home/pool" FM_GOVERNOR_FIXTURE="$home/hardware" \
    FM_USAGE_PROFILE=dedicated bash "$scripts/fm-pause-general.sh" --settle || fail 'old receipt check failed'
  python3 - "$home/events" <<'PY' || fail 'parked checks ignored the host budget'
import sys
live = set()
checked = set()
peak = 0
for row in open(sys.argv[1]):
    phase, task = row.split()
    if task == "z-active":
        continue
    if phase == "begin":
        assert task not in checked, "duplicate check"
        checked.add(task)
        live.add(task)
        peak = max(peak, len(live))
    else:
        live.remove(task)
assert not live and checked == set("abcdf"), checked
assert peak == 2, ("old receipts checked simultaneously", peak)
PY
  grep -qx 'end z-active' "$home/events" || fail 'active worker was never parked'
  python3 -B - "$scripts" <<'PY' || fail 'parked rechecks did not honor the active profile'
import sys
sys.path.insert(0, sys.argv[1])
from fm_governor import GIB, park_recheck_slots
hw = dict(cores=8, memory=16 * GIB, efficiency_cores=4)
assert park_recheck_slots("occasional", hw, {"available": 12 * GIB}) == 4
assert park_recheck_slots("dedicated", hw, {"available": 12 * GIB}) == 8
assert park_recheck_slots("agents-first", hw, {"available": 12 * GIB}) == 6
assert park_recheck_slots("occasional", hw, {"available": 0}) == 1
PY
  pass 'old park receipts are verified at bounded concurrency and live work stops first'
}

test_declared_job_wait_parks_only_while_running() {
  local home line='paused: [wait-job=lint] waiting for the lint job'
  home=$(make_home park-job)
  printf 'kind=ship\n' > "$home/state/w.meta"
  printf '%s\n' "$line" > "$home/state/w.status"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick without a job record failed'
  [ ! -e "$home/control.log" ] || fail 'parked a worker whose declared job has no record'
  mkdir -p "$home/state/w.jobs"
  printf '{"state":"done","pid":1}\n' > "$home/state/w.jobs/lint.json"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick with an ended job failed'
  [ ! -e "$home/control.log" ] || fail 'parked a worker whose declared job already ended'
  printf '{"state":"pending"}\n' > "$home/state/w.jobs/lint.json"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick with a queued job failed'
  [ ! -e "$home/control.log" ] || fail 'parked a worker before its declared job ran'
  printf '{"state":"running","pid":1}\n' > "$home/state/w.jobs/lint.json"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick with a running job failed'
  [ "$(cat "$home/control.log" 2>/dev/null)" = 'w park --when-idle wait-job' ] ||
    fail 'a running job did not retire only the waiting worker conversation'
  pass 'watcher: only a running declared job retires the waiting conversation'
}

test_reviewed_idle_worker_parks_despite_open_activities() {
  local home line='resolved [key=step] [at=1]: the step is done'
  home=$(make_home park-reviewed)
  printf 'kind=ship\nharness=codex\n' > "$home/state/w.meta"
  printf 'working [key=old] [at=1]: started long ago\n%s\n' "$line" > "$home/state/w.status"
  mkdir -p "$home/scripts"
  printf 'print("rev-1")\n' > "$home/scripts/fm-worker-message.py"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick without a review failed'
  [ ! -e "$home/control.log" ] || fail 'parked a worker with open activities that firstmate never reviewed'
  printf 'rev-1\n' > "$home/state/.idle-reviewed-w"
  watch_fn "$home" worker_wait_park w "$line" || fail 'tick with a fresh review failed'
  [ ! -e "$home/control.log" ] || fail 'parked a reviewed worker before its grace'
  printf 'rev-0\n' > "$home/state/.idle-reviewed-w"
  FM_REVIEWED_IDLE_PARK_SECS=0 watch_fn "$home" worker_wait_park w "$line" || fail 'tick with an old review failed'
  [ ! -e "$home/control.log" ] || fail 'parked a worker whose turn changed after the review'
  printf 'rev-1\n' > "$home/state/.idle-reviewed-w"
  FM_REVIEWED_IDLE_PARK_SECS=0 watch_fn "$home" worker_wait_park w "$line" || fail 'tick with a current review failed'
  [ "$(cat "$home/control.log" 2>/dev/null)" = 'w park --when-idle reviewed=rev-1' ] ||
    fail "a reviewed idle worker did not park: $(cat "$home/control.log" 2>/dev/null)"
  pass 'watcher: a reviewed idle worker parks after its grace despite activities it left open'
}

test_orphan_parked_record_is_retired_or_reported() {
  local home queue
  home=$(make_home orphan-park); queue="$home/state/.wake-queue"
  printf 'park_phase=parked\nwindow=default:wX:p2\n' > "$home/state/gone.parked"
  printf 'paused: waiting without a date\n' > "$home/state/gone.status"
  : > "$home/state/.pause-notice-gone"
  orphan_tick() {  # <backlog wait-state rc> <task>
    FM_TEST_BACKLOG_RC=$1 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      FM_DATA_OVERRIDE="$home/data" FM_PARKED_ORPHAN_SECS=0 bash -c '
        . "$1/bin/fm-watch.sh"
        fm_watch_backlog_wait_state() { return "$FM_TEST_BACKLOG_RC"; }
        parked_orphan_tick "$2"' _ "$ROOT" "$2"
  }
  orphan_tick 1 gone || fail 'open orphan tick failed'
  orphan_tick 1 gone || fail 'second open orphan tick failed'
  [ -f "$home/state/gone.parked" ] || fail 'an open task lost its parked record'
  [ "$(grep -c 'open task gone is parked without its task record' "$queue" 2>/dev/null)" = 1 ] ||
    fail "an open orphan did not page exactly once: $(cat "$queue" 2>/dev/null)"
  orphan_tick 0 gone || fail 'closed orphan tick failed'
  [ ! -e "$home/state/gone.parked" ] && [ ! -e "$home/state/.pause-notice-gone" ] && [ ! -e "$home/state/.parked-orphan-gone" ] ||
    fail 'a closed orphan kept its parked record or markers'
  grep -q '^park_phase=parked$' "$home/data/gone"/parked-orphan.* 2>/dev/null || fail 'the retired record was not kept'
  pass 'watcher: a parked record without its task record is retired once closed and paged once while open'
}

test_exempt_admission_and_recovery() {
  local home rc task
  home=$(make_home exceptions)
  FM_HOME="$home" bash "$PAUSE" on 'hold all' || fail 'start pause'
  FM_HOME="$home" bash "$PAUSE" on --except sample 01 || fail 'update exemptions in place'
  for task in sample samples 1; do mkdir -p "$home/data/$task"; touch "$home/data/$task/brief.md"; done
  FM_HOME="$home" "$CAPACITY" --admit --task-brief "$home/data/sample/brief.md" || fail 'exempt launch refused'
  rc=0; FM_HOME="$home" "$CAPACITY" --admit --task-brief "$home/data/samples/brief.md" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'near match stays paused'
  rc=0; FM_HOME="$home" "$CAPACITY" --admit --task-brief "$home/data/1/brief.md" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'numeric task ids remain distinct'
  rc=0; FM_HOME="$home" "$ROOT/bin/fm-control.sh" samples relaunch --if-dead --note retry >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'automatic recovery holds before mutating the old worker'
  rc=0; FM_HOME="$home" FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-spawn.sh" samples --relaunch >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'direct relaunch honors pause'
  pass 'exact exemption admits work during pause, relaunch remains held for covered tasks'
}

test_general_pause_reaches_registered_home() {
  local home mate dir
  home=$(make_home fleet-primary)
  mate=$(make_home fleet-secondary)
  mkdir -p "$mate/projects" "$mate/bin"
  touch "$mate/AGENTS.md"
  printf 'other\n' > "$mate/.fm-secondmate-home"
  printf -- '- other - Operations (home: %s; scope: operations; projects: all; added 2026-11-25)\n' "$mate" > "$home/data/secondmates.md"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" on test --except visible || fail 'fleet pause failed'
  FM_HOME="$mate" bash "$PAUSE" --home-only on --also mate-only || fail 'local grant failed'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" allow-task primary-only || fail 'direction grant failed'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" on --also fresh fresh || fail 'fleet grant failed'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" on --except visible || fail 'stale fleet retry failed'
  for dir in "$home" "$mate"; do
    [ "$(grep -cx fresh "$dir/state/.pause-general")" = 1 ] || fail 'home did not retain the fresh exemption once'
  done
  [ "$(tail -n +3 "$mate/state/.pause-general")" = $'visible\nmate-only\nprimary-only\nfresh' ] || fail 'fleet retry removed a home-local exemption'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" on --remove visible || fail 'fleet removal failed'
  [ "$(tail -n +3 "$home/state/.pause-general")" = $'primary-only\nfresh' ] || fail 'fleet removal changed unrelated primary exemptions'
  [ "$(tail -n +3 "$mate/state/.pause-general")" = $'mate-only\nprimary-only\nfresh' ] || fail 'fleet removal changed unrelated secondary exemptions'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" off || fail 'fleet resume failed'
  [ ! -f "$home/state/.pause-general" ] && [ ! -f "$mate/state/.pause-general" ] || fail 'a home remained held'
  pass 'one pause and resume reach all registered homes'
}

test_watcher_launches_only_exempt_deferred_work() {
  local home task header
  home=$(make_home deferred)
  mkdir "$home/scripts"
  cat > "$home/scripts/fm-tasks-axi.sh" <<'SH'
cat "$FM_HOME/data/continuations.json"
SH
  cat > "$home/scripts/fm-capacity.sh" <<'SH'
exec bash "$FM_TEST_ROOT/bin/fm-capacity.sh" "$@"
SH
  cat > "$home/scripts/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -eu
[ -f "$FM_HOME/state/.pause-general" ]
printf '%s\n' "$1" >> "$FM_HOME/launches"
SH
  chmod +x "$home/scripts/fm-spawn.sh"
  FM_HOME="$home" bash "$PAUSE" on 'hold queue' || fail 'start pause'
  header=$(head -n 2 "$home/state/.pause-general")
  for task in covered authorized; do
    mkdir "$home/data/$task"
    touch "$home/data/$task/brief.md"
    printf '%s\n%s\0' "$home/projects" "$task" > "$home/state/$task.spawn-deferred"
  done
  mkdir "$home/projects"
  printf '%s\n' '{"tasks":[{"id":"covered","state":"queued"},{"id":"authorized","state":"queued"}],"primary_tasks":[]}' > "$home/data/continuations.json"
  FM_HOME="$home" bash "$PAUSE" allow-task authorized || fail 'authorize deferred task'
  FM_HOME="$home" FM_TEST_ROOT="$ROOT" bash -c '
    . "$1/bin/fm-watch.sh"
    SCRIPT_DIR="$2/scripts"
    wake() { :; }
    ready_work_tick
  ' _ "$ROOT" "$home" || fail 'ready-work tick failed'
  for _ in {1..200}; do
    [ ! -f "$home/state/.spawn-retry-result-authorized" ] || break
    sleep 0.1
  done
  [ -f "$home/state/.spawn-retry-result-authorized" ] || fail 'the deferred launch did not finish'
  [ "$(cat "$home/launches")" = authorized ] || fail 'watcher did not replay only the authorized launch'
  [ -f "$home/state/covered.spawn-deferred" ] && [ ! -f "$home/state/authorized.spawn-deferred" ] || fail 'deferred markers do not reflect the launch outcome'
  [ "$(head -n 2 "$home/state/.pause-general")" = "$header" ] || fail 'the pause changed during dispatch'
  pass 'watcher replays only the authorized deferred launch during the existing pause'
}

# The full ready-work probe costs hundreds of processes. Within its ordinary
# interval a deferred launch brings it forward only when the probe could
# replay it: not while the general pause covers the task, and not before its
# wait schedule admits a retry.
test_watcher_probe_waits_for_a_replayable_deferral() {
  local home
  home=$(make_home deferred-probe)
  mkdir "$home/scripts" "$home/projects" "$home/data/held"
  cat > "$home/scripts/fm-tasks-axi.sh" <<'SH'
[ "$1 $2" != 'work continuations' ] || printf 'probe\n' >> "$FM_HOME/probes"
printf '%s\n' '{"tasks":[],"primary_tasks":[]}'
SH
  touch "$home/data/held/brief.md"
  FM_HOME="$home" bash "$PAUSE" on 'hold queue' >/dev/null || fail 'start pause'
  probe() {
    # The fixture view lists no queued work, so a probe retires the marker.
    printf '%s\n%s\0' "$home/projects" held > "$home/state/held.spawn-deferred"
    FM_HOME="$home" FM_TEST_ROOT="$ROOT" bash -c '
      . "$1/bin/fm-watch.sh"
      SCRIPT_DIR="$2/scripts"
      wake() { :; }
      local_review_tick() { :; }
      WATCHER_STAGE_OWNER=owner
      printf "owner %s 0\n" "$(date +%s)" > "$STATE/.watch-ready-probe"
      ready_work_tick
    ' _ "$ROOT" "$home" || fail 'ready-work tick failed'
  }
  probe
  [ ! -e "$home/probes" ] || fail 'a deferral covered by the general pause brought the ready-work probe forward'
  FM_HOME="$home" bash "$PAUSE" allow-task held >/dev/null || fail 'authorize deferred task'
  probe
  [ "$(cat "$home/probes" 2>/dev/null)" = probe ] || fail 'an authorized deferral did not bring the ready-work probe forward'
  rm -f -- "$home/probes"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    STATE=$FM_STATE_OVERRIDE
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-classify-lib.sh"; . "$1/bin/fm-dispatch-wait-lib.sh"
    fm_dispatch_wait_record held capacity codex-weekly-quota "Codex weekly quota is at or below 6% remaining"
  ' _ "$ROOT" || fail 'record quota wait'
  probe
  [ ! -e "$home/probes" ] || fail 'a quota wait before its recheck brought the ready-work probe forward'
  touch -t 200001010000 "$home/state/held.dispatch-wait"
  probe
  [ "$(cat "$home/probes" 2>/dev/null)" = probe ] || fail 'a due quota recheck did not bring the ready-work probe forward'
  rm -f -- "$home/probes"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    STATE=$FM_STATE_OVERRIDE
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-classify-lib.sh"; . "$1/bin/fm-dispatch-wait-lib.sh"
    fm_dispatch_wait_record held capacity home-load "Reserved limit reached."
  ' _ "$ROOT" || fail 'record capacity wait'
  probe
  [ "$(cat "$home/probes" 2>/dev/null)" = probe ] || fail 'a capacity hold stopped the per-poll probe'
  pass 'watcher: a deferred launch brings the ready-work probe forward only when it could be replayed'
}

test_lifting_resumes_only_pause_parked_workers() {
  local home
  home=$(make_home resume)
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/a.parked"
  printf 'park_phase=parked\n' > "$home/state/b.parked"
  printf 'kind=ship\n' | tee "$home/state/a.meta" > "$home/state/b.meta"
  FM_HOME="$home" bash "$PAUSE" on x >/dev/null
  watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ ! -e "$home/control.log" ] || fail 'resumed while the pause stood'
  FM_HOME="$home" bash "$PAUSE" off >/dev/null
  FM_TEST_ADMIT_RC=75 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ ! -e "$home/control.log" ] || fail 'resumed a worker the capacity did not admit'
  watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'a resume' ] || fail "expected only the pause-parked worker to resume: $(cat "$home/control.log")"
  pass 'watcher: lifting the pause resumes only what it parked, one admitted worker per tick'
}

test_lifting_returns_finished_and_waiting_workers_to_their_own_state() {
  local home task
  home=$(make_home resume-own-state)
  for task in finished waiting working; do
    printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/$task.parked"
    printf 'kind=ship\n' > "$home/state/$task.meta"
  done
  printf 'done [at=1]: ready in branch\n' > "$home/state/finished.status"
  printf 'blocked [at=1]: waiting for the captain key\n' > "$home/state/waiting.status"
  printf 'working [at=1]: step two\n' > "$home/state/working.status"
  watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'working resume' ] || fail "a worker with nothing to do was resumed: $(cat "$home/control.log")"
  for task in finished waiting; do
    ! grep -q '^park_cause=' "$home/state/$task.parked" || fail "$task kept the lifted pause as its cause"
    grep -q '^park_phase=parked$' "$home/state/$task.parked" || fail "$task left its parking"
  done
  pass 'watcher: lifting the pause leaves finished and waiting workers parked under their own state'
}

test_lifting_releases_workers_it_cannot_resume() {
  local home task
  home=$(make_home resume-refused)
  for task in blocked held orphan zfree; do
    printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/$task.parked"
    printf 'working [at=1]: step two\n' > "$home/state/$task.status"
  done
  for task in blocked held zfree; do printf 'kind=ship\n' > "$home/state/$task.meta"; done
  mkdir -p "$home/scripts"
  cat > "$home/scripts/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'list --state held --fields hold_kind --limit 1000000')
    printf 'tasks[1]{id,title,state,kind,repo,hold_kind}:\n  held,Held work,held,ship,demo,captain\n' ;;
  'list --blocked --limit 1000000')
    printf 'count: 1\ntasks[1]{id,state,kind,repo,title}:\n  blocked,in_flight,ship,demo,Waits for another task\n' ;;
  *) exit 2 ;;
esac
SH
  # Records sort before zfree, so one tick reaches all four.
  watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'zfree resume' ] || fail "a held, blocked or recordless worker was resumed: $(tr '\n' ';' < "$home/control.log")"
  for task in blocked held orphan; do
    ! grep -q '^park_cause=' "$home/state/$task.parked" || fail "$task kept the lifted pause as its cause"
    grep -q '^park_phase=parked$' "$home/state/$task.parked" || fail "$task left its parking"
  done
  pass 'watcher: lifting the pause leaves held, blocked and recordless workers parked instead of retrying them'
}

test_grant_resumes_only_ordered_task() {
  local home task
  home=$(make_home resume-order)
  printf '123\nhold queue\n' > "$home/state/.pause-general"
  for task in covered ordered; do printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/$task.parked"; done
  if FM_HOME="$home" FM_ORDER_PAUSE_EPOCH=122 bash "$PAUSE" allow-task covered; then fail 'old order crossed into current pause'; fi
  if FM_HOME="$home" FM_AUTODISPATCH=1 bash "$PAUSE" allow-task covered; then fail 'automatic dispatch self-authorized'; fi
  FM_HOME="$home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$FM_HOME/state/.pause-general.lock" || exit 1
    rc=0
    "$1/bin/fm-pause-general.sh" allow-task ordered || rc=$?
    fm_lock_release "$FM_HOME/state/.pause-general.lock"
    exit "$rc"
  ' _ "$ROOT" || fail 'an unrelated fleet settle blocked the targeted grant'
  mkdir -p "$home/work" "$home/project"
  printf 'kind=ship\nbackend=tmux\nwindow=test:fm-ordered\nharness=codex\nworktree=%s\nproject=%s\n' \
    "$home/work" "$home/project" > "$home/state/ordered.meta"
  FM_HOME="$home" FM_GENERAL_PAUSE_EPOCH=123 "$ROOT/bin/fm-control.sh" ordered park ||
    fail 'stale park attempted to stop the authorized worker'
  FM_TEST_ADMIT_RC=75 watch_fn "$home" pause_resume_tick || fail 'full capacity tick failed'
  [ ! -e "$home/control.log" ] || fail 'resumed without capacity'
  watch_fn "$home" pause_resume_tick || fail 'admitted tick failed'
  [ "$(cat "$home/control.log")" = 'ordered resume' ] || fail 'wrong worker resumed'
  rm -f "$home/state/ordered.meta"
  FM_HOME="$home" bash "$PAUSE" off >/dev/null || fail 'end pause'
  FM_HOME="$home" bash "$PAUSE" allow-task ordered || fail 'ordinary order needs no pause'
  [ ! -e "$home/state/.pause-general" ] || fail 'grant started a new pause'
  FM_HOME="$home" bash "$PAUSE" on fresh >/dev/null || fail 'new pause'
  [ "$(wc -l < "$home/state/.pause-general")" -eq 2 ] || fail 'old grant leaked into new pause'
  pass 'directed order keeps the rest parked and expires with the current pause'
}

test_a_failed_resume_does_not_starve_the_next_worker() {
  local home
  home=$(make_home resume-fail)
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/a.parked"
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/b.parked"
  printf 'kind=ship\n' | tee "$home/state/a.meta" > "$home/state/b.meta"
  FM_TEST_CONTROL_RC=1 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  FM_TEST_CONTROL_RC=1 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'a resume
b resume' ] || fail "a failed resume held back the next worker: $(cat "$home/control.log")"
  pass 'watcher: a failed resume retries later and never starves the rest'
}

# A resume that plan alignment refuses retries after a change to the work
# controls, where verdicts are recorded, and never on the two-minute timer.
test_alignment_refused_resume_waits_for_a_verdict() {
  local home refusal
  home=$(make_home resume-alignment)
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/a.parked"
  printf 'kind=ship\n' > "$home/state/a.meta"
  printf '{}\n' > "$home/data/work-structure.json"
  touch -t 200001010000 "$home/data/work-structure.json"
  refusal='{"state": "rejected", "code": "plan_alignment", "dispatch_wait": "permission"}'
  FM_TEST_CONTROL_OUT=$refusal FM_TEST_CONTROL_RC=1 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  touch -t 200001010000 "$home/state/.pause-resume-failed-a"
  FM_TEST_CONTROL_OUT=$refusal FM_TEST_CONTROL_RC=1 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'a resume' ] ||
    fail "a refused resume retried before a new verdict: $(cat "$home/control.log")"
  touch -t 200001010001 "$home/state/.alignment-refused-a" "$home/state/.pause-resume-failed-a"
  touch "$home/data/work-structure.json"
  watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ "$(cat "$home/control.log")" = 'a resume
a resume' ] || fail "a recorded verdict did not allow the resume: $(cat "$home/control.log")"
  [ ! -e "$home/state/.alignment-refused-a" ] || fail 'the refusal outlived the new verdict'
  # Another refusal (not plan alignment) keeps the ordinary retry.
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$home/state/b.parked"
  printf 'kind=ship\n' > "$home/state/b.meta"
  FM_TEST_CONTROL_OUT='error: busy' FM_TEST_CONTROL_RC=1 watch_fn "$home" pause_resume_tick || fail 'resume tick failed'
  [ ! -e "$home/state/.alignment-refused-b" ] || fail 'an ordinary failure waited for a plan verdict'
  pass 'watcher: a resume refused by plan alignment waits for a new verdict'
}

test_codex_weekly_quota_parking() {
  local home task harness
  home=$(make_home codex-weekly)
  mkdir "$home/fakebin"
  : > "$home/quota.calls"
  printf 'es\n' > "$home/config/language"
  jq -n --arg output "$home/quota.notices" \
    '["bash","-c","printf \"%s %s\\n\" \"$2\" \"$3\" >> \"$1\"","quota-notice",$output]' \
    > "$home/config/notification-command.json"
  for task in codex-a codex-z claude; do
    harness=${task%%-*}
    printf 'kind=host\nharness=%s\nbackend=tmux\n' "$harness" > "$home/state/$task.meta"
    printf 'working: checkpointed edit\n' > "$home/state/$task.status"
    mkdir -p "$home/data/$task/work"
    printf 'local changes\n' > "$home/data/$task/work/changes"
    : > "$home/data/$task/brief.md"
  done
  printf 'spawn_gen=codex-a-launch\n' >> "$home/state/codex-a.meta"
  printf 'kind=secondmate\nharness=codex\n' > "$home/state/coordinator.meta"
  cat > "$home/fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/quota.calls"
cat "$FM_HOME/quota.json"
SH
  # The timeout runner execs the commands in a separate process.
  cat > "$home/fakebin/python3" <<'SH'
#!/bin/bash
case "$1:${2:-}" in
  */fm-worker-processes.py:park-safe) exit 0 ;;
esac
exec "$FM_TEST_REAL_PYTHON" "$@"
SH
  cat > "$home/fakebin/bash" <<'SH'
#!/bin/bash
case "$1:${3:-}" in
  */fm-control.sh:park)
    state=$FM_STATE_OVERRIDE
    [ "$4" = --when-idle ] && [ -f "$state/$2.turn-ended" ] &&
      [ "${FM_PARK_WATCH_PID:-}" = "$(cat "$state/.watch.lock/pid")" ] &&
      [ "${FM_PARK_CODEX_WEEKLY:-}" = codex-weekly-quota ] || exit 1
    [ "${FM_PARK_WATCH_GEN:-}" = "$(sed -n 's/^spawn_gen=//p' "$state/$2.meta")" ] || exit 1
    . "${1%/*}/fm-dispatch-wait-lib.sh"
    . "${1%/*}/fm-quota-axi-lib.sh"
    unset EPOCHSECONDS
    fm_platform_epoch() { printf '%s\n' "$FM_TEST_QUOTA_TIME"; }
    fm_codex_weekly_is "$state" low || exit 75
    printf '%s park\n' "$2" >> "$FM_HOME/control.log"
    printf 'park_phase=parked\npark_cause=codex-weekly-quota\npark_quota_episode=%s\npark_quota_balance=%s\n' \
      "$FM_CODEX_WEEKLY_EPISODE" "$FM_CODEX_WEEKLY_BALANCE" > "$state/$2.parked"
    ;;
  */fm-control.sh:interrupt)
    printf '%s\n' "$2" >> "$FM_HOME/interrupt.log"
    ;;
  */fm-control.sh:resume)
    if [ -f "$FM_HOME/archive-blocked-$2" ]; then
      printf '%s\n' "${FM_ARCHIVE_RESUME_QUEUE_OWNER:-control}" > "$FM_HOME/archive-retry-owner"
      SCRIPT_DIR=${1%/*}
      . "$SCRIPT_DIR/fm-wake-lib.sh"
      . "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
      fm_dispatch_wait_record "$2" capacity treehouse-pool 'project fixture: the pool is full' || exit 1
      exit 75
    fi
    [ -f "$FM_HOME/capacity" ] || exit 75
    printf '%s resume\n' "$2" >> "$FM_HOME/control.log"
    rm -f -- "$FM_STATE_OVERRIDE/$2.parked" "$FM_HOME/capacity"
    ;;
  */fm-tasks-axi.sh:continuations)
    printf '%s\n' '{"tasks":[{"id":"codex-z","state":"in_flight"},{"id":"codex-a","state":"in_flight"},{"id":"claude","state":"in_flight"}]}'
    ;;
  *) exec "$FM_TEST_REAL_BASH" "$@" ;;
esac
SH
  chmod +x "$home/fakebin/quota-axi" "$home/fakebin/python3" "$home/fakebin/bash"
  FM_TEST_REAL_BASH="$(command -v bash)" FM_TEST_REAL_PYTHON="$(command -v python3)" \
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" bash -c '
    set -eu
    . "$1/bin/fm-watch.sh"
    . "$1/bin/fm-control-lib.sh"
    unset EPOCHSECONDS FM_LANGUAGE FM_NOTIFICATION_COMMAND_FILE
    export FM_TEST_QUOTA_TIME=2000000000
    fm_platform_epoch() { printf "%s\n" "$FM_TEST_QUOTA_TIME"; }
    watcher_pid=$$
    watcher_identity=$(fm_pid_identity "$watcher_pid")
    fm_lock_try_acquire "$WATCH_LOCK"
    trap '"'"'fm_lock_release "$WATCH_LOCK"'"'"' EXIT
    fm_primary_backlog_tick() { :; }
    watcher_capacity_query() { FM_CHECK_RESULT=; return 0; }
    fm_busy_classify_meta() {
      if [ -f "$STATE/$2.turn-ended" ]; then printf "idle fixture\n"; else printf "busy fixture\n"; fi
    }
    fixture_quota() {
      jq -n --argjson balance "$1" --arg status "$2" --arg stamp "${3:-}" '"'"'
        {schemaVersion:5,providers:[{provider:"codex",state:{status:$status},
         windows:[{id:"weekly",kind:"weekly",percentRemaining:$balance},
                  {id:"code_review",kind:"weekly",percentRemaining:0}],
         quotaSemantics:{status:"known",effectiveAvailability:[{scope:"all_models",
           status:"known",effectivePercentRemaining:0,boundedBy:["weekly"],
           runway:{status:"projected_exhaustion"}}]}}]} |
        if $stamp == "" then . else .providers[0].state += {refreshedAt:$stamp,reused:true} end
      '"'"' > "$FM_HOME/quota.json"
    }
    quota_pass() (
      WATCHER_PID=$watcher_pid
      FM_WATCH_DELIVERY_IDENTITY=$watcher_identity
      worker_completion_run
      wait
    )
    resume_pass() {
      READY_WORK_PROBED_AT=0
      ready_work_tick
      local pid
      if { IFS= read -r pid < "$STATE/.spawn-retry.pid"; } 2>/dev/null; then wait "$pid"; fi
    }

    touch "$STATE/codex-a.turn-ended" "$STATE/codex-z.turn-ended" "$STATE/claude.turn-ended"
    fixture_quota 6 stale; quota_pass
    [ ! -e "$FM_HOME/control.log" ] || exit 21
    FM_TEST_QUOTA_TIME=$((FM_TEST_QUOTA_TIME + 300))
    fixture_quota 6 fresh 2000-01-01T00:00:00Z; quota_pass
    [ ! -e "$FM_HOME/control.log" ] || exit 38
    FM_TEST_QUOTA_TIME=$((FM_TEST_QUOTA_TIME + 300))
    fixture_quota 7 fresh; quota_pass
    [ ! -e "$FM_HOME/control.log" ] || exit 22
    fixture_quota 6 fresh; quota_pass
    [ ! -e "$FM_HOME/control.log" ] || exit 23
    FM_TEST_QUOTA_TIME=$((FM_TEST_QUOTA_TIME + 300))
    rm -f -- "$STATE/codex-z.turn-ended"
    quota_pass
    [ -f "$FM_HOME/control.log" ] && [ "$(cat "$FM_HOME/control.log")" = "codex-a park" ] || exit 25
    [ "$(wc -l < "$FM_HOME/quota.calls")" -eq 4 ] || exit 24
    [ ! -f "$STATE/codex-z.parked" ] && [ ! -f "$STATE/claude.parked" ] || exit 26
    # A Codex worker still in its turn is interrupted so the next pass parks it.
    [ "$(cat "$FM_HOME/interrupt.log")" = codex-z ] || exit 47
    quota_pass
    [ "$(cat "$FM_HOME/interrupt.log")" = codex-z ] || exit 48
    # The next reading is a reused sample older than one recheck, as quota-axi
    # serves it; the floor that interrupted the worker still parks it.
    FM_TEST_QUOTA_TIME=$((FM_TEST_QUOTA_TIME + 400))
    fixture_quota 6 fresh "$(date -u -d "@$((FM_TEST_QUOTA_TIME - 350))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null ||
      date -u -r "$((FM_TEST_QUOTA_TIME - 350))" +%Y-%m-%dT%H:%M:%SZ)"
    touch "$STATE/codex-z.turn-ended"
    quota_pass
    [ "$(cat "$FM_HOME/control.log")" = "$(printf "codex-a park\ncodex-z park")" ] || exit 27
    [ "$(cat "$FM_HOME/data/codex-a/work/changes")" = "local changes" ] || exit 28
    resume_pass
    [ -f "$STATE/codex-a.parked" ] && [ -f "$STATE/codex-z.parked" ] || exit 29
    FM_TEST_QUOTA_TIME=$((FM_TEST_QUOTA_TIME + 300))
    fixture_quota 100 fresh; quota_pass
    resume_pass
    [ -f "$STATE/codex-a.parked" ] && [ -f "$STATE/codex-z.parked" ] || exit 30
    : > "$FM_HOME/capacity"
    resume_pass
    [ -f "$STATE/codex-a.parked" ] && [ ! -f "$STATE/codex-z.parked" ] || exit 31
    : > "$FM_HOME/capacity"
    resume_pass
    [ ! -f "$STATE/codex-a.parked" ] && [ ! -f "$STATE/claude.parked" ] || exit 32
    [ "$(grep -c "codex-weekly-quota:park:" "$FM_WAKE_QUEUE")" -eq 1 ] || exit 33
    [ "$(grep -c "codex-weekly-quota:resume:" "$FM_WAKE_QUEUE")" -eq 1 ] || exit 34
    grep -F "al 6 %" "$FM_WAKE_QUEUE" | grep -F "codex-a, codex-z" >/dev/null || exit 35
    grep -F "al 100 %" "$FM_WAKE_QUEUE" | grep -F "codex-z, codex-a" >/dev/null || exit 36
    [ "$(sort -u "$FM_HOME/quota.calls")" = "--json --provider codex --no-credential-refresh --max-age 300s" ] || exit 37
    [ "$(wc -l < "$FM_HOME/quota.notices")" -eq 3 ] || exit 39
    [ "$(grep -c "codex-weekly-quota:quiet:" "$FM_WAKE_QUEUE")" -eq 0 ] || exit 49
    grep -F "codex-weekly-quota-quiet Cuota semanal de Codex al 6 %. Firstmate queda en pausa" "$FM_HOME/quota.notices" >/dev/null || exit 50
    grep -F "codex-weekly-quota-park Cuota semanal de Codex al 6 %" "$FM_HOME/quota.notices" |
      grep -F "codex-a, codex-z" >/dev/null || exit 40
    grep -F "codex-weekly-quota-resume Cuota semanal de Codex al 100 %" "$FM_HOME/quota.notices" |
      grep -F "codex-z, codex-a" >/dev/null || exit 41

    printf "archive_ref=refs/firstmate/archive/fixture/codex-z\nworktree=\n" >> "$STATE/codex-z.meta"
    printf "park_phase=parked\npark_cause=codex-weekly-quota\n" > "$STATE/codex-z.parked"
    : > "$FM_HOME/archive-blocked-codex-z"
    resume_pass
    [ "$(cat "$FM_HOME/archive-retry-owner")" = watch ] || exit 42
    [ -f "$STATE/codex-z.parked" ] || exit 43
    if codex_weekly_resume_due codex-z; then exit 44; fi
    touch -t 200001010000 "$STATE/codex-z.dispatch-wait"
    codex_weekly_resume_due codex-z || exit 45
    rm -f -- "$FM_HOME/archive-blocked-codex-z"
    : > "$FM_HOME/capacity"
    resume_pass
    [ ! -f "$STATE/codex-z.parked" ] || exit 46
  ' _ "$ROOT" || fail "weekly quota lifecycle failed at checkpoint $?"
  pass 'watcher: quota resumes preserve backlog order and defer a full worktree pool without a competing retry'
}

test_codex_floor_notice_follows_transitions() (
  local home
  home=$(make_home floor-transitions)
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" FM_LANGUAGE=en FM_NOTIFICATION_COMMAND_FILE="$home/config/test-adapter.json" \
    bash -s -- "$ROOT" <<'SH' || fail "weekly floor transition failed at checkpoint $?"
set -eu
. "$1/bin/fm-watch.sh"
floor="$1/bin/fm-quota-floor.sh"
drain="$1/bin/fm-wake-drain.sh"
now=$(date +%s)
weekly="$STATE/.codex-weekly-quota"
credits="$STATE/.codex-credits"
printf '%s low 1 %s %s low\n' "$now" "$now" "$now" > "$weekly"
fm_wake_append check preserved "check: ordinary work stays queued"
# An older watcher recorded the episode without an operator delivery.
printf '%s\n' "$now" > "$STATE/.codex-weekly-notice-quiet"
codex_weekly_quiet_notice
codex_weekly_quiet_notice
count() { grep -c 'codex-weekly-quota:quiet:' "$FM_WAKE_QUEUE" || :; }
[ "$(count)" = 1 ] || exit 11
cp "$FM_WAKE_QUEUE" "$FM_HOME/before"
main_has_eligible_queued_row check || exit 22
text=$(bash "$drain" 2>"$FM_HOME/ack") || exit 12
[[ "$text" = *"Codex weekly balance"* && "$text" != *"ordinary work"* ]] || exit 13
cmp "$FM_WAKE_QUEUE" "$FM_HOME/before" || exit 14
seq=$(awk -F '\t' '$4 ~ /^codex-weekly-quota:quiet:/ {print $2}' "$FM_WAKE_QUEUE")
[[ "$FM_PRIMARY_WAKE_ROW" = *-"$seq" ]] || exit 15
[[ "$(wake 'check: ordinary work stays queued')" = 'check: rearm-resurface' ]] || exit 24
ordinary=$(awk -F '\t' '$4 == "preserved" {print $2}' "$FM_WAKE_QUEUE")
if bash "$drain" --fingerprint-row "$ordinary" check preserved >/dev/null 2>&1; then exit 23; fi
printf '%s 101\n' "$now" > "$credits"
bash "$floor" order --keep-credits 100 >/dev/null
if fm_quota_floor_quiet "$STATE"; then exit 16; fi
# The reserve is reached before the watcher gets another pass.
printf '%s 100\n' "$now" > "$credits"
codex_weekly_quiet_notice
codex_weekly_quiet_notice
[ "$(count)" = 2 ] || exit 17
printf '%s 101\n' "$now" > "$credits"
codex_weekly_quiet_notice
printf '%s 101\n' "$((now-3601))" > "$credits"
codex_weekly_quiet_notice
codex_weekly_quiet_notice
[ "$(count)" = 3 ] || exit 18
[ "$(awk -F '\t' '$4 ~ /^codex-weekly-quota:quiet:/ {seen[$4]++} END {for(k in seen) n++; print n+0}' "$FM_WAKE_QUEUE")" = 3 ] ||
  exit 19
read -r ack_seq flag generation fingerprint_flag fingerprint < <(
  sed -n 's/^.* run bin\/fm-wake-drain.sh --ack //p' "$FM_HOME/ack")
[ "$ack_seq:$flag:$fingerprint_flag" = "$seq:--recovery-generation:--fingerprint" ] || exit 25
bash "$drain" --ack "$seq" --recovery-generation "$generation" --fingerprint "$fingerprint" >/dev/null || exit 26
[ "$(count)" = 2 ] || exit 27
codex_weekly_quiet_notice
[ "$(count)" = 2 ] || exit 28
printf '%s available 90 %s %s available\n' "$now" "$now" "$now" > "$weekly"
codex_weekly_quiet_notice
main_has_eligible_queued_row || exit 20
grep -Fq 'ordinary work stays queued' "$FM_WAKE_QUEUE" || exit 21
SH
  pass 'weekly reserve: a visible notice per quiet transition and no routine input at the floor'
)

test_codex_weekly_floor_keeps_the_primary_quiet() {
  local home
  home=$(make_home floor-quiet)
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" bash -c '
    set -eu
    . "$1/bin/fm-watch.sh"
    unset EPOCHSECONDS
    fm_platform_epoch() { printf "%s\n" 2000000000; }
    watch_queued_event_actionable() { return 0; }
    printf "1999999900 low 0 1999999900 1999990000 low\n" > "$STATE/.codex-weekly-quota"
    fm_wake_append check ordinary-check "check: ordinary"
    if main_has_eligible_queued_row; then exit 11; fi
    out=$(wake "check: ordinary")
    [ -z "$out" ] || exit 12
    # A quota notice row waits like every other row.
    fm_wake_append check codex-weekly-quota:park:1999990000 "check: floor notice"
    if main_has_eligible_queued_row first; then exit 13; fi
    # The captain order for this episode lifts the floor; a new episode is quiet again.
    [ "$(bash "$1/bin/fm-quota-floor.sh" order)" = "ordered: work continues through Codex weekly floor episode 1999990000" ] || exit 15
    fm_codex_weekly_is "$STATE" available || exit 16
    fm_quota_floor_quiet "$STATE" && exit 17
    main_has_eligible_queued_row status || main_has_eligible_queued_row check || exit 18
    printf "1999999900 low 0 1999999900 1999995000 low\n" > "$STATE/.codex-weekly-quota"
    fm_quota_floor_quiet "$STATE" || exit 19
    fm_codex_weekly_is "$STATE" low || exit 20
    # A balance back above the floor ends the quiet state.
    printf "1999999900 available 40 1999999900 1999995000 available\n" > "$STATE/.codex-weekly-quota"
    fm_quota_floor_quiet "$STATE" && exit 21
    main_has_eligible_queued_row check || exit 22
    # A primary on another harness keeps its wakes through the floor.
    printf "1999999900 low 0 1999999900 1999996000 low\n" > "$STATE/.codex-weekly-quota"
    if main_has_eligible_queued_row check; then exit 23; fi
    cp "$(command -v sleep)" "$FM_HOME/claude-fixture"
    "$FM_HOME/claude-fixture" 30 & owner=$!
    printf "%s\n" "$owner" > "$STATE/.lock"
    main_has_eligible_queued_row check || { kill "$owner"; exit 24; }
    kill "$owner"; wait "$owner" 2>/dev/null || :
  ' _ "$ROOT" || fail "the Codex weekly floor did not keep the primary quiet (checkpoint $?)"
  pass 'watcher: the Codex weekly floor wakes no primary until the reset or an order'
}

test_codex_floor_order_keeps_a_credit_reserve() {
  local home
  home=$(make_home floor-credits)
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" bash -c '
    set -eu
    . "$1/bin/fm-watch.sh"
    unset EPOCHSECONDS
    fm_platform_epoch() { printf "%s\n" 2000000000; }
    # The sample carries the additional credits quota-axi reports.
    sample=$(jq -n "{schemaVersion:5,providers:[{provider:\"codex\",state:{status:\"fresh\"},
      credits:{remaining:27055.95,unlimited:false,unit:\"credits\"},
      windows:[{id:\"weekly\",kind:\"weekly\",percentRemaining:0}],
      quotaSemantics:{status:\"known\",effectiveAvailability:[{scope:\"all_models\",status:\"known\",
        effectivePercentRemaining:0,boundedBy:[\"weekly\"],runway:{status:\"exhausted_now\"}}]}}]}" |
      fm_quota_codex_weekly_sample) || exit 10
    [ "$(cut -f1,4 <<< "$sample")" = "low	27055" ] || exit 11
    printf "1999999900 low 0 1999999900 1999990000 low\n" > "$STATE/.codex-weekly-quota"
    [ "$(bash "$1/bin/fm-quota-floor.sh" order --keep-credits 100)" = "ordered: work continues through Codex weekly floor episode 1999990000 while more than 100 credits remain" ] || exit 12
    # Without a credit reading the reserve cannot be proven: the floor stays quiet.
    fm_quota_floor_quiet "$STATE" || exit 13
    printf "1999999950 150\n" > "$STATE/.codex-credits"
    fm_quota_floor_quiet "$STATE" && exit 14
    fm_codex_weekly_is "$STATE" available || exit 15
    printf "1999999950 100\n" > "$STATE/.codex-credits"
    fm_quota_floor_quiet "$STATE" || exit 16
    printf "1999990000 500\n" > "$STATE/.codex-credits"
    fm_quota_floor_quiet "$STATE" || exit 17
    bash "$1/bin/fm-quota-floor.sh" order --keep-credits x >/dev/null 2>&1 && exit 18
    :
  ' _ "$ROOT" || fail "the floor order did not keep the credit reserve (checkpoint $?)"
  pass 'quota floor: an order spends additional Codex credits only down to its reserve'
}

test_due_wakes_can_carry_informational_rows() {
  local home
  home=$(make_home wake-batch)
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" FM_WAKE_BATCH_SECONDS=600 bash -c '
    set -eu
    . "$1/bin/fm-watch.sh"
    now=$(date +%s)
    row() { printf "%s\t%s\t%s\t%s\tcheck: fixture\n" "$now" "$@"; }
    printf "1\n1\nfixture\n" > "$STATE/.obligation-progress-task"
    row 1 check obligation:progress-task > "$FM_WAKE_QUEUE"
    if main_has_eligible_queued_row; then exit 11; fi
    mkdir -p "$STATE/primary-actions/task"
    printf "fixture\n" > "$STATE/primary-actions/task/key"
    row 2 check primary-action:task:key >> "$FM_WAKE_QUEUE"
    main_has_eligible_queued_row first || exit 12
    [ "$FM_PRIMARY_WAKE_ROW" = "$now-2" ] || exit 13
    [ "$(fm_wake_actor_pending_count main)" = 2 ] || exit 14
    fm_wake_delivery_snapshot main | jq -es "map(.sequence) == [\"1\", \"2\"]" >/dev/null || exit 15
  ' _ "$ROOT" || fail "due wake and informational companion did not share a batch (checkpoint $?)"
  pass 'watcher: an eligible action wakes immediately and carries the informational row'
}

test_declared_wait_expiry_is_quiet_during_the_pause() {
  local home out
  home=$(make_home quiet)
  FM_HOME="$home" bash "$PAUSE" on x >/dev/null
  printf 'window=test:fm-t1\nkind=ship\nbackend=tmux\n' > "$home/state/t1.meta"
  printf 'paused [at=100]: until 2000-01-01T00:00Z\n' > "$home/state/t1.status"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" bash -c '
    . "$1/bin/fm-watch.sh"
    pause_backlog_hold() { return 1; }
    fm_obligation_observe() { printf "observed\n"; }
    paused_until_resume test:fm-t1 t1 "paused [at=100]: until 2000-01-01T00:00Z"
  ' _ "$ROOT") || fail "expiry check failed: $out"
  [ -z "$out" ] || fail "an expired wait was noticed during the pause: $out"
  [ ! -d "$home/state/t1.inbox" ] || [ -z "$(ls "$home/state/t1.inbox" 2>/dev/null)" ] || fail 'a resume steer was sent during the pause'
  pass 'watcher: declared-wait expiry stays quiet while the pause stands'
}

test_obligation_reminders_wait_for_resume() {
  local home out
  home=$(make_home obligation)
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-t1"
  FM_HOME="$home" bash "$PAUSE" on x >/dev/null || fail 'cannot pause'
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_OBLIGATION_SECONDS=1 bash -c '
      . "$1/bin/fm-watch.sh"
      watch_event_append() { printf "queued %s\n" "$2"; }
      wake() { printf "wake\n"; }
      fm_obligation_observe status-t1 blocked blocked "t1 blocked" "" t1
      fm_obligation_observe status-new blocked blocked "new blocked" "" new
    ' _ "$ROOT") || fail 'obligation observation failed'
  [ -z "$out" ] || fail "paused task raised a reminder: $out"
  [ ! -e "$home/state/.obligation-status-new" ] || fail 'a new paused obligation started a timer'
  printf 't1\n' >> "$home/state/.pause-general"
  open_backlog_row "$home" t1
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_OBLIGATION_SECONDS=1 bash -c '
      . "$1/bin/fm-watch.sh"
      watch_event_append() { printf "queued %s\n" "$2"; }
      wake() { :; }
      fm_obligation_observe status-t1 blocked blocked "t1 blocked" "" t1
    ' _ "$ROOT") || fail 'exempt observation failed'
  assert_contains "$out" 'queued obligation:status-t1' 'exempt task still raises a reminder'
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-t1"
  FM_HOME="$home" bash "$PAUSE" off >/dev/null || fail 'cannot resume'
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_OBLIGATION_SECONDS=1 bash -c '
      . "$1/bin/fm-watch.sh"
      watch_event_append() { printf "queued %s\n" "$2"; }
      wake() { printf "wake\n"; }
      fm_obligation_observe status-t1 blocked blocked "t1 blocked" "" t1
    ' _ "$ROOT") || fail 'resumed observation failed'
  assert_contains "$out" 'queued obligation:status-t1' 'existing reminder resumes'
  pass 'obligation reminders wait for the general pause to lift'
}

test_queued_notices_wait_for_resume() {
  local home out
  home=$(make_home queued)
  # The queue skips retired reminders even when their task is exempt.
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-t1"
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-t2"
  printf '1\t1\tcheck\tobligation:status-t1\tcheck: t1\n1\t2\tcheck\tobligation:status-t2\tcheck: t2\n' > "$home/state/.wake-queue"
  FM_HOME="$home" bash "$PAUSE" on x >/dev/null || fail 'cannot pause'
  printf 't2\n' >> "$home/state/.pause-general"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_wake_actor_pending_count main
    fm_wake_print_presentable_notices "$FM_WAKE_QUEUE"
  ' _ "$ROOT") || fail 'cannot inspect queue'
  assert_contains "$out" 'obligation:status-t2' 'exempt notice remains eligible'
  case "$out" in *obligation:status-t1*) fail 'paused notice remained eligible' ;; esac
  [ "${out%%$'\n'*}" = 1 ] || fail "guard counted paused notice: $out"
  FM_HOME="$home" bash "$PAUSE" off >/dev/null || fail 'cannot resume'
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"; fm_wake_actor_pending_count main
  ' _ "$ROOT") || fail 'cannot inspect resumed queue'
  [ "$out" = 2 ] || fail "queued notices were lost: $out"
  pass 'queued notices stay quiet for paused tasks and remain for resume'
}

# A deferred reminder returns only for a task whose backlog row is open.
open_backlog_row() {  # <home> <task>
  [ -f "$1/.tasks.toml" ] || printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$1/.tasks.toml"
  mkdir -p "$1/data"
  [ -f "$1/data/backlog.md" ] || printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
  tasks-axi add "$2" "Task $2" --kind ship --file "$1/data/backlog.md" >/dev/null || fail "backlog row $2"
}

test_captain_task_pause_holds_obligation() {
  local home out
  home=$(make_home captain-task)
  printf 'paused [key=pausa-capitan]: wait for captain\n' > "$home/state/t1.status"
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-t1"
  printf '1\t1\tcheck\tobligation:status-t1\tcheck: t1\n' > "$home/state/.wake-queue"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_wake_print_presentable_notices "$FM_WAKE_QUEUE"
  ' _ "$ROOT") || fail 'filter failed'
  [ -z "$out" ] || fail 'captain-paused task was presented'
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_OBLIGATION_SECONDS=1 bash -c '
    . "$1/bin/fm-watch.sh"
    watch_event_append() { printf "queued\n"; }
    wake() { printf "wake\n"; }
    fm_obligation_observe status-t1 blocked blocked "t1 blocked" "" t1
    fm_wake_actor_pending_count main
  ' _ "$ROOT") || fail 'paused observation failed'
  [ "$out" = 0 ] || fail "paused obligation was observed or counted: $out"
  printf 'resolved [key=pausa-capitan]: resume\n' >> "$home/state/t1.status"
  # The pause deferred the reminder and took its row off the queue; the
  # watcher's first observation after the resume posts it again while the
  # task's backlog row is open.
  open_backlog_row "$home" t1
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_OBLIGATION_SECONDS=1 bash -c '
    . "$1/bin/fm-watch.sh"
    wake() { :; }
    fm_obligation_observe status-t1 blocked blocked "t1 blocked" "" t1
    fm_wake_print_presentable_notices "$FM_WAKE_QUEUE"
  ' _ "$ROOT") || fail 'resume observation failed'
  assert_contains "$out" 'obligation:status-t1' 'resume presents the deferred notice'
  pass 'captain task pause holds obligations until resumed'
}

test_guard_queue_presence() (
  local home first second held_row mutation=''
  home=$(make_home queue-presence)
  export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
  # shellcheck source=/dev/null # The wake library is a separate lint root.
  . "$ROOT/bin/fm-wake-lib.sh"
  printf '1\nfixture pause\nfirst\nsecond\n' > "$FM_STATE_OVERRIDE/.pause-general"
  # Only a standing obligation can become due when its pause lifts.
  local task
  for task in first second held; do
    printf '1\n1\nblocked\n' > "$FM_STATE_OVERRIDE/.obligation-status-$task"
  done
  first=$'1\t1\tcheck\tobligation:status-first\teligible'
  second=$'1\t2\tcheck\tobligation:status-second\teligible'
  held_row=$'1\t3\tcheck\tobligation:status-held\theld'

  # Interleave a writer with the first row's pause lookup, then use the
  # production pause classifier. The trace also distinguishes presence from count.
  # shellcheck disable=SC2329 # Called by the sourced queue classifier.
  fm_task_notice_paused() {
    printf '%s\n' "$1" >> "$home/visited"
    if [ ! -e "$home/changed" ] && [ -n "$mutation" ]; then
      touch "$home/changed"
      case "$mutation" in
        append) printf '%s\n' "$held_row" >> "$FM_WAKE_QUEUE" ;;
        replace) printf '%s\n' "$second" > "$home/next"; mv "$home/next" "$FM_WAKE_QUEUE" ;;
      esac
    fi
    bash -c '. "$1/bin/fm-wake-lib.sh"; fm_task_notice_paused "$2"' _ "$ROOT" "$1"
  }

  printf '%s\n' "$first" "$second" "$held_row" > "$FM_WAKE_QUEUE"
  [ "$(fm_wake_actor_pending_count main)" = 2 ] || fail 'exact count lost an eligible row'
  : > "$home/visited"
  [ "$(fm_wake_actor_pending_presence main)" = 1 ] || fail 'eligible head not observed'
  [ "$(cat "$home/visited")" = first ] || fail 'guard classified beyond its first eligible row'
  printf '%s\n' 1 > "$home/claimed"
  : > "$home/visited"
  [ "$(fm_wake_actor_pending_presence main '' '' "$home/claimed")" = 1 ] || fail 'unclaimed eligible row not observed'
  [ "$(cat "$home/visited")" = second ] || fail 'presence classified a claimed row or went past its witness'
  printf '%s\n' 1 2 > "$home/claimed"
  [ "$(fm_wake_actor_pending_presence main '' '' "$home/claimed")" = 0 ] || fail 'claimed or held row woke the primary'
  printf '%s\n' 'malformed legacy row' >> "$FM_WAKE_QUEUE"
  [ "$(fm_wake_actor_pending_count main '' '' "$home/claimed")" = 1 ] || fail 'main lost responsibility for malformed rows'
  printf '%s\n' "$held_row" > "$FM_WAKE_QUEUE"
  if [ "$(fm_wake_actor_pending_presence main)" != 0 ]; then fail 'guard surfaced a fully held queue'; fi
  [ "$(cat "$FM_WAKE_QUEUE")" = "$held_row" ] || fail 'presence changed a held row'

  local query query_arg
  for query in fm_wake_actor_pending_count fm_wake_actor_pending_presence fm_wake_main_pending_reminder; do
    query_arg=main
    [ "$query" != fm_wake_main_pending_reminder ] || query_arg="$home/no-main-claims"
    for mutation in append replace; do
      rm -f -- "$home/changed"
      if [ "$mutation" = append ]; then
        printf '%s\n' "$first" > "$FM_WAKE_QUEUE"
      else
        printf '%s\n' "$held_row" > "$FM_WAKE_QUEUE"
      fi
      [ "$("$query" "$query_arg")" = 0 ] || fail "unexpected $query during $mutation"
      [ -e "$home/changed" ] || fail "writer did not run during $query"
      [ "$(fm_wake_actor_pending_count main)" = 1 ] || fail "wrong next count after $mutation"
      [ "$(fm_wake_actor_pending_presence main)" = 1 ] || fail "next poll missed the eligible row after $mutation"
    done
  done
  pass 'guard stops at a stable eligible row and preserves the two-pass verdict during queue changes'

  local handled_reply pending_reply
  handled_reply=$'1\t4\tcheck\tprocevent:remote-reply-fixture:7\tcheck: remote reply 7'
  pending_reply=$'1\t5\tcheck\tprocevent:remote-reply-fixture:8\tcheck: remote reply 8'
  mkdir -p "$FM_STATE_OVERRIDE/procevent-inbox"
  : > "$FM_STATE_OVERRIDE/procevent-inbox/remote-reply-fixture.7.handled"
  printf '%s\n' "$handled_reply" > "$FM_WAKE_QUEUE"
  [ "$(fm_wake_actor_pending_presence main)" = 0 ] || fail 'handled reply woke the primary'
  printf '%s\n' "$pending_reply" >> "$FM_WAKE_QUEUE"
  [ "$(fm_wake_actor_pending_presence main)" = 1 ] || fail 'handled reply hid a pending reply'
  [ "$(fm_wake_actor_pending_count main)" = 1 ] || fail 'count included the handled reply'
  [ "$(cat "$FM_WAKE_QUEUE")" = "$handled_reply"$'\n'"$pending_reply" ] || fail 'guard changed queued replies'
  pass 'guard leaves handled and pending remote replies for the drain in queue order'
)

if [ "${FM_TEST_ONLY:-}" = park-settlement ]; then
  test_settled_workers_are_not_parked_again
  test_old_park_receipts_share_the_machine_budget
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_declared_job_wait_parks_only_while_running ]; then
  test_declared_job_wait_parks_only_while_running
  exit
fi
if [ "${FM_TEST_ONLY:-}" = test_guard_queue_presence ] || [ "${FM_TEST_QUEUE_PRESENCE_ONLY:-0}" = 1 ]; then
  test_guard_queue_presence
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_alignment_refused_resume_waits_for_a_verdict ]; then
  test_alignment_refused_resume_waits_for_a_verdict
  exit $?
fi
if [ "${FM_TEST_ONLY:-}" = test_backlog_blocked_park_resumes_when_ready ]; then
  test_backlog_blocked_park_resumes_when_ready
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_codex_weekly_quota_parking ]; then
  test_codex_weekly_quota_parking
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_due_wakes_can_carry_informational_rows ]; then
  test_due_wakes_can_carry_informational_rows
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_codex_floor_notice_follows_transitions ]; then
  test_codex_floor_notice_follows_transitions
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_codex_weekly_floor_keeps_the_primary_quiet ]; then
  test_codex_weekly_floor_keeps_the_primary_quiet
  exit 0
fi
if [ "${FM_TEST_CAPTAIN_TASK_PAUSE_ONLY:-0}" = 1 ]; then
  test_captain_task_pause_holds_obligation
  exit 0
fi
test_captain_task_pause_holds_obligation
test_guard_queue_presence
test_record_lifecycle
test_admission_holds_without_touching_the_cap
test_backlog_blocked_park_resumes_when_ready
test_workers_checkpoint_before_parking
test_settled_workers_are_not_parked_again
test_old_park_receipts_share_the_machine_budget
test_declared_job_wait_parks_only_while_running
test_reviewed_idle_worker_parks_despite_open_activities
test_orphan_parked_record_is_retired_or_reported
test_exempt_admission_and_recovery
test_general_pause_reaches_registered_home
test_watcher_launches_only_exempt_deferred_work
test_watcher_probe_waits_for_a_replayable_deferral
test_lifting_resumes_only_pause_parked_workers
test_lifting_returns_finished_and_waiting_workers_to_their_own_state
test_lifting_releases_workers_it_cannot_resume
test_grant_resumes_only_ordered_task
test_a_failed_resume_does_not_starve_the_next_worker
test_alignment_refused_resume_waits_for_a_verdict
test_codex_weekly_quota_parking
test_codex_weekly_floor_keeps_the_primary_quiet
test_codex_floor_notice_follows_transitions
test_codex_floor_order_keeps_a_credit_reserve
test_due_wakes_can_carry_informational_rows
test_declared_wait_expiry_is_quiet_during_the_pause
test_obligation_reminders_wait_for_resume
test_queued_notices_wait_for_resume

# Another primary is a secondmate task here: the pause never holds its
# notices or admission, while an ordinary worker in the same home stays held.
test_another_primary_is_never_paused() {
  local home out rc
  home=$(make_home other-primary)
  FM_HOME="$home" bash "$PAUSE" on 'code red' >/dev/null || fail 'cannot pause'
  printf 'kind=secondmate\nwindow=fm-mate\n' > "$home/state/mate.meta"
  printf 'kind=ship\nwindow=test:fm-w1\n' > "$home/state/w1.meta"
  mkdir -p "$home/data/w1" && touch "$home/data/w1/brief.md"
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-mate"
  printf '1\n1\nblocked\n' > "$home/state/.obligation-status-w1"
  printf '1\t1\tcheck\tobligation:status-mate\tcheck: mate\n1\t2\tcheck\tobligation:status-w1\tcheck: w1\n' > "$home/state/.wake-queue"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_wake_print_presentable_notices "$FM_WAKE_QUEUE"
  ' _ "$ROOT") || fail 'cannot inspect queue'
  assert_contains "$out" 'obligation:status-mate' 'another primary keeps reaching this one during the pause'
  case "$out" in *obligation:status-w1*) fail 'an unrelated worker notice was presented during the pause' ;; esac
  rc=0; FM_HOME="$home" "$CAPACITY" --admit --task-brief "$home/data/w1/brief.md" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'an unrelated worker stays held'
  pass 'the general pause never holds another primary'
}

# Exemptions name the direction's work, which may be delegated to any home.
test_direction_exemptions_reach_every_home() {
  local home mate idle rc
  home=$(make_home direction-primary)
  mate=$(make_home direction-mate)
  idle=$(make_home direction-idle)
  for dir in "$mate" "$idle"; do
    mkdir -p "$dir/projects" "$dir/bin"; touch "$dir/AGENTS.md"
  done
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf 'idle\n' > "$idle/.fm-secondmate-home"
  printf -- '- mate - Ops (home: %s; scope: ops; projects: all; added 2026-12-12)\n- idle - Idle (home: %s; scope: ops; projects: all; added 2026-12-12)\n' \
    "$mate" "$idle" > "$home/data/secondmates.md"
  FM_HOME="$home" bash "$PAUSE" --home-only on 'code red' >/dev/null || fail 'cannot pause primary'
  # The other home started its own pause at another instant and missed a grant.
  printf '1\ncode red\n' > "$mate/state/.pause-general"
  FM_HOME="$home" bash "$PAUSE" --home-only on --also missed-root >/dev/null || fail 'cannot grant here'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" bash "$PAUSE" on >/dev/null || fail 'fleet retry failed'
  grep -qx missed-root "$mate/state/.pause-general" || fail 'a fleet retry did not converge a home that missed a grant'
  rm -f "$idle/state/.pause-general"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_ORDER_PAUSE_EPOCH="$(head -n 1 "$home/state/.pause-general")" \
    bash "$PAUSE" allow-task direction-root || fail 'direction grant failed'
  grep -qx direction-root "$home/state/.pause-general" || fail 'grant missing here'
  grep -qx direction-root "$mate/state/.pause-general" || fail 'a direction grant stayed in the primary home'
  [ ! -e "$idle/state/.pause-general" ] || fail 'a grant paused a running home'
  if command -v tasks-axi >/dev/null; then
    printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$mate/.tasks.toml"
    printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$mate/data/backlog.md"
    FM_HOME="$mate" bash "$ROOT/bin/fm-tasks-axi.sh" add direction-piece 'Direction piece' --delegated-from direction-root >/dev/null \
      || fail 'the receiving home refused the direction piece'
    rc=0; FM_HOME="$mate" bash "$ROOT/bin/fm-tasks-axi.sh" add unrelated-piece 'Unrelated' --delegated-from unrelated-root >/dev/null 2>&1 || rc=$?
    expect_code 75 "$rc" 'unrelated delegated work stays held'
  fi
  pass 'direction exemptions reach every paused home and leave running homes running'
}

# fm-on carries the direction's exemption with a piece delegated to a paused
# remote home that never received it, and carries nothing for unrelated work.
test_delegated_add_carries_direction_exemption() {
  local home mate ssh rc
  command -v tasks-axi >/dev/null || { printf 'skip: tasks-axi required\n'; return 0; }
  home=$(make_home carry-primary)
  mate=$(make_home carry-mate)
  for dir in "$home" "$mate"; do
    printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$dir/.tasks.toml"
    printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  done
  printf -- '- mate - Ops (host: test; root: %s; home: %s; scope: ops; projects: all; added 2026-12-12)\n' "$ROOT" "$mate" > "$home/data/secondmates.md"
  ssh="$home/fake-ssh"
  cat > "$ssh" <<'PY'
#!/usr/bin/env python3
import base64, os, sys
root, home, argv = [base64.b64decode(x).decode() for x in sys.argv[-3:]]
argv = argv.rstrip('\0').split('\0')
env = {k: v for k, v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_'))}
env.update(FM_HOME=home, FM_LIVE='0')
os.execve('/bin/bash', ['bash', root + '/bin/' + argv[0], *argv[1:]], env)
PY
  chmod 700 "$ssh"
  FM_HOME="$home" bash "$PAUSE" --home-only on 'code red' --also direction-root >/dev/null || fail 'cannot pause primary'
  printf '1\ncode red\n' > "$mate/state/.pause-general"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add direction-root 'Direction' >/dev/null || fail 'cannot add root'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add direction-child 'Child' --delegated-from direction-root >/dev/null || fail 'cannot add child'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add unrelated-root 'Unrelated' >/dev/null || fail 'cannot add unrelated'
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$ssh" FM_SSH_CONTROL=off \
    bash "$ROOT/bin/fm-on.sh" mate fm-tasks-axi.sh add direction-piece 'Piece' --delegated-from direction-child >/dev/null \
    || fail 'delegating the direction piece to a paused home failed'
  grep -qx direction-root "$mate/state/.pause-general" || fail 'the exemption did not travel with the piece'
  FM_HOME="$mate" bash "$ROOT/bin/fm-tasks-axi.sh" show direction-piece >/dev/null || fail 'the piece was not created'
  rc=0; FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$ssh" FM_SSH_CONTROL=off \
    bash "$ROOT/bin/fm-on.sh" mate fm-tasks-axi.sh add unrelated-piece 'Other' --delegated-from unrelated-root >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'unrelated delegated work stays held in the receiving home'
  [ "$(tail -n +3 "$mate/state/.pause-general")" = direction-root ] || fail 'unrelated work carried an exemption'
  pass 'a delegated piece carries its direction exemption to the receiving home'
}

test_another_primary_is_never_paused
test_direction_exemptions_reach_every_home
test_delegated_add_carries_direction_exemption
