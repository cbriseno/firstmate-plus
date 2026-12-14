#!/usr/bin/env bash
# Wait for a deferred allocation outside the watcher, then retry dispatch.
# Usage: fm-autodispatch-retry.sh <task-id> <home> <state> <config> [order-revision]
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
task=${1:?task id required}; FM_HOME=${2:?home required}; STATE=${3:?state required}; CONFIG=${4:?config required}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
marker="$STATE/.autodispatch-lock-$task"
held=
trap '[ -z "$held" ] || fm_lock_release "$held"' EXIT
if [ -z "${5:-}" ] && [ -e "$FM_HOME/data/work-structure.json" ]; then
  # A saved pre-upgrade waiter has no selection revision. Its queued row
  # returns to the watcher to be selected in the current work order.
  rm -f -- "$marker"
  exit $?
fi
while [ -f "$marker" ]; do
  lock=
  IFS= read -r lock < "$marker" || true
  if [ -n "$lock" ] && [ -d "${lock%/*}" ]; then
    if ! fm_lock_acquire_wait "$lock"; then
      out='error: allocation lock unavailable'
      rc=1
      break
    fi
    held=$lock
    fm_lock_release "$held" || exit 1
    held=
  fi
  [ -f "$marker" ] || exit 0
  rc=0
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_WORK_DISPATCH_ORDER="${5:-}" \
    bash "$SCRIPT_DIR/fm-autodispatch.sh" "$task" 2>&1 </dev/null) || rc=$?
  [ "$rc" = 76 ] || break
done
[ -f "$marker" ] || exit 0
case ${rc:-3} in
  0|75) printf '%s\n' "$out"; rm -f -- "$marker"; exit 0 ;;
  77|78) rm -f -- "$marker"; exit 0 ;;  # Paused or superseded: the watcher selects again.
  3) # Keep the dispatcher's own reason: the primary decides from it, not from a bare refusal.
     reason=$(printf '%s\n' "${out:-}" | sed -n 's/^not auto-launchable: //p' | tail -n 1)
     out="not auto-launchable after waiting for allocation: ${reason:-no reason reported}" ;;
esac
# As in the watcher's own launch, a failed launch is an internal dispatch wait
# retried on its schedule, and a refusal the dispatcher recorded as a wait
# keeps that wait. A permanent failure here held a task until the primary
# relaunched it by hand, even after a full worktree pool had room again.
if [ "${rc:-3}" != 3 ] && ! fm_dispatch_wait_auto_failure "$task" "$rc" "${out:-}"; then
  rc=3
fi
if [ "${rc:-3}" != 3 ] || fm_dispatch_wait_read "$task"; then
  rm -f -- "$marker"
  fm_dispatch_wait_publish "$task" >/dev/null || true
  exit 1
fi
printf '%s\n' "${out:-automatic dispatch failed}" | python3 "$SCRIPT_DIR/fm-redact-log.py" | tail -n 1 | cut -c1-300 > "$STATE/.autodispatch-failed-$task"
rm -f -- "$marker"
fm_wake_append check "autodispatch-failed-$task" "check: automatic launch of ready task $task failed: $(cat "$STATE/.autodispatch-failed-$task"); dispatch it manually" || true
exit 1
