#!/usr/bin/env bash
# The watcher's process-event and Lavish coverage stage (watcher_process_event_scan)
# is liveness repair, so it must not run back to back on unchanged inputs: it
# runs when a registration, the home's Lavish folder or the Lavish session store
# changed since the last scan, and otherwise only once FM_EVENTS_INTERVAL passed.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-events-cadence)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state/procevent" "$home/config" "$home/data" "$home/lavish-store"
  printf '%s\n' "$home"
}

# Ask the watcher whether its producer pass would start the coverage scan.
events_due() {  # <home> [interval]
  local home=$1
  FM_HOME="$home" FM_EVENTS_INTERVAL="${2-}" LAVISH_AXI_STATE_DIR="$home/lavish-store" bash -c '
    . "$1/bin/fm-watch.sh"
    watcher_events_due
  ' _ "$ROOT"
}

# Record a scan the way watcher_process_event_scan does before it runs.
mark_scanned() {  # <home>
  FM_HOME="$1" bash -c '. "$1/bin/fm-watch.sh"; watcher_events_mark' _ "$ROOT"
}

test_events_scan_runs_only_on_change_or_after_its_interval() {
  local home old now
  home=$(make_home cadence)
  now=$(date +%s)
  old=$((now - 3600))
  printf '{}\n' > "$home/lavish-store/state.json"
  printf 'adapter\n' > "$home/state/procevent/a.source"
  fm_touch_epoch "$old" "$home/lavish-store/state.json" "$home/state/procevent/a.source"

  events_due "$home" || fail 'a watcher with no scan record did not start the coverage scan'
  mark_scanned "$home"
  [ -e "$home/state/.events-scanned" ] || fail 'the coverage scan left no record of when it ran'
  events_due "$home" && fail 'the coverage scan ran again on unchanged inputs within its interval'

  printf 'adapter\n' > "$home/state/procevent/b.source"
  events_due "$home" || fail 'a new process-event registration did not start the coverage scan'
  fm_touch_epoch "$old" "$home/state/procevent/b.source"
  mark_scanned "$home"
  events_due "$home" && fail 'the coverage scan ran again after its inputs settled'

  printf '{"sessions":[]}\n' > "$home/lavish-store/state.json"
  events_due "$home" || fail 'a Lavish session store change did not start the coverage scan'
  fm_touch_epoch "$old" "$home/lavish-store/state.json"
  mark_scanned "$home"
  mkdir "$home/.lavish"
  events_due "$home" || fail 'a change in the home Lavish folder did not start the coverage scan'
  fm_touch_epoch "$old" "$home/.lavish"
  mark_scanned "$home"

  fm_touch_epoch "$((now - 120))" "$home/state/.events-scanned"
  events_due "$home" 300 && fail 'the coverage scan ran before its configured interval passed'
  events_due "$home" || fail 'the coverage scan did not run once its default interval passed'
  events_due "$home" 0 || fail 'an invalid interval did not fall back to the default'
  pass 'watcher: the coverage scan runs on a changed input or once its interval passes'
}

test_events_scan_runs_only_on_change_or_after_its_interval
