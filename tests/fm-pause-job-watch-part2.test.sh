#!/usr/bin/env bash
# Real runner attempts exercise queueing, admission, progress and wake revalidation.
set -u
# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# Used by make_case in watch-triage-helpers.sh.
# shellcheck disable=SC2034
TMP_ROOT=$(fm_test_tmproot fm-pause-job-watch)
dir=$(make_case test-stall)
state="$dir/state"
repo="$dir/worker copy"
locks="$dir/locks"
run_pid='' holder='' watch_pid='' stopped_pid=''
mkdir -p "$repo/bin" "$repo/tests" "$locks" "$dir/data" "$dir/config" "$dir/tmp"
fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure test-stall fixture'
printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
cat > "$repo/tests/probe.test.sh" <<'SH'
#!/usr/bin/env bash
echo 'work started'
while [ ! -f "$LAB_STALL" ]; do
  echo 'work advanced'
  sleep 0.15
done
sleep 600 | read -r unused
SH
cat > "$dir/fakebin/getconf" <<'SH'
#!/usr/bin/env bash
echo 2
SH
chmod +x "$dir/fakebin/getconf"
export PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config"
export FM_DATA_OVERRIDE="$dir/data" FM_TEST_LOCK_DIR="$locks" TMPDIR="$dir/tmp" LAB_STALL="$dir/stall"
export FM_LIVE=0 FM_TEST_REMOTE=0 FM_TEST_SKIP_HOST_LOCK=0 FM_LOAD_SCALE_SAMPLE='1 2'
export FM_TEST_STALL_SECS=4 FM_TEST_STALL_POLL_SECS=1 TZ=UTC0
unset FM_TEST_SLOT_TOKEN FM_TEST_OWNER FM_TEST_PUBLISH FM_LOAD_ROOT_TASK
trap '
  if [ -n "$watch_pid" ]; then reap "$watch_pid"; fi
  if [ -n "$stopped_pid" ]; then kill -CONT "$stopped_pid" 2>/dev/null || true; fi
  if [ -n "$run_pid" ] && [ -x "$repo/bin/fm-test-run.sh" ]; then
    "$repo/bin/fm-test-run.sh" --cancel >&2
    wait "$run_pid" 2>/dev/null || true
  fi
  if [ -n "$holder" ]; then kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; fi
  fm_test_cleanup
' EXIT
python3 - "$locks" "$dir/granted" <<'PY' &
import fcntl, os, pathlib, signal, sys
with (pathlib.Path(sys.argv[1]) / f"firstmate-test-{os.getuid()}-1.lock").open("w") as slot:
  fcntl.flock(slot, fcntl.LOCK_EX)
  pathlib.Path(sys.argv[2]).touch()
  signal.pause()
PY
holder=$!
for ((i=0; i<100; i++)); do [ ! -e "$dir/granted" ] || break; sleep 0.1; done
[ -e "$dir/granted" ] || fail 'fixture failed to reserve the only test slot'
TZ=MST7 "$repo/bin/fm-test-run.sh" --per-script-timeout-secs 420 tests/probe.test.sh > "$dir/runner.log" 2>&1 &
run_pid=$!
for ((i=0; i<200; i++)); do
  grep -q 'waiting for host test slots' "$dir/runner.log" 2>/dev/null && break
  sleep 0.1
done
grep -q 'waiting for host test slots' "$dir/runner.log" || fail 'runner never queued'
printf 'window=test:fm-stall\nkind=ship\nharness=claude\nbackend=tmux\nworktree=%s\n' "$repo" > "$state/stall.meta"
mkdir "$state/stall.jobs"
printf '{"state":"running","pid":%s}\n' "$run_pid" > "$state/stall.jobs/lab.json"
printf 'paused [at=%s]: [wait-job=lab] reviewing test result until 2099-01-01T00:00Z\n' "$(date +%s)" > "$state/stall.status"
prime_status_seen "$state" "$state/stall.status"
printf 'waiting on the test\n' > "$dir/pane.txt"
export FM_FAKE_TMUX_WINDOW=test:fm-stall FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
export FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · stall'
export FM_WATCH_HANDLING_SUCCESSOR=1 FM_PAUSE_RESURFACE_SECS=999 FM_BUDGETS=0
start_watcher() {
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out" env
  watch_pid=$!
}
quiet_poll() {
  wait_poll_cycle "$state" "$watch_pid" 800 || {
    cat "$dir/watch.out" >&2
    fail 'watcher did not complete a quiet poll'
  }
}
# Upgrade with an undelivered legacy row in the queue while a real runner
# still owns the checkout. The row contains no attempt identity or verdict.
printf '%s\t1\tcheck\ttest-run-stall:stall:%s\tcheck: ask stall to inspect a silent test\n' \
  "$(date +%s)" "$run_pid" > "$state/.wake-queue"
