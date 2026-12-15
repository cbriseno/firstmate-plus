#!/usr/bin/env bash
# Behavior tests for bin/fm-herdr-lab.sh using a stateful fake Herdr client.
set -u
export HERDR_SESSION=default

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-herdr-lab)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
FAKE_STATE="$TMP_ROOT/herdr-state"
FAKE_LOG="$TMP_ROOT/herdr.log"
TRIPWIRES="$TMP_ROOT/tripwires"
REAL_SLEEP=$(command -v sleep)
mkdir -p "$FAKE_STATE"
printf '%s\n' '/srv/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
: > "$FAKE_LOG"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
state=$FM_FAKE_HERDR_STATE
# Herdr reads --session only as an option, so it must end the arguments or
# sit immediately before the first -- delimiter.
last=
for arg in "$@"; do
  [ "$arg" != -- ] || break
  previous=$last
  last=$arg
done
[ "${previous:-}" = --session ] || { echo "fake herdr: missing --session before any -- delimiter" >&2; exit 90; }
session=$last
default_socket=$(cat "$state/default-socket")
fleet_extra=
[ ! -f "$state/fleet" ] || fleet_extra=$(cat "$state/fleet")
fleet_socket=/fleet.sock
[ ! -f "$state/fleet-socket" ] || fleet_socket=$(cat "$state/fleet-socket")
lab_state=absent
[ ! -f "$state/$session" ] || lab_state=$(cat "$state/$session")

case "$1 ${2:-}" in
  "session list")
    extra_sessions='[]'
    [ ! -f "$state/extra-sessions.json" ] || extra_sessions=$(cat "$state/extra-sessions.json")
    jq -nc --arg socket "$default_socket" --arg name "$session" --arg fleet "$fleet_extra" \
      --arg fleet_socket "$fleet_socket" --argjson default_active "${FM_FAKE_HERDR_DEFAULT_ACTIVE:-false}" \
      --arg state "$lab_state" --argjson extra "$extra_sessions" '
        {sessions: [
          {default:true, name:"default", running:($fleet == "" or $default_active), socket_path:$socket},
          (if $fleet == "" then empty else
             {default:false, name:$fleet, running:true, socket_path:$fleet_socket}
           end),
          (if $state == "absent" or $state == "deleted" then empty else
             {default:false, name:$name, running:($state == "running"), socket_path:("/tmp/" + $name + ".sock")}
           end),
          $extra[]
        ]}
      '
    ;;
  "server --session")
    while [ -n "${FM_FAKE_HERDR_SERVER_RELEASE:-}" ] && [ ! -f "$FM_FAKE_HERDR_SERVER_RELEASE" ]; do
      "$FM_FAKE_HERDR_REAL_SLEEP" 0.1
    done
    if [ "${FM_FAKE_HERDR_SERVER_DELAY:-0}" != 0 ]; then
      "$FM_FAKE_HERDR_REAL_SLEEP" "$FM_FAKE_HERDR_SERVER_DELAY"
    fi
    printf '%s\n' running > "$state/$session"
    ;;
  "status --json")
    if [ "$lab_state" = running ]; then
      printf '%s\n' '{"server":{"running":true}}'
    else
      printf '%s\n' '{"server":{"running":false}}'
    fi
    ;;
  "session stop")
    [ "$3" = "$session" ] || exit 91
    printf '%s\n' stopped > "$state/$session"
    if [ -f "$state/fleet-after-stop" ]; then
      cp "$state/fleet-after-stop" "$state/fleet"
    fi
    if [ -f "$state/fleet-socket-after-stop" ]; then
      cp "$state/fleet-socket-after-stop" "$state/fleet-socket"
    fi
    ;;
  "session delete")
    [ "$3" = "$session" ] || exit 92
    [ "${FM_FAKE_HERDR_DELETE_FAIL:-}" != 1 ] || exit 93
    printf '%s\n' deleted > "$state/$session"
    ;;
  "terminal title")
    [ "${FM_FAKE_HERDR_TITLE_FAIL:-}" != 1 ] || exit 94
    reason=no_foreground_client
    [ ! -f "$state/$session.foreground" ] || reason=$(cat "$state/$session.foreground")
    jq -nc --arg reason "$reason" '{result:{reason:$reason,type:"client_window_title"}}'
    ;;
  *)
    printf '%s\n' '{"ok":true}'
    ;;
esac
SH
chmod +x "$FAKEBIN/herdr"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-herdr-lab.sh"

run_with_fake() {
  PATH="$FAKEBIN:$PATH" \
    FM_FAKE_HERDR_STATE="$FAKE_STATE" \
    FM_FAKE_HERDR_LOG="$FAKE_LOG" \
    FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" \
    FM_FAKE_HERDR_SERVER_DELAY="${FM_FAKE_HERDR_SERVER_DELAY:-0}" \
    FM_FAKE_HERDR_SERVER_RELEASE="${FM_FAKE_HERDR_SERVER_RELEASE:-}" \
    FM_FAKE_HERDR_FAST_POLL="${FM_FAKE_HERDR_FAST_POLL:-}" \
    FM_FAKE_HERDR_DELETE_FAIL="${FM_FAKE_HERDR_DELETE_FAIL:-}" \
    FM_FAKE_HERDR_TITLE_FAIL="${FM_FAKE_HERDR_TITLE_FAIL:-}" \
    FM_HERDR_LAB_STATE_DIR="$TRIPWIRES" \
    "$@"
}

