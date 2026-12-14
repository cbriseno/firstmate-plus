#!/usr/bin/env bash
# Regression: a task job runner is a subreaper on Linux. An orphaned
# descendant that exits while the job still runs must be reaped at once,
# not left defunct until the runner itself exits.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "$(uname -s)" = Linux ] || { printf 'SKIP: subreaper reaping is Linux-only\n'; exit 0; }
STATE=$(fm_test_tmproot fm-task-job-reap)/state
mkdir -p "$STATE/reap.jobs"
: > "$STATE/reap.meta"
job="$STATE/reap.jobs/orphans.json"
scope=0123456789abcdef0123456789abcdef
jq -n --arg cwd "$STATE" --arg scope "$scope" \
  '{kind:"worker",state:"starting",scope:$scope,cwd:$cwd,env:{},
    argv:["sh","-c","(sleep 0.2 &); (sleep 0.2 &); (sleep 0.2 &); exec sleep 3"]}' > "$job"
FM_TASK_JOB_SCOPE=$scope FM_WORKER_NICE=0 python3 "$ROOT/bin/fm-task-job.py" --run "$job" &
runner=$!
sleep 1.5
# shellcheck disable=SC2009 # ps reports each child's run state; pgrep cannot.
defunct=$(ps -o stat= --ppid "$runner" 2>/dev/null | grep -c '^Z' || true)
wait "$runner"
[ "$defunct" -eq 0 ] || fail "the job runner left $defunct orphaned descendants defunct"
[ "$(jq -r '.state' "$job")" = 'done' ] || fail "the job did not finish as done: $(cat "$job")"
pass 'a task job runner reaps orphaned descendants while its job runs'
