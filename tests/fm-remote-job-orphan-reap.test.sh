#!/usr/bin/env bash
# Behavior tests for remote job workers abandoned by a pruned code root.
#
# The leak this pins: a worker launched from a worktree's own bin/ outlives that
# worktree. Its restart supervisor sits above the serving child, so killing the
# recorded worker pid only makes the supervisor respawn, and nothing else ever
# stops it. Observed 2026-08-07 as 29 workers at ppid 1, 1-2 days old, each
# still appending to a log in a pruned no-mistakes gate worktree.
#
# Limit the reaper process scan to this fixture so the test never signals
# abandoned workers belonging to other tasks on the same machine.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-job-orphan-reap)
REAPER="$ROOT/bin/fm-remote-job-reap-orphans.sh"

TRACKED_PIDS=()
orphan_cleanup() {
  local pid
  for pid in "${TRACKED_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  fm_test_cleanup
}
trap orphan_cleanup EXIT

track() { TRACKED_PIDS+=("$1"); }

alive() { kill -0 "$1" 2>/dev/null; }

pgid_of() { ps -p "$1" -o pgid= 2>/dev/null | tr -d '[:space:]'; }

ppid_of() { ps -p "$1" -o ppid= 2>/dev/null | tr -d '[:space:]'; }

# Wait up to <seconds> for <pid> to exit; 0 when it did.
wait_gone() { # <pid> <seconds>
  local pid=$1 deadline=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    alive "$pid" || return 0
    sleep 0.1
  done
  ! alive "$pid"
}

# Wait for the serving child, not a transient setup subprocess.
wait_child() { # <pid> <seconds>
  local pid=$1 deadline=$(( $(date +%s) + $2 )) child
  while [ "$(date +%s)" -lt "$deadline" ]; do
    child=$(pgrep -P "$pid" -f "fm-remote-job-worker.sh --serve$" | head -n 1)
    if [ -n "$child" ]; then printf '%s\n' "$child"; return 0; fi
    sleep 0.1
  done
  return 1
}

# The launcher has exited and the worker has been adopted by a different
# process. A container or harness can install a subreaper at any depth.
wait_orphaned() { # <pid> <launcher> <seconds>
  local pid=$1 launcher=$2 deadline=$(( $(date +%s) + $3 )) parent
  while [ "$(date +%s)" -lt "$deadline" ]; do
    parent=$(ppid_of "$pid")
    if ! alive "$launcher" && [ -n "$parent" ] && [ "$parent" != "$launcher" ]; then return 0; fi
    sleep 0.1
  done
  return 1
}

# Restrict only the account-wide scan; all other ps calls inspect real processes.
mkdir -p "$TMP_ROOT/scan-bin"
cat > "$TMP_ROOT/scan-bin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -u ]; then
  /bin/ps "$@" | awk -v root="$FM_ORPHAN_FIXTURE_ROOT/" 'index($0, root)'
else
  exec /bin/ps "$@"
fi
SH
chmod +x "$TMP_ROOT/scan-bin/ps"
run_reaper() {
  PATH="$TMP_ROOT/scan-bin:$PATH" FM_ORPHAN_FIXTURE_ROOT="$TMP_ROOT" \
    FM_TEST_HOME_SCOPE="${REAP_FIXTURE_SCOPE:-$TMP_ROOT}" "$REAPER" "$@"
}

# --- a real worker fixture, launched exactly the way fm-on's Linux start does -