test_named_fleet() {
  local name="fm-lab-named-fleet-$$" status=0
  printf '%s\n' fm-remote > "$FAKE_STATE/fleet"
  HERDR_SESSION=fm-remote run_with_fake fm_herdr_lab_provision "$name" || fail "named fleet with stopped default must permit provisioning"
  HERDR_SESSION=fm-remote run_with_fake fm_herdr_lab_cli "$name" status --json >/dev/null || fail "named fleet lab command failed"
  HERDR_SESSION=default run_with_fake "$ROOT/bin/fm-herdr-lab.sh" stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "the currently resolved fleet must be active even if the recorded fleet is unchanged"
  status=0
  HERDR_SESSION="$name" run_with_fake fm_herdr_lab_stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "current fleet must not be stopped even with an ownership record"
  HERDR_SESSION=fm-remote run_with_fake fm_herdr_lab_teardown "$name" || fail "named fleet teardown failed"
  status=0
  HERDR_SESSION=fm-lab-protected run_with_fake fm_herdr_lab_prepare fm-lab-protected >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "fleet session must never be a lab"
  rm -f "$FAKE_STATE/fleet"
  pass "named fleet is protected with stopped default"
}

test_fleet_identity_changes_refuse_destruction() {
  local name="fm-lab-changing-fleet-$$" status=0
  local fleet=fm-test-fleet
  printf '%s\n' "$fleet" > "$FAKE_STATE/fleet"
  HERDR_SESSION="$fleet" run_with_fake fm_herdr_lab_provision "$name" || fail "fleet change fixture provision failed"

  printf '%s\n' '[{"name":"fm-test-fleet","running":true,"default":false,"socket_path":"/duplicate.sock"}]' \
    > "$FAKE_STATE/extra-sessions.json"
  : > "$FAKE_LOG"
  HERDR_SESSION="$fleet" run_with_fake fm_herdr_lab_stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "ambiguous fleet identity must refuse stop"
  rm -f "$FAKE_STATE/extra-sessions.json"
  if grep -q '^session stop ' "$FAKE_LOG"; then fail "stop reached Herdr with an ambiguous fleet"; fi

  printf '%s\n' fm-renamed-fleet > "$FAKE_STATE/fleet-after-stop"
  status=0
  HERDR_SESSION="$fleet" run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "renamed fleet between stop and delete must refuse deletion"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "fleet rename fixture did not reach the lab stop"
  if grep -q '^session delete ' "$FAKE_LOG"; then fail "delete reached Herdr after the fleet was renamed"; fi
  assert_present "$TRIPWIRES/$name.fleet-state.json" "ambiguous teardown discarded the tripwire"

  rm -f "$FAKE_STATE/fleet-after-stop"
  printf '%s\n' "$fleet" > "$FAKE_STATE/fleet"
  HERDR_SESSION="$fleet" run_with_fake fm_herdr_lab_teardown "$name" || fail "restored fleet should allow cleanup"
  rm -f "$FAKE_STATE/fleet"
  pass "fm-herdr-lab: ambiguous fleet refuses stop and a rename after stop refuses delete"
}

test_refuses_unsafe_names() {
  local status=0 generated
  fm_herdr_lab_validate_name default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "literal default must be refused"
  status=0
  fm_herdr_lab_validate_name arbitrary-session >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "non-lab prefix must be refused"
  fm_herdr_lab_validate_name fm-lab-safe-123 || fail "valid lab session name was refused"
  generated=$(fm_herdr_lab_name fm-autodetect-smoke-concurrency-h3)
  fm_herdr_lab_validate_name "$generated" || fail "generated lab session name was refused"
  [ "${#generated}" -le 40 ] || fail "generated lab session name is too long for Herdr socket paths: $generated"
  pass "fm-herdr-lab: names fail closed and require the lab prefix"
}