FM_STATE_OVERRIDE="$state" "$DRAIN" >"$dir/legacy.out" 2>"$dir/legacy.err" ||
  fail 'cannot drain pre-upgrade test notice'
if grep -q 'ask stall to inspect' "$dir/legacy.out" "$state/.wake-queue" 2>/dev/null; then
  fail 'the pre-upgrade notice remained deliverable'
fi
pass 'upgrade retires the previous silence-only notice while its runner is live'
sleep 5
start_watcher
quiet_poll
if grep -Eq 'FM_TEST_BEGIN|test-run-stall:' "$dir/runner.log" "$state/.wake-queue" 2>/dev/null; then
  fail 'queue time was treated as a stalled executing test'
fi
pass 'a real test-slot wait stays quiet after the no-output threshold'
kill "$holder"; wait "$holder" 2>/dev/null || true; holder=
for ((i=0; i<600; i++)); do
  grep -q 'work advanced' "$dir/runner.log" 2>/dev/null && break
  kill -0 "$run_pid" 2>/dev/null || break
  sleep 0.1
done
grep -q 'work advanced' "$dir/runner.log" || { cat "$dir/runner.log" >&2; fail 'runner never started the suite'; }
sleep 5
quiet_poll
if grep -q 'test-run-stall:' "$state/.wake-queue" 2>/dev/null; then
  fail 'active output was treated as stalled'
fi
pass 'a slow real suite producing output stays quiet'
touch "$LAB_STALL"
sleep 5
quiet_poll
if grep -q 'test-run-stall:' "$state/.wake-queue" 2>/dev/null; then
  fail 'a live sleeping suite was treated as requiring intervention'
fi
pass 'local silence alone stays quiet'
receipt=$(find "$dir/tmp" -name 'out.0.pid' -print)
stopped_pid=$(cat "$receipt")
kill -STOP "$stopped_pid" || fail 'cannot stop the fixture suite'
for ((i=0; i<800; i++)); do
  grep -q 'test-run-stall:' "$state/.wake-queue" 2>/dev/null && break
  kill -0 "$watch_pid" 2>/dev/null || break
  sleep 0.1
done
[ "$(grep -c 'test-run-stall:' "$state/.wake-queue" 2>/dev/null)" = 1 ] ||
  fail 'expected one actionable stall in the watcher queue'
wait_for_exit "$watch_pid" 800 || fail 'watcher did not surface the queued stall'
watch_pid=
kill -0 "$run_pid" 2>/dev/null || fail 'runner ended before being diagnosed'
notice=$(awk -F '\t' '$4 ~ /^test-run-stall:/ { print $5 }' "$state/.wake-queue" 2>/dev/null)
assert_contains "$notice" "stall: test runner PID $run_pid" 'live silent run did not yield an actionable notice with its task'
assert_contains "$notice" 'local suite process is stopped' 'the notice does not state the observed condition'
[[ $notice != *'ask stall'* ]] || fail 'the notice delegates silence inspection to the worker'
assert_contains "$(cat "$dir/watch.out")" "check:" 'the stalled run did not wake the watcher'
assert_contains "$notice" 'probe.test.sh' 'the notice does not name the silent suite'
pass 'watcher publishes an actionable notice for a stopped suite'
ack_stopped_cycle "$state" || fail 'cannot acknowledge the stall notice'
start_watcher
quiet_poll
if grep -q 'test-run-stall:' "$state/.wake-queue" 2>/dev/null; then
  fail 'watcher re-raised the same stall after acknowledgement and rearm'
