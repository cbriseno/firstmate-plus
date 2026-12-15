#!/usr/bin/env bash
# Read a ship's current wait for the integration clock and queued notices.
# Only the work owner can say whether a transferred captain call is still held.
set -u
dir=$(cd "$(dirname "$0")" && pwd) || exit 1
# shellcheck source=bin/fm-classify-lib.sh
. "$dir/fm-classify-lib.sh"

status=$1.status
parked=$1.parked
meta=$1.meta
line='' verb='' key='' current='' saved='' reviewed='' inventory=''
if [ -f "$status" ] && [ ! -L "$status" ]; then
  status_declared_wait_line "$status" line
  if until_epoch=$(status_paused_until "$line") && [ -n "$until_epoch" ]; then
    printf 'until %s\n' "$until_epoch"
  fi
fi
[ -f "$parked" ] && [ ! -L "$parked" ] && [ ! -L "$meta" ] || exit 0
# shellcheck source=bin/fm-backend.sh
. "$dir/fm-backend.sh"
fm_task_parking_confirmed "$parked" || exit 0
fm_meta_get "$meta" spawn_gen current
fm_meta_get "$parked" spawn_gen saved
[ -z "$current" ] || [ "$current" = "$saved" ] || exit 0
declaration=$(fm_backend_meta_exact_value "$parked" park_wait) || exit 0
status_line_verb "$declaration" verb
[ "$verb" = needs-decision ] || exit 0
_fm_decision_key "$declaration" default key || exit 0
case "$(status_key_closing_verb "$status" "$key" "$declaration")" in
  needs-decision) printf 'decision\n' ;;
  "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}")
    fm_meta_get "$meta" decisions_reviewed reviewed
    fm_meta_get "$meta" decision_keys inventory
    if [ "$reviewed" = 1 ] && [ -n "$inventory" ]; then
      printf 'transferred %s\n' "$inventory"
    fi ;;
esac