test_provision_run_and_guarded_teardown() {
  local name='' line_count status=0 stop_line delete_line
  name="fm-lab-behavior-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "provision failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "provision did not start the named lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "provision did not record the fleet-state tripwire"

  run_with_fake fm_herdr_lab_cli "$name" workspace list >/dev/null || fail "safe run command failed"
  run_with_fake fm_herdr_lab_cli "$name" server >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "bare server start outside provision must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "server-global stop must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "direct session delete must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" status --session=default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "caller-supplied equals-form session flag must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --handoff server stop >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting server stop past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --no-session session delete "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option shifting session delete past the guard must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" --remote host workspace list >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading option subverting session isolation must be refused"

  run_with_fake fm_herdr_lab_teardown "$name" || fail "guarded teardown failed"
  [ "$(cat "$FAKE_STATE/$name")" = deleted ] || fail "teardown did not delete the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful teardown left its tripwire behind"

  while IFS= read -r line; do
    case "$line" in
      *"--session $name") : ;;
      *) fail "Herdr call lacks a trailing lab session: $line" ;;
    esac
  done < "$FAKE_LOG"
  line_count=$(wc -l < "$FAKE_LOG" | tr -d ' ')
  stop_line=$(grep -n "^session stop $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  delete_line=$(grep -n "^session delete $name --json --session $name$" "$FAKE_LOG" | cut -d: -f1)
  if [ -z "$stop_line" ] || [ -z "$delete_line" ] || [ "$line_count" -le "$delete_line" ]; then
    fail "teardown did not emit explicit stop/delete followed by the after tripwire"
  fi
  sed -n "$((stop_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "stop was not immediately preceded by a fresh refuse-default session list"
  sed -n "$((delete_line - 1))p" "$FAKE_LOG" | grep -F "session list --json --session $name" >/dev/null \
    || fail "delete was not immediately preceded by a fresh refuse-default session list"
  pass "fm-herdr-lab: provisioning, scoped calls, guarded teardown, and fleet tripwire are deterministic"
}

test_run_scopes_session_before_double_dash() {
  local name="fm-lab-double-dash-$$" status=0 before after
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "double-dash fixture provision failed"

  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 >/dev/null \
    || fail "run without a -- delimiter failed"
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    -- --no-session -- --version >/dev/null || fail "run with a -- delimiter failed"
  grep -Fx -- "agent start probe --kind pi --pane w1:p1 --session $name" "$FAKE_LOG" >/dev/null \
    || fail "run without a -- delimiter did not append a trailing lab session"
  grep -Fx -- "agent start probe --kind pi --pane w1:p1 --session $name -- --no-session -- --version" "$FAKE_LOG" >/dev/null \
    || fail "run did not place the lab session before the first -- delimiter"

  before=$(wc -l < "$FAKE_LOG")
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    -- --session default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a caller --session after the -- delimiter must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" agent start probe --kind pi --pane w1:p1 \
    --session=default -- --version >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a caller --session before the -- delimiter must be refused"
  status=0
  run_with_fake fm_herdr_lab_cli "$name" -- agent start probe --kind pi --pane w1:p1 >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "a leading -- delimiter must be refused"
  after=$(wc -l < "$FAKE_LOG")
  [ "$before" = "$after" ] || fail "a refused double-dash run reached Herdr"

  run_with_fake fm_herdr_lab_teardown "$name" || fail "double-dash fixture teardown failed"
  pass "fm-herdr-lab: run keeps the lab session a Herdr option before any -- delimiter"
}

test_missing_tripwire_blocks_destruction() {
  local name="fm-lab-no-tripwire-$$" status=0 before after
  printf '%s\n' running > "$FAKE_STATE/$name"
  : > "$FAKE_LOG"
  before=$(wc -l < "$FAKE_LOG")
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "missing tripwire must refuse teardown"
  after=$(wc -l < "$FAKE_LOG")
  [ "$before" = "$after" ] || fail "missing tripwire reached Herdr instead of refusing before destructive calls"
  pass "fm-herdr-lab: missing tripwire refuses teardown before any Herdr call"
}

test_changed_default_trips_after_teardown() {
  local name="fm-lab-tripwire-change-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "tripwire fixture provision failed"
  printf '%s\n' '/changed/default.sock' > "$FAKE_STATE/default-socket"
  run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "changed default fleet state must fail teardown"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "changed default allowed the lab to be stopped"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed tripwire should retain evidence"
  printf '%s\n' '/srv/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"
  rm -f "$TRIPWIRES/$name.fleet-state.json"
  pass "fm-herdr-lab: changed default fleet state is a hard failure"
}

test_existing_default_tripwire_can_be_cleaned_up() {
  local name="fm-lab-existing-tripwire-$$"
  mkdir -p "$TRIPWIRES"
  printf '%s\n' '{"name":"default","default":true,"running":true,"socket_path":"/srv/test/.config/herdr/herdr.sock"}' \
    > "$TRIPWIRES/$name.fleet-state.json"
  printf '%s\n' running > "$FAKE_STATE/$name"
  (unset HERDR_SESSION; run_with_fake fm_herdr_lab_teardown "$name") || fail "teardown failed with the old default tripwire"
  [ "$(cat "$FAKE_STATE/$name")" = deleted ] || fail "teardown did not clean up the existing lab"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "teardown retained the old default tripwire after cleanup"
  pass "fm-herdr-lab: existing labs with default tripwires remain compatible"
}