fi
kill -CONT "$stopped_pid"; stopped_pid=
"$repo/bin/fm-test-run.sh" --cancel > "$dir/cancel.log" || fail 'runner cancel failed'
assert_contains "$(cat "$dir/cancel.log")" 'cancelled 1 run(s)' 'scoped cancellation did not reach the run'
wait "$run_pid" 2>/dev/null && fail 'cancelled runner exited successfully'
run_pid=
pass 'the stall notice survives watcher rearm without duplication and scoped cancellation still works'

# Start the remote case with its own watcher history. A prior local delivery
# can otherwise send the successor through the rearm path during setup.
reap "$watch_pid"; watch_pid=
remote_case=$(make_case test-remote-stall)
cp "$state/stall.meta" "$state/stall.status" "$remote_case/state/"
state="$remote_case/state"
export FM_STATE_OVERRIDE="$state"
mkdir "$state/stall.jobs"
prime_status_seen "$state" "$state/stall.status"
cp "$ROOT/bin/fm-test-remote.sh" "$repo/bin/"
mkdir -p "$dir/remote-home/fm-test-remote/.slots"
printf 'fixture@remote\n' > "$dir/config/test-remote"
export LAB_REMOTE_HOME="$dir/remote-home" LAB_TRANSPORT_LOST="$dir/transport-lost"
export LAB_REMOTE_STARTED="$dir/remote-started" LAB_REMOTE_FINISH="$dir/remote-finish"
cat > "$dir/fakebin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ "$#" -gt 2 ]; do shift; done
case "$2" in
  *FM_TEST_PHASE*)
    held=$(mktemp) || exit 1
    HOME="$LAB_REMOTE_HOME" bash -c "$2" > "$held" 2> >(
      while IFS= read -r line; do
        if [[ $line == 'FM_TEST_PHASE '* ]] && [ -e "$LAB_TRANSPORT_LOST" ]; then
          continue
        fi
        printf '%s\n' "$line" >&2
      done
    )
    rc=$?
    cat "$held"
    rm -f -- "$held"
    exit "$rc" ;;
  *) HOME="$LAB_REMOTE_HOME" exec bash -c "$2" ;;
esac
SSH
chmod +x "$dir/fakebin/ssh"
cat > "$repo/tests/remote-probe.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - buffered verdict"
touch "$LAB_REMOTE_STARTED"
while [ ! -e "$LAB_REMOTE_FINISH" ]; do sleep 0.1; done
SH
git -C "$repo" init -q || fail 'cannot initialize the remote fixture checkout'
git -C "$repo" add bin tests
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm fixture ||
  fail 'cannot commit the remote fixture'
python3 - "$LAB_REMOTE_HOME/fm-test-remote/.slots" "$dir/remote-granted" <<'PY' &
import fcntl, os, pathlib, signal, sys
folder = pathlib.Path(sys.argv[1])
slots = [(folder / str(index)).open("w") for index in range(os.cpu_count() or 1)]
for slot in slots:
    fcntl.flock(slot, fcntl.LOCK_EX)
pathlib.Path(sys.argv[2]).touch()
signal.pause()
PY
holder=$!
for ((i=0; i<200; i++)); do [ ! -e "$dir/remote-granted" ] || break; sleep 0.1; done
[ -e "$dir/remote-granted" ] || fail 'cannot reserve remote admission slots'
start_remote() {
  FM_TEST_REMOTE=1 "$repo/bin/fm-test-run.sh" --per-script-timeout-secs 420 tests/remote-probe.test.sh \
    > "$dir/remote.log" 2>&1 &
  run_pid=$!
  printf '{"state":"running","pid":%s}\n' "$run_pid" > "$state/stall.jobs/lab.json"
}
wait_remote_phase() {
  local expect=$1 i
  for ((i=0; i<600; i++)); do
    phase_file=$(find "$dir/tmp" -name 'out.0.remote-phase' -print)
    if [ -n "$phase_file" ] && grep -qx "$expect" "$phase_file" 2>/dev/null; then return 0; fi
    kill -0 "$run_pid" 2>/dev/null || break
    sleep 0.1
  done
  cat "$dir/remote.log" >&2
  fail "remote runner never reported $expect"
}
expect_no_test_notice() {
  local actionable
  actionable=$(python3 -B "$ROOT/bin/fm_test_progress.py" "$state" "$locks" "$FM_TEST_STALL_SECS") ||
    fail 'test attempt probe failed'
  if [ -n "$actionable" ] || grep -q 'test-run-stall:' "$state/.wake-queue" 2>/dev/null; then
    printf '%s\n' "$actionable" >&2
    fail "$1"
  fi
}

