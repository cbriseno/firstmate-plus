#!/usr/bin/env bash
# Exercise the guarded lab cycle against the running Herdr installation.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_HERDR_LAB_LIVE herdr jq

fleet_session=${FM_HERDR_LAB_LIVE_FLEET_SESSION:-}
[ -n "$fleet_session" ] || fail 'Set FM_HERDR_LAB_LIVE_FLEET_SESSION to the verified Herdr backend session of the calling home'

# The runner clears the caller's Herdr environment. Give the verified name
# only to the helper so it can protect the fleet while targeting the lab.
HERDR_LAB_HELPER=$ROOT/bin/fm-herdr-lab.sh
lab_helper() {
  HERDR_SESSION="$fleet_session" "$HERDR_LAB_HELPER" "$@"
}

export FM_HERDR_LAB_STATE_DIR
HERDR_LAB_SESSION=$(lab_helper name fm-herdr-lab-live)
FM_HERDR_LAB_STATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-herdr-lab-live.XXXXXX")
tripwire="$FM_HERDR_LAB_STATE_DIR/$HERDR_LAB_SESSION.fleet-state.json"
version=unknown
cleanup() {
  local status=$?
  trap - EXIT
  if [ -f "$tripwire" ]; then
    lab_helper teardown "$HERDR_LAB_SESSION" || status=1
  fi
  if [ -f "$tripwire" ]; then
    printf 'Herdr %s: retained the lab ownership record at %s\n' "$version" "$tripwire" >&2
  else
    rmdir "$FM_HERDR_LAB_STATE_DIR" || status=1
  fi
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lab_helper provision "$HERDR_LAB_SESSION"
status_json=$(lab_helper run "$HERDR_LAB_SESSION" status --json)
version=$(printf '%s' "$status_json" | jq -er 'select(.server.running == true) | .client.version')
jq -e --arg fleet "$fleet_session" '.name == $fleet' "$tripwire" >/dev/null
sessions=$(lab_helper run "$HERDR_LAB_SESSION" session list --json)
default_running=$(printf '%s' "$sessions" | jq -r '
  [.sessions[] | select(.name == "default")] | if length == 1 then .[0].running else "absent" end
')
lab_helper teardown "$HERDR_LAB_SESSION"
sessions=$(lab_helper run "$HERDR_LAB_SESSION" session list --json)
printf '%s' "$sessions" | jq -e --arg name "$HERDR_LAB_SESSION" '
  .sessions | all(.[]; .name != $name)
' >/dev/null
pass "Herdr $version: isolated named lab was removed and the fleet $fleet_session stayed unchanged (default running: $default_running)"