test_cleanup_with_different_current_fleet() (
  local name="fm-lab-fleet-upgrade-$$" helper="$ROOT/bin/fm-herdr-lab.sh"
  local record="$TRIPWIRES/$name.fleet-state.json" original status=0
  export FM_FAKE_HERDR_DEFAULT_ACTIVE=true
  printf '%s\n' fm-remote > "$FAKE_STATE/fleet"
  HERDR_SESSION=default run_with_fake "$helper" provision "$name" || fail "default fleet lab setup failed"
  original=$(cat "$record")
  printf '%s\n' "$original" | jq -e '.name == "default" and .default and .running' >/dev/null \
    || fail "lab setup did not record the active default fleet"

  printf '%s\n' '[{"name":"default","running":true,"default":true,"socket_path":"/duplicate.sock"}]' \
    > "$FAKE_STATE/extra-sessions.json"
  : > "$FAKE_LOG"
  HERDR_SESSION=fm-remote run_with_fake "$helper" teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "ambiguous recorded fleet must refuse teardown"
  assert_no_grep 'session stop ' "$FAKE_LOG" "ambiguous recorded fleet reached stop"

  printf '%s\n' '[{"name":"fm-remote","running":true,"default":false,"socket_path":"/duplicate.sock"}]' \
    > "$FAKE_STATE/extra-sessions.json"
  status=0
  HERDR_SESSION=fm-remote run_with_fake "$helper" teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "ambiguous current fleet must refuse teardown"
  assert_no_grep 'session stop ' "$FAKE_LOG" "ambiguous current fleet reached stop"
  rm -f "$FAKE_STATE/extra-sessions.json"

  printf '%s\n' '/changed-default.sock' > "$FAKE_STATE/default-socket"
  status=0
  HERDR_SESSION=fm-remote run_with_fake "$helper" stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "changed recorded fleet must refuse stop under another current fleet"
  assert_no_grep 'session stop ' "$FAKE_LOG" "changed recorded fleet reached stop"
  printf '%s\n' '/srv/test/.config/herdr/herdr.sock' > "$FAKE_STATE/default-socket"

  printf '%s\n' '/changed-current.sock' > "$FAKE_STATE/fleet-socket-after-stop"
  status=0
  HERDR_SESSION=fm-remote run_with_fake "$helper" teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "current fleet socket change after stop must refuse delete"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "the socket change fixture did not stop the lab"
  assert_no_grep 'session delete ' "$FAKE_LOG" "changed current fleet reached delete"
  [ "$(cat "$record")" = "$original" ] || fail "teardown replaced the original ownership record"
  rm -f "$FAKE_STATE/fleet-socket-after-stop" "$FAKE_STATE/fleet-socket"

  : > "$FAKE_LOG"
  HERDR_SESSION=fm-remote run_with_fake "$helper" teardown "$name" || fail "two stable fleets must allow cleanup"
  [ "$(cat "$FAKE_STATE/$name")" = deleted ] || fail "cleanup kept the upgraded lab"
  assert_absent "$record" "successful cleanup kept the original ownership record"
  [ "$(grep -E '^session (stop|delete) ' "$FAKE_LOG")" = \
    "$(printf 'session stop %s --json --session %s\nsession delete %s --json --session %s' "$name" "$name" "$name" "$name")" ] \
    || fail "cleanup must target the lab alone"
  rm -f "$FAKE_STATE/fleet"
  pass "fm-herdr-lab: upgraded ownership protects the recorded and current fleets"
)

test_stopped_owned_lab_can_reprovision() {
  local name="fm-lab-reprovision-$$"
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "initial provision failed"
  run_with_fake fm_herdr_lab_stop "$name" || fail "guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "guarded stop did not stop the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "stop removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_provision "$name" || fail "re-provision after guarded stop failed"
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail "re-provision did not restart the stopped lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "re-provision removed the lab ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after re-provision failed"
  pass "fm-herdr-lab: an owned stopped lab can re-provision safely"
}

test_failed_delete_retains_tripwire() {
  local name="fm-lab-delete-failure-$$" status=0
  : > "$FAKE_LOG"
  run_with_fake fm_herdr_lab_provision "$name" || fail "delete-failure fixture provision failed"
  FM_FAKE_HERDR_DELETE_FAIL=1 run_with_fake fm_herdr_lab_teardown "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "failed delete must fail teardown"
  [ "$(cat "$FAKE_STATE/$name")" = stopped ] || fail "failed delete unexpectedly removed the lab session"
  assert_present "$TRIPWIRES/$name.fleet-state.json" "failed delete removed the ownership tripwire"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "retry after failed delete did not clean up the lab session"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" "successful retry left the ownership tripwire behind"
  pass "fm-herdr-lab: failed deletion retains ownership until absence is confirmed"
}

test_timed_out_provision_cancels_late_launch() {
  local name="fm-lab-late-launch-$$" status=0
  cat > "$FAKEBIN/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${FM_FAKE_HERDR_FAST_POLL:-}" = 1 ]; then
  while [ -n "${FM_FAKE_HERDR_WAIT_MARKER:-}" ] && [ ! -f "$FM_FAKE_HERDR_WAIT_MARKER" ]; do
    "$FM_FAKE_HERDR_REAL_SLEEP" 0.01
  done
  exit 0