# The old remote runner had the same SSH PID and capture but no phase file.
# Suppress the control channel while replaying those retained records.
touch "$LAB_TRANSPORT_LOST"
start_remote
wait_remote_phase connecting
receipt="${phase_file%.remote-phase}.pid"
for ((i=0; i<600; i++)); do [ ! -s "$receipt" ] || break; sleep 0.1; done
[ -s "$receipt" ] || fail 'legacy remote fixture never registered its SSH wrapper'
mv "$phase_file" "$dir/saved-phase"
printf '%s\t1\tcheck\ttest-run-stall:stall:%s\tcheck: ask stall to inspect a remote test\n' \
  "$(date +%s)" "$run_pid" > "$state/.wake-queue"
FM_STATE_OVERRIDE="$state" "$DRAIN" >"$dir/remote-legacy.out" 2>"$dir/remote-legacy.err" ||
  fail 'cannot drain pre-upgrade remote notice'
if grep -q 'ask stall to inspect' "$dir/remote-legacy.out" "$state/.wake-queue" 2>/dev/null; then
  fail 'the pre-upgrade SSH notice remained deliverable'
fi
sleep 5
[ ! -e "$phase_file" ] || fail 'legacy fixture unexpectedly received phase evidence'
expect_no_test_notice 'a legacy remote wrapper in queue requested intervention'
rm -f -- "$LAB_TRANSPORT_LOST" "$dir/saved-phase"
wait_remote_phase queued
sleep 11
[ ! -e "$LAB_REMOTE_STARTED" ] || fail 'the remote suite ran before admission'
expect_no_test_notice 'verified remote queue time requested intervention'
kill "$holder"; wait "$holder" 2>/dev/null || true; holder=
wait_remote_phase admitted
sleep 11
[ -e "$LAB_REMOTE_STARTED" ] || fail 'the admitted remote suite did not start'
if grep -q 'buffered verdict' "$dir/remote.log" "${phase_file%-phase}"; then
  fail 'the fixture did not withhold the remote suite output'
fi
expect_no_test_notice 'an admitted remote suite with buffered output requested intervention'
touch "$LAB_REMOTE_FINISH"
wait "$run_pid" || { cat "$dir/remote.log" >&2; fail 'buffered remote suite failed'; }
run_pid=
assert_contains "$(cat "$dir/remote.log")" 'ok - buffered verdict' 'the runner did not replay the remote verdict'
expect_no_test_notice 'a successful buffered suite left an actionable notice'
pass 'legacy SSH records, remote queueing and remote success with withheld output stay quiet'

rm -f -- "$LAB_REMOTE_STARTED" "$LAB_REMOTE_FINISH"
start_remote
wait_remote_phase admitted
touch "$LAB_TRANSPORT_LOST"
start_watcher
for ((i=0; i<800; i++)); do
  grep -q 'remote admitted attempt lost verification' "$state/.wake-queue" 2>/dev/null && break
  kill -0 "$watch_pid" 2>/dev/null || break
  sleep 0.1
done
[ "$(grep -c 'test-run-stall:' "$state/.wake-queue" 2>/dev/null)" = 1 ] ||
  fail 'lost remote verification did not queue exactly one intervention'
wait_for_exit "$watch_pid" 800 || fail 'watcher did not surface the remote intervention'
watch_pid=
if [ ! -e "$LAB_REMOTE_STARTED" ] || ! kill -0 "$run_pid" 2>/dev/null; then
  fail 'verification-loss fixture was not still running remotely'
fi
touch "$LAB_REMOTE_FINISH"
wait "$run_pid" || { cat "$dir/remote.log" >&2; fail 'remote attempt did not finish'; }
run_pid=
FM_STATE_OVERRIDE="$state" "$DRAIN" >"$dir/finished.out" 2>"$dir/finished.err" ||
  fail 'cannot drain completed test intervention'
if grep -Eq 'test-run-stall:|lost verification' "$dir/finished.out" "$state/.wake-queue" 2>/dev/null; then
  fail 'an attempt finished before delivery but its intervention survived'
fi
pass 'lost remote verification produces one intervention and completion before delivery retires it'