# build_remote_root <dir>: a minimal but genuine Firstmate code root carrying
# the real worker and job library.
build_remote_root() {
  local root=$1
  mkdir -p "$root/bin"
  cp "$ROOT/bin/fm-remote-job-lib.sh" "$ROOT/bin/fm-remote-job-worker.sh" "$root/bin/"
  chmod +x "$root/bin"/*.sh
  printf 'fixture\n' > "$root/AGENTS.md"
  git -C "$root" init -q -b main
  git -C "$root" config user.email test@example.com
  git -C "$root" config user.name Test
  git -C "$root" add AGENTS.md bin
  git -C "$root" commit -qm 'remote job fixture'
}

pid_is_numeric() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
}

# start_worker <remote-root> <account-home> <state-root>: start the worker
# through the shared library start path and echo the supervisor pid.
start_worker() {
  local root=$1 account_home=$2 state_root=$3 pid deadline
  pid=$(
    sh -c 'printf "%s\n" "$PPID"' > "$TMP_ROOT/launcher.pid"
    export FM_REMOTE_JOB_STATE_ROOT="$state_root"
    export FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux
    export FM_REMOTE_JOB_ORPHAN_GRACE_SECONDS=1
    # Production libraries are linted independently by fm-lint.sh.
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-remote-job-lib.sh"
    fm_remote_job_start_linux_worker "$root" "$account_home" >&2 || exit 1
    deadline=$(( $(date +%s) + 10 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
      pid=$(pgrep -f "^/bin/bash $root/bin/fm-remote-job-worker.sh\$" | head -n 1)
      if pid_is_numeric "$pid"; then
        printf '%s\n' "$pid"
        exit 0
      fi
      sleep 0.1
    done
    exit 1
  ) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$pid"
}

CASE1="$TMP_ROOT/case1"
mkdir -p "$CASE1/account"
build_remote_root "$CASE1/remote-root"
WORKER=$(start_worker "$CASE1/remote-root" "$CASE1/account" "$CASE1/remote-jobs") ||
  fail "could not start the fixture remote job worker"
track "$WORKER"
SERVE=$(wait_child "$WORKER" 10) || fail "the fixture worker never started its serving child"

[ "$(pgid_of "$WORKER")" = "$WORKER" ] ||
  fail "the started worker is not its own process group leader, so its tree cannot be signalled as one group"
[ "$(pgid_of "$SERVE")" = "$WORKER" ] ||
  fail "the serving child is outside the worker's process group"
pass "the Linux start path puts the whole worker tree in its own process group"

wait_orphaned "$WORKER" "$(cat "$TMP_ROOT/launcher.pid")" 5 ||
  fail "the fixture worker is not orphaned to init, so this case does not reproduce the leak"

# Removing only the isolated state must stop the serving child and supervisor
# while the code root remains available.
rm -rf -- "$CASE1/remote-jobs"
wait_gone "$WORKER" 20 || fail "the supervisor survived its state root being removed"
wait_gone "$SERVE" 20 || fail "the serving child survived its state root being removed"
[ -d "$CASE1/remote-root" ] || fail "the code root disappeared during the state test"
[ ! -e "$CASE1/remote-jobs" ] || fail "the worker recreated the removed state"
pass "removing isolated state stops the worker tree without recreating it"

# An independently removed account queue has the same lifecycle boundary.
CASE_QUEUE="$TMP_ROOT/case-queue"
mkdir -p "$CASE_QUEUE/account"
build_remote_root "$CASE_QUEUE/remote-root"
QUEUE_WORKER=$(start_worker "$CASE_QUEUE/remote-root" "$CASE_QUEUE/account" "$CASE_QUEUE/remote-jobs") ||
  fail "could not start the queue fixture worker"
track "$QUEUE_WORKER"
QUEUE_SERVE=$(wait_child "$QUEUE_WORKER" 10) || fail "the queue fixture has no serving child"
rm -rf -- "$CASE_QUEUE/remote-jobs/jobs"
wait_gone "$QUEUE_WORKER" 20 || fail "the supervisor survived its queue being removed"
wait_gone "$QUEUE_SERVE" 20 || fail "the serving child survived its queue being removed"
[ ! -e "$CASE_QUEUE/remote-jobs/jobs" ] || fail "the worker recreated the removed queue"
pass "removing the account queue stops the worker tree"

# Darwin runs the serving worker directly under launchd.
CASE_DARWIN="$TMP_ROOT/case-darwin"
mkdir -p "$CASE_DARWIN/account"
build_remote_root "$CASE_DARWIN/remote-root"
HOME="$CASE_DARWIN/account" FM_ROOT_OVERRIDE="$CASE_DARWIN/remote-root" \
  FM_REMOTE_JOB_STATE_ROOT="$CASE_DARWIN/remote-jobs" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Darwin \
  FM_REMOTE_JOB_ORPHAN_GRACE_SECONDS=1 "$CASE_DARWIN/remote-root/bin/fm-remote-job-worker.sh" \
  > "$CASE_DARWIN/worker.log" 2>&1 &
DARWIN_WORKER=$!
track "$DARWIN_WORKER"
for ((i=0; i<200; i++)); do
  [ -f "$CASE_DARWIN/remote-jobs/worker.ready" ] && break
  sleep 0.1
done
[ -f "$CASE_DARWIN/remote-jobs/worker.ready" ] || fail "Darwin worker never became ready"
rm -rf -- "$CASE_DARWIN/remote-jobs"
wait_gone "$DARWIN_WORKER" 20 || fail "Darwin worker survived state removal"
wait "$DARWIN_WORKER" || fail "Darwin worker did not exit successfully"
[ ! -e "$CASE_DARWIN/remote-jobs" ] || fail "Darwin worker recreated the state"
pass "Darwin serving worker exits successfully when its state is removed"

# A removed code root remains an independent lifecycle boundary.
CASE_CODE="$TMP_ROOT/case-code"
mkdir -p "$CASE_CODE/account"
build_remote_root "$CASE_CODE/remote-root"
CODE_WORKER=$(start_worker "$CASE_CODE/remote-root" "$CASE_CODE/account" "$CASE_CODE/remote-jobs") ||
  fail "could not start the code fixture worker"
track "$CODE_WORKER"
CODE_SERVE=$(wait_child "$CODE_WORKER" 10) || fail "the code fixture has no serving child"
out=$(run_reaper 2>&1) || fail "the reaper failed against a live code root: $out"
assert_not_contains "$out" "$CODE_WORKER" "the reaper reported a worker whose code root still exists"
rm -rf -- "$CASE_CODE/remote-root"
wait_gone "$CODE_WORKER" 60 || fail "the worker survived its code root being pruned"
wait_gone "$CODE_SERVE" 60 || fail "a serving child outlived the abandoned supervisor"
pass "a worker stops its whole tree once its code root is pruned"

# --- the belt-and-suspenders sweep over already-orphaned workers -------------
#
# A current worker stops itself, so the sweep is exercised against a stand-in
# that presents the same command line from a pruned root without that
# self-termination - the shape of every worker started before it shipped.

CASE2="$TMP_ROOT/case2"
mkdir -p "$CASE2/remote-root/bin"
cat > "$CASE2/remote-root/bin/fm-remote-job-worker.sh" <<'SH'
#!/bin/bash
# Stand-in for a worker predating self-termination: a supervisor that always
# respawns its serving child and never inspects its own code root.
set -u
if [ "${1:-}" = --serve ]; then
  while :; do sleep 0.2; done
fi
while :; do
  "$0" --serve &
  wait $! 2>/dev/null
  sleep 0.2
done
SH
chmod +x "$CASE2/remote-root/bin/fm-remote-job-worker.sh"
printf 'fixture\n' > "$CASE2/remote-root/AGENTS.md"

set -m
"$CASE2/remote-root/bin/fm-remote-job-worker.sh" >/dev/null 2>&1 &
STALE=$!
set +m
track "$STALE"
STALE_SERVE=$(wait_child "$STALE" 10) || fail "the stand-in worker never started its serving child"

rm -rf "$CASE2/remote-root"

out=$(REAP_FIXTURE_SCOPE="$CASE1" run_reaper --dry-run 2>&1) || fail "the confined reaper failed: $out"
assert_not_contains "$out" "$STALE" "the reaper selected an abandoned worker outside its fixture scope"
alive "$STALE" || fail "a fixture reaper stopped an outside worker"
pass "an abandoned worker outside a disposable scope is ineligible for reaping"

out=$(run_reaper --dry-run 2>&1) || fail "the reaper dry run failed: $out"
assert_contains "$out" "$STALE" "the dry run did not report the abandoned worker"
assert_contains "$out" "would reap" "the dry run did not mark its report as a preview"
alive "$STALE" || fail "the dry run stopped the abandoned worker instead of only reporting it"
pass "a dry run reports the abandoned worker and signals nothing"

out=$(run_reaper 2>&1) || fail "the reaper failed: $out"
assert_contains "$out" "$STALE" "the reaper did not report stopping the abandoned worker"
wait_gone "$STALE" 20 || fail "the abandoned worker survived the reaper"
wait_gone "$STALE_SERVE" 20 || fail "the abandoned worker's serving child survived the reaper"
pass "the reaper stops an abandoned worker's whole tree"

out=$(run_reaper 2>&1) || fail "a repeat reaper run failed: $out"
assert_not_contains "$out" "$STALE" "the reaper reported an already-stopped worker"
pass "the reaper is idempotent"