fi
exec "$FM_FAKE_HERDR_REAL_SLEEP" "$@"
SH
  chmod +x "$FAKEBIN/sleep"
  : > "$FAKE_LOG"
  # Release only after the timeout: a slow host must not turn this into a
  # successful provision merely by taking over 30 seconds to poll the fake.
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_SERVER_RELEASE="$TMP_ROOT/server-release" \
    run_with_fake fm_herdr_lab_provision "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "timed-out provision must fail"
  : > "$TMP_ROOT/server-release"
  assert_present "$TRIPWIRES/$name.fleet-state.json" \
    "timed-out provision must retain its tripwire until teardown"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after timed-out provision failed"
  assert_absent "$TRIPWIRES/$name.fleet-state.json" \
    "teardown after timed-out provision did not remove its tripwire"
  "$REAL_SLEEP" 1.1
  if [ -f "$FAKE_STATE/$name" ] && [ "$(cat "$FAKE_STATE/$name")" = running ]; then
    fail "timed-out provision left a late-starting lab session after teardown"
  fi
  pass "fm-herdr-lab: timed-out provisioning cancels the launch before teardown"
}


# The pty attachment itself needs a real Herdr client, so the live guard
# tests/fm-herdr-attached-viewer-live-e2e.test.sh owns that proof. What is
# portable is who the helper will ever attach to, and who it will signal.
test_viewer_refuses_unowned_sessions() {
  local name="fm-lab-viewer-guard-$$" status=0 out
  : > "$FAKE_LOG"
  out=$(run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  expect_code 1 "$status" "a session without an ownership tripwire must not be attached to"
  assert_contains "$out" "does not own" \
    "the viewer refusal did not name the missing ownership record"
  [ ! -s "$FAKE_LOG" ] \
    || fail "the unowned-session refusal reached Herdr instead of refusing first"

  status=0
  run_with_fake fm_herdr_lab_viewer_start default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "the default session must never be attached to"
  pass "fm-herdr-lab: the viewer attaches only to a session this lab owns"
}

start_viewer_fixture() {
  local pair=$1
  (
    "$REAL_SLEEP" 20 &
    printf '%s\n' "$!" > "$pair"
    wait
  ) &
  FIXTURE_LAUNCHER_PID=$!
  while [ ! -s "$pair" ]; do
    "$REAL_SLEEP" 0.01
  done
  FIXTURE_VIEWER_PID=$(cat "$pair")
}

write_viewer_record() {
  local record=$1 launcher_pid=$2 viewer_pid=$3 launcher_start viewer_start
  launcher_start=$(fm_herdr_lab_process_start "$launcher_pid") || fail "could not identify launcher fixture process"
  viewer_start=$(fm_herdr_lab_process_start "$viewer_pid") || fail "could not identify viewer fixture process"
  printf 'launcher_pid=%s\nlauncher_start=%s\nviewer_pid=%s\nviewer_start=%s\n' \
    "$launcher_pid" "$launcher_start" "$viewer_pid" "$viewer_start" > "$record"
}

test_viewer_start_cancels_an_unrecorded_launcher() {
  local name="fm-lab-viewer-late-$$" out status=0 launcher_pid
  local started="$TMP_ROOT/viewer-launcher-started"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-late fixture provision failed"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_WAIT_MARKER="$started" \
    FM_FAKE_VIEWER_STARTED="$started" run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "an unrecorded launcher must not outlive viewer start"
  assert_present "$started" "delayed viewer launcher did not start"
  launcher_pid=$(cat "$started")
  kill -0 "$launcher_pid" 2>/dev/null && fail "timed-out viewer launcher remained alive"
  assert_contains "$out" "did not become the foreground client" "launcher timeout was unclear"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-late fixture teardown failed"
  pass "fm-herdr-lab: timed-out viewer startup cancels its exact launcher"
}

test_viewer_timeout_allows_launcher_escalation() {
  local launcher_pid started="$TMP_ROOT/viewer-grace-started"
  local terminating="$TMP_ROOT/viewer-grace-terminating" completed="$TMP_ROOT/viewer-grace-completed"
  cat > "$FAKEBIN/viewer-launcher" <<'SH'
#!/usr/bin/env bash
trap 'printf "" > "$FM_FAKE_VIEWER_TERMINATING"; "$FM_FAKE_HERDR_REAL_SLEEP" 1.2; printf "" > "$FM_FAKE_VIEWER_COMPLETED"; exit 0' TERM
printf '' > "$FM_FAKE_VIEWER_STARTED"
while :; do
  "$FM_FAKE_HERDR_REAL_SLEEP" 0.1
done
SH
  chmod +x "$FAKEBIN/viewer-launcher"
  FM_FAKE_HERDR_REAL_SLEEP="$REAL_SLEEP" FM_FAKE_VIEWER_STARTED="$started" \
    FM_FAKE_VIEWER_TERMINATING="$terminating" FM_FAKE_VIEWER_COMPLETED="$completed" \
    "$FAKEBIN/viewer-launcher" &
  launcher_pid=$!
  while [ ! -f "$started" ]; do
    "$REAL_SLEEP" 0.01
  done
  run_with_fake fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"
  assert_present "$terminating" "timed-out viewer launcher did not receive TERM"
  assert_present "$completed" "viewer launcher was killed before completing child escalation"
  pass "fm-herdr-lab: startup timeout allows launcher child escalation"
}

test_viewer_start_requires_its_owned_process() {
  local name="fm-lab-viewer-ownership-$$" out status=0 marker="$TMP_ROOT/viewer-launched"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-ownership fixture provision failed"
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
: > "$FM_FAKE_VIEWER_MARKER"
exit 0
SH
  chmod +x "$FAKEBIN/python3"
  out=$(FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_VIEWER_MARKER="$marker" \
    run_with_fake fm_herdr_lab_viewer_start "$name" 2>&1) || status=$?
  rm -f "$FAKEBIN/python3"
  expect_code 1 "$status" "a foreign foreground client must not satisfy viewer start"
  assert_present "$marker" "viewer ownership fixture did not launch"
  assert_contains "$out" "did not become the foreground client" "ownership failure did not time out clearly"
  assert_not_contains "$out" "viewer attached" "start claimed a foreign foreground client as its own"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-ownership fixture teardown failed"
  pass "fm-herdr-lab: viewer start requires an identity-matched owned process"
}

test_viewer_stop_only_signals_owned_processes() {
  local name="fm-lab-viewer-stop-$$" record status=0 holder_pid pair="$TMP_ROOT/viewer-stop-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-stop fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")

  # No record: a client attached by someone else is not ours to kill.
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" \
    || fail "stopping with no recorded viewer must succeed without touching a foreign client"
  [ "$(cat "$FAKE_STATE/$name.foreground")" = cleared ] \
    || fail "an unrecorded foreground client was detached by the lab helper"

  # A recorded viewer is signalled until it exits and the session reports no
  # foreground client again.
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  status=0
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_viewer_stop "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "stop must fail while the session still reports a foreground client"
  wait "$FIXTURE_LAUNCHER_PID" 2>/dev/null || true
  kill -0 "$FIXTURE_VIEWER_PID" 2>/dev/null && fail "stop left the recorded viewer process running"
  assert_present "$record" "a failed detach discarded the viewer record it still needs"

  sleep 20 &
  holder_pid=$!
  printf 'launcher_pid=%s\nlauncher_start=not-this-process\nviewer_pid=%s\nviewer_start=not-this-process\n' \
    "$holder_pid" "$holder_pid" > "$record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop rejected a stale process record"
  kill -0 "$holder_pid" 2>/dev/null || fail "stop signalled a PID whose recorded identity did not match"
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "stop failed once the client had detached"
  assert_absent "$record" "a confirmed detach left the viewer record behind"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after viewer stop failed"
  pass "fm-herdr-lab: viewer stop signals only recorded processes and confirms the detach"
}

