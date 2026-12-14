#!/usr/bin/env bash
# The watcher's inactive-outcome stage (watcher_inactive_reconcile) starts
# bin/fm-inactive-reconcile.sh, whose scan evaluates at most once per
# FM_INACTIVE_RECONCILE_SECS in a main home. The watcher must not start that
# worker every poll only to learn the scan record is still fresh; it still
# starts it in a secondmate home (whose ledger pass runs every poll), under the
# scan's test clock, and for a setting the script rejects, so that error stays
# visible.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-inactive-cadence)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

# Ask the watcher whether its producer pass would start the inactive stage.
inactive_due() {  # <home> [interval] [scan clock] [scan budget]
  local home=$1
  FM_HOME="$home" FM_INACTIVE_RECONCILE_SECS="${2-}" FM_INACTIVE_RECONCILE_NOW="${3-}" \
    FM_INACTIVE_RECONCILE_BUDGET_SECS="${4-}" bash -c '
    [ -n "$FM_INACTIVE_RECONCILE_SECS" ] || unset FM_INACTIVE_RECONCILE_SECS
    [ -n "$FM_INACTIVE_RECONCILE_NOW" ] || unset FM_INACTIVE_RECONCILE_NOW
    [ -n "$FM_INACTIVE_RECONCILE_BUDGET_SECS" ] || unset FM_INACTIVE_RECONCILE_BUDGET_SECS
    . "$1/bin/fm-watch.sh"
    watcher_inactive_due
  ' _ "$ROOT"
}

test_inactive_stage_waits_for_its_scan_interval() {
  local home marker now
  home=$(make_home cadence)
  marker="$home/state/.inactive-outcome-reconcile"
  now=$(date +%s)

  inactive_due "$home" || fail 'a home with no scan record did not start the inactive stage'
  printf 'epoch=%s\ncursor=\n' "$now" > "$marker"
  inactive_due "$home" && fail 'the inactive stage started while its scan record was fresh'

  fm_touch_epoch "$((now - 1000))" "$marker"
  inactive_due "$home" || fail 'the inactive stage did not start once the default 900 s interval passed'
  inactive_due "$home" 1800 && fail 'the inactive stage started before its configured interval passed'
  inactive_due "$home" 30 || fail 'a setting the scan rejects did not start the stage to report it'
  inactive_due "$home" abc || fail 'a non-numeric setting did not start the stage to report it'
  inactive_due "$home" '' '' 31 || fail 'a scan budget the scan rejects did not start the stage to report it'
  inactive_due "$home" '' '' 20 || fail 'a valid scan budget held back a due scan'
  fm_touch_epoch "$now" "$marker"
  inactive_due "$home" '' '' 20 && fail 'a valid scan budget started the stage while its scan record was fresh'

  fm_touch_epoch "$now" "$marker"
  inactive_due "$home" '' "$((now + 5000))" || fail 'under the scan test clock the watcher did not leave the decision to the scan'
  printf 'mate\n' > "$home/.fm-secondmate-home"
  inactive_due "$home" || fail 'a secondmate home did not start its per-poll ledger pass'
  rm -f "$home/.fm-secondmate-home"
  mv "$marker" "$home/state/scan-record"
  ln -s "$home/state/scan-record" "$marker"
  inactive_due "$home" || fail 'a scan record that is not a regular file did not start the stage'
  pass 'watcher: the inactive stage starts only when its scan is due'
}

test_inactive_stage_waits_for_its_scan_interval
