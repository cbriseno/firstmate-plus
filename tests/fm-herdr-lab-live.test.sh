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

fleet_snapshot() (
  # shellcheck source=/dev/null # Same lifecycle owner as the helper above.
  . "$HERDR_LAB_HELPER"
  local view
  view=$(fm_herdr_lab_session_list "$HERDR_LAB_SESSION") || exit 1
  fm_herdr_lab_fleet_state "$HERDR_LAB_SESSION" "$view" "$fleet_session"
)
before=$(fleet_snapshot) || fail 'no fresh observation of the caller fleet'
if [ -n "${FM_HERDR_LAB_LIVE_EXPECT_DEFAULT:-}" ]; then
  [ "$(jq -r '.default_running' <<< "$before")" = "$FM_HERDR_LAB_LIVE_EXPECT_DEFAULT" ] ||
    fail 'unexpected default session state before the test'
fi
lab_helper provision "$HERDR_LAB_SESSION"
status_json=$(lab_helper run "$HERDR_LAB_SESSION" status --json)
version=$(printf '%s' "$status_json" | jq -er 'select(.server.running == true) | .client.version')
jq -e --arg fleet "$fleet_session" '.name == $fleet' "$tripwire" >/dev/null
sessions=$(lab_helper run "$HERDR_LAB_SESSION" session list --json)
if [ -n "${FM_TEST_HERDR_OBSERVER:-}" ]; then
  default_running=$(jq -r '.default_running' <<< "$before")
else
  default_running=$(printf '%s' "$sessions" | jq -r '
    [.sessions[] | select(.name == "default")] | if length == 1 then .[0].running else "absent" end
  ')
fi
printf '%s' "$sessions" | jq -e --arg name "$HERDR_LAB_SESSION" '
  [.sessions[] | select(.name == $name)] | length == 1 and .[0].running == true and .[0].default == false
' >/dev/null
lab_helper teardown "$HERDR_LAB_SESSION"
sessions=$(lab_helper run "$HERDR_LAB_SESSION" session list --json)
printf '%s' "$sessions" | jq -e --arg name "$HERDR_LAB_SESSION" '
  .sessions | all(.[]; .name != $name)
' >/dev/null
after=$(fleet_snapshot) || fail 'no fresh observation after teardown'
[ "$before" = "$after" ] || fail 'fleet or default session identity changed'
pass "Herdr $version: isolated named lab was removed and the fleet $fleet_session stayed unchanged (default running: $default_running)"