test_viewer_stop_requires_the_recorded_parent() {
  local name="fm-lab-viewer-parent-$$" record launcher_pid viewer_pid
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-parent fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  sleep 20 &
  launcher_pid=$!
  sleep 20 &
  viewer_pid=$!
  write_viewer_record "$record" "$launcher_pid" "$viewer_pid"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_viewer_stop "$name" || fail "parent-mismatch stop failed"
  kill -0 "$launcher_pid" 2>/dev/null || fail "stop signalled a launcher without its recorded child"
  kill -0 "$viewer_pid" 2>/dev/null || fail "stop signalled a viewer outside the recorded launcher"
  kill "$launcher_pid" "$viewer_pid" 2>/dev/null || true
  wait "$launcher_pid" 2>/dev/null || true
  wait "$viewer_pid" 2>/dev/null || true
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-parent fixture teardown failed"
  pass "fm-herdr-lab: viewer ownership requires the recorded parent"
}

test_interrupted_viewer_start_cancels_launcher() {
  local name="fm-lab-viewer-interrupt-$$" command_pid launcher_pid status=0
  local started="$TMP_ROOT/viewer-interrupt-started" attached="$TMP_ROOT/viewer-interrupt-attached"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-interrupt fixture provision failed"
  cat > "$FAKEBIN/python3" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "$FM_FAKE_VIEWER_STARTED"
"$FM_FAKE_HERDR_REAL_SLEEP" 0.5
: > "$FM_FAKE_VIEWER_ATTACHED"
printf '%s\n' cleared > "$FM_FAKE_HERDR_STATE/$FM_FAKE_VIEWER_SESSION.foreground"
exec "$FM_FAKE_HERDR_REAL_SLEEP" 20
SH
  chmod +x "$FAKEBIN/python3"
  FM_FAKE_VIEWER_STARTED="$started" FM_FAKE_VIEWER_ATTACHED="$attached" \
    FM_FAKE_VIEWER_SESSION="$name" run_with_fake exec "$ROOT/bin/fm-herdr-lab.sh" \
    viewer start "$name" >/dev/null 2>&1 &
  command_pid=$!
  while [ ! -f "$started" ]; do
    "$REAL_SLEEP" 0.01
  done
  launcher_pid=$(cat "$started")
  kill -TERM "$command_pid"
  wait "$command_pid" || status=$?
  rm -f "$FAKEBIN/python3"
  [ "$status" -ne 0 ] || fail "interrupted viewer start unexpectedly succeeded"
  "$REAL_SLEEP" 0.6
  kill -0 "$launcher_pid" 2>/dev/null && fail "interrupted viewer start left its launcher running"
  assert_absent "$attached" "interrupted viewer start attached after its command exited"
  [ ! -f "$FAKE_STATE/$name.foreground" ] || fail "interrupted viewer start left a foreground client"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "viewer-interrupt fixture teardown failed"
  pass "fm-herdr-lab: interrupted viewer start cancels its launcher"
}

test_teardown_refuses_while_viewer_attached() {
  local name="fm-lab-viewer-teardown-$$" record status=0 pair="$TMP_ROOT/viewer-teardown-pair"
  run_with_fake fm_herdr_lab_provision "$name" || fail "viewer-teardown fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf '%s\n' cleared > "$FAKE_STATE/$name.foreground"
  start_viewer_fixture "$pair"
  write_viewer_record "$record" "$FIXTURE_LAUNCHER_PID" "$FIXTURE_VIEWER_PID"
  : > "$FAKE_LOG"
  FM_FAKE_HERDR_FAST_POLL=1 run_with_fake fm_herdr_lab_teardown "$name" \
    >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "teardown must refuse while an owned viewer is still attached"
  [ "$(cat "$FAKE_STATE/$name")" = running ] \
    || fail "the refused teardown stopped the lab session anyway"
  assert_no_grep "session delete $name" "$FAKE_LOG" \
    "the refused teardown still reached the destructive delete"

  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after the viewer detached failed"
  pass "fm-herdr-lab: teardown refuses to destroy a session an attached viewer still holds"
}

test_viewer_stop_retains_record_when_detach_is_unreadable() {
  local name="fm-lab-viewer-unreadable-$$" record status=0
  run_with_fake fm_herdr_lab_provision "$name" || fail "unreadable-detach fixture provision failed"
  record=$(run_with_fake fm_herdr_lab_viewer_record_path "$name")
  printf 'launcher_pid=99999999\nlauncher_start=stale\nviewer_pid=99999999\nviewer_start=stale\n' > "$record"
  FM_FAKE_HERDR_FAST_POLL=1 FM_FAKE_HERDR_TITLE_FAIL=1 \
    run_with_fake fm_herdr_lab_viewer_stop "$name" >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "an unreadable detach result on a running session must fail closed"
  assert_present "$record" "an unreadable detach result discarded the ownership record"
  printf '%s\n' no_foreground_client > "$FAKE_STATE/$name.foreground"
  run_with_fake fm_herdr_lab_teardown "$name" || fail "teardown after a confirmed detach failed"
  pass "fm-herdr-lab: unreadable detach results fail closed on running sessions"
}

test_viewer_launcher_refuses_unsafe_arguments() {
  local launcher="$ROOT/bin/fm-herdr-lab-viewer.py" status=0
  command -v python3 >/dev/null 2>&1 || { pass "fm-herdr-lab: viewer launcher argument guard (skipped, no python3)"; return; }
  python3 "$launcher" default "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse the default session"
  status=0
  python3 "$launcher" arbitrary-session "$TMP_ROOT/pid" >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a non-lab session name"
  status=0
  python3 "$launcher" fm-lab-args relative-pidfile >/dev/null 2>&1 || status=$?
  expect_code 2 "$status" "the launcher must refuse a relative pidfile path"
  assert_absent "$TMP_ROOT/pid" "a refused launch still wrote a pid record"
  pass "fm-herdr-lab: the viewer launcher refuses unsafe sessions and pidfiles"
}

test_explicit_recovery_of_lost_tripwire() {
  local name="fm-lab-recover-$$" before status=0
  run_with_fake fm_herdr_lab_provision "$name" || fail 'recovery fixture provision failed'
  before=$(cat "$TRIPWIRES/$name.fleet-state.json")
  if run_with_fake "$ROOT/bin/fm-herdr-lab.sh" recover "$name"; then fail 'recovery replaced existing evidence'; fi
  [ "$(cat "$TRIPWIRES/$name.fleet-state.json")" = "$before" ] || fail 'recovery changed original tripwire'
  rm "$TRIPWIRES/$name.fleet-state.json"
  run_with_fake "$ROOT/bin/fm-herdr-lab.sh" recover "$name" || fail 'explicit recovery of owned lab failed'
  [ "$(cat "$FAKE_STATE/$name")" = running ] || fail 'recovery changed the lab lifecycle'
  run_with_fake fm_herdr_lab_teardown "$name" || fail 'guarded teardown after recovery failed'
  run_with_fake "$ROOT/bin/fm-herdr-lab.sh" recover default >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" 'recovery must refuse default'
  if run_with_fake "$ROOT/bin/fm-herdr-lab.sh" recover fm-lab-absent; then fail 'recovery adopted an absent session'; fi
  pass 'explicit lost-tripwire recovery preserves existing evidence, refuses default/absent and permits guarded teardown'
}

test_isolated_observer() {
  python3 -IB - "$ROOT/bin/fm_herdr_lab_observer.py" <<'PY' || fail 'isolated fleet identity comparison'
import copy, json, os, pathlib, runpy, subprocess, sys, tempfile, time, uuid
module = runpy.run_path(sys.argv[1])
def refused(action, *args):
    try:
        action(*args)
    except (ValueError, OSError, subprocess.SubprocessError):
        return
    raise AssertionError('unverified identity accepted')
with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(tmp)
    cli = root / 'herdr'
    lab = 'fm-lab-safe-check'
    fleet = 'named'
    log = root/'calls'
    cli.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$IDENTITY_ROOT/calls"\ncat "$IDENTITY_ROOT/observed"\n')
    cli.chmod(0o700)
    os.environ['IDENTITY_ROOT'] = tmp
    default = dict(name='default', default=True, running=False, socket_path='/tmp/stopped')
    active = dict(name=fleet, default=False, running=True, socket_path='/tmp/active')
    isolated = dict(sessions=[default,dict(name=lab,default=False,running=True,socket_path='/tmp/separate')])
    host = dict(sessions=[default,active])
    (root/'observed').write_text(json.dumps(host))
    observer = module['Observer'](fleet, str(cli))
    validate = module['validate']
    req = dict(id=uuid.uuid4().hex, lab=lab, fleet=fleet)
    started = time.monotonic_ns()
    reply = observer.answer(req)
    identity = validate(reply, req, started, isolated)
    assert identity['default_running'] is False and identity['name'] == fleet
    assert log.read_text().splitlines() == [f'session list --json --session {lab}']
    refused(observer.answer, req)
    for changed in (dict(lab='default'), dict(lab='fm-lab-unrelated'), dict(fleet='other'), dict(command='other')):
        bad = dict(req, id=uuid.uuid4().hex, **changed)
        refused(observer.answer, bad)
        refused(validate, reply, bad, started, isolated)
    assert len(log.read_text().splitlines()) == 1
    refused(validate, dict(reply, observed_ns=started-1), req, started, isolated)
    refused(validate, dict(reply, state={}), req, started, isolated)
    refused(validate, dict(reply, observed_ns=time.monotonic_ns()+10**10), req, started, isolated)
    refused(validate, reply, req, started, dict(sessions=[dict(isolated['sessions'][1],socket_path='/tmp/active')]))
    for invalid in ([],[default], [active,active], [dict(active,running=False)],
                    [active,dict(default,socket_path='/tmp/active')], [active,dict(active,name=lab)],
                    [active,dict(default,name='foreign')], [dict(active,socket_path='')]):
        refused(module['snapshot'],dict(sessions=invalid),fleet,lab)
    (root/'observed').write_text(json.dumps(dict(sessions=[default,dict(active,socket_path='/tmp/moved')])))
    changed = observer.answer(dict(req, id=uuid.uuid4().hex))
    assert changed['state'] != identity
    (root/'observed').write_text('not a session list')
    refused(observer.answer, dict(req, id=uuid.uuid4().hex))
    assert len(log.read_text().splitlines()) == 3
    assert module['snapshot'](dict(sessions=[dict(default,running=True)]),'default',lab)['default_running']
PY
  pass 'the isolated observer binds fresh reads to one lab and refuses missing, repeated or changing evidence'
}

test_isolated_observer
test_refuses_unsafe_names
test_named_fleet
test_fleet_identity_changes_refuse_destruction
test_explicit_recovery_of_lost_tripwire
test_provision_run_and_guarded_teardown
test_run_scopes_session_before_double_dash
test_missing_tripwire_blocks_destruction
test_changed_default_trips_after_teardown
test_existing_default_tripwire_can_be_cleaned_up
test_cleanup_with_different_current_fleet
test_stopped_owned_lab_can_reprovision
test_failed_delete_retains_tripwire
test_timed_out_provision_cancels_late_launch
test_viewer_refuses_unowned_sessions
test_viewer_start_cancels_an_unrecorded_launcher
test_viewer_timeout_allows_launcher_escalation
test_viewer_start_requires_its_owned_process
test_viewer_stop_only_signals_owned_processes
test_viewer_stop_requires_the_recorded_parent
test_interrupted_viewer_start_cancels_launcher
test_teardown_refuses_while_viewer_attached
test_viewer_stop_retains_record_when_detach_is_unreadable
test_viewer_launcher_refuses_unsafe_arguments
