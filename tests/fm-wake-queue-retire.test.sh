#!/usr/bin/env bash
# tests/fm-wake-queue-retire.test.sh - the wake queue keeps only rows an actor
# can still consume: resolved primary actions and cleared obligations retire,
# an unread obligation reminder is not queued twice, and an unchanged
# obligation's reminders back off.
# Each case runs in its own subshell with its own home.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-retire-tests)

test_action_settles_between_read_and_ack() (
  local dir state key first second generation
  dir=$(make_case settled-action)
  state="$dir/state"
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" PATH="$dir/fakebin:$PATH"
  key="$state/primary-actions/demo/authorize"
  mkdir -p "$FM_HOME" "${key%/*}"
  printf 'apply the result\n' >"$key"
  append_wake "$state" check primary-action:demo:authorize 'check: action for the primary: demo (authorize): apply the result' ||
    fail 'could not queue the action'
  bash "$ROOT/bin/fm-wake-drain.sh" >"$dir/read" 2>"$dir/read.err" || fail 'action was not presented'
  first=$(fm_test_single_wake_sequence "$dir/read")
  generation=$(fm_test_wake_generation "$dir/read.err")
  [ -n "$first" ] && [ -n "$generation" ] || fail 'no claim for the original action'
  mv "$key" "${key%/*}/.settled-authorize"
  append_wake "$state" check concurrent 'second notice' || fail 'could not add the independent notice'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$first" --recovery-generation "$generation" \
    >"$dir/ack" 2>"$dir/ack.err" || fail 'the exact action receipt failed'
  ! grep -Fq 'no presented wake matched' "$dir/ack.err" || fail 'settling the presented action forced an extra drain'
  [ "$(cut -f4 "$state/.wake-queue")" = concurrent ] || fail 'the acknowledgement changed a different row'
  bash "$ROOT/bin/fm-wake-drain.sh" >"$dir/next" 2>"$dir/next.err" || fail 'new notice was lost'
  second=$(fm_test_single_wake_sequence "$dir/next")
  [ "$second" -gt "$first" ] || fail 'the original action was offered again'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$first" --recovery-generation "$generation" \
    >"$dir/stale" 2>"$dir/stale.err" || fail 'an obsolete acknowledgement failed'
  grep -Fq 'no presented wake matched' "$dir/stale.err" || fail 'a stale acknowledgement hid a later notice'
  [ "$(cut -f2 "$state/.wake-queue")" = "$second" ] || fail 'stale acknowledgement swallowed newer work'
  pass 'a presented action has one receipt after resolution and a stale receipt cannot consume later work'
)

test_action_settles_between_read_and_ack || exit 1
if [ "${FM_TEST_ONLY:-}" = settled-action ]; then exit 0; fi

test_resolved_subjects_retire() (
  local dir
  dir=$(make_case retire)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state"
  mkdir -p "$FM_HOME" "$dir/state/primary-actions/demo"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_wake_result_retired primary-action:demo:check || fail 'a resolved primary action stayed consumable'
  printf 'run the check\n' > "$STATE/primary-actions/demo/check"
  ! fm_wake_result_retired primary-action:demo:check || fail 'an open primary action retired'
  ! fm_wake_result_retired 'primary-action:demo:../x' || fail 'an unsafe action key was judged'
  fm_wake_result_retired obligation:status-demo || fail 'a cleared obligation stayed consumable'
  printf '1\n1\nid\n' > "$STATE/.obligation-status-demo"
  ! fm_wake_result_retired obligation:status-demo || fail 'an open obligation retired'
  ! fm_wake_result_retired obligation: || fail 'an empty obligation key retired'
  pass 'resolved actions and cleared obligations retire; open ones stay'
)

test_unread_reminder_is_not_queued_twice() (
  local dir CONFIG fixture_epoch=1000
  dir=$(make_case reminder)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_OBLIGATION_SECONDS=300
  CONFIG="$FM_HOME/config"; mkdir -p "$CONFIG"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  # shellcheck source=bin/fm-obligation-lib.sh
  . "$ROOT/bin/fm-obligation-lib.sh"
  fm_platform_epoch() { printf '%s\n' "$fixture_epoch"; }
  fm_task_notice_paused() { return 1; }
  watch_event_append() { fm_wake_append "$@"; }
  fm_obligation_wake() { printf '%s\n' "$1" >> "$dir/woken"; }
  fm_obligation_observe review demo-category same 'review it' '' demo
  fixture_epoch=1300; fm_obligation_observe review demo-category same 'review it' '' demo
  fixture_epoch=1600; fm_obligation_observe review demo-category same 'review it' '' demo
  [ "$(grep -c $'\tobligation:review\t' "$STATE/.wake-queue")" -eq 1 ] || fail 'an unread reminder was queued twice'
  [ "$(wc -l < "$dir/woken")" -eq 2 ] || fail 'a due reminder did not wake the owner'
  pass 'an unread reminder re-wakes without growing the queue'
)

test_unchanged_reminders_back_off_to_the_cap() (
  local dir CONFIG fixture_epoch at woken=''
  dir=$(make_case backoff)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_OBLIGATION_SECONDS=300 FM_OBLIGATION_MAX_SECONDS=1200
  CONFIG="$FM_HOME/config"; mkdir -p "$CONFIG"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  # shellcheck source=bin/fm-obligation-lib.sh
  . "$ROOT/bin/fm-obligation-lib.sh"
  fm_platform_epoch() { printf '%s\n' "$fixture_epoch"; }
  fm_task_notice_paused() { return 1; }
  watch_event_append() { :; }
  fm_obligation_wake() { woken+="$fixture_epoch "; }
  for at in 1000 1300 1600 1900 2200 2500 3000 3400 4300 4600; do
    fixture_epoch=$at; fm_obligation_observe review demo-category same 'review it' '' demo
  done
  [ "$woken" = '1300 1600 2200 3400 4600 ' ] || fail "unchanged reminders did not double up to the cap: $woken"
  woken=''
  for at in 4700 5000 5300; do
    fixture_epoch=$at; fm_obligation_observe review demo-category changed 'review it' '' demo
  done
  [ "$woken" = '5000 5300 ' ] || fail "a changed condition did not restart the reminders: $woken"
  pass 'unchanged reminders double their spacing up to the cap; a change restarts them'
)

test_main_drain_sheds_dead_rows_but_keeps_the_presented_one() (
  local dir
  dir=$(make_case drain-retire)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state"
  mkdir -p "$FM_HOME" "$dir/state/primary-actions/demo"
  printf '1\n1\nid\n' > "$dir/state/.obligation-status-live"
  {
    printf '1\t1\tcheck\tprimary-action:demo:gone\tcheck: gone\n'
    printf '1\t2\tcheck\tobligation:status-cleared\tcheck: cleared\n'
    printf '1\t3\tcheck\tobligation:status-live\tcheck: live\n'
    printf '1\t4\tcheck\tobligation:status-claimed\tcheck: claimed\n'
  } > "$dir/state/.wake-queue"
  printf '1\n2\n3\n4\n' > "$dir/state/.main-eligible-rows"
  printf '4 abc 1.2.x\n' > "$dir/state/.wake-scoped-presentations"
  PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || true
  [ "$(cut -f2 "$dir/state/.wake-queue" | tr '\n' ' ')" = '3 4 ' ] ||
    fail "the drain kept dead rows or dropped live ones: $(cut -f2 "$dir/state/.wake-queue" | tr '\n' ' ')"
  [ "$(tr '\n' ' ' < "$dir/state/.main-eligible-rows")" = '3 4 ' ] ||
    fail "retired rows stayed claimed: $(tr '\n' ' ' < "$dir/state/.main-eligible-rows")"
  pass 'a main drain sheds dead rows and keeps live and presented ones'
)

# Rows 29598 (12 Dec): the ready-work row and its obligation row outlived the
# result the watcher had already cleared, and a reader counted them as unread.
test_ready_result_rows_follow_their_obligation() (
  local dir old=ready-work:primary:result:demo:aaaa new=ready-work:primary:result:demo:bbbb
  dir=$(make_case ready-result)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state"
  mkdir -p "$FM_HOME"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  printf '1\n1\nresult:demo:aaaa\n' > "$STATE/.obligation-ready-result-demo"
  ! fm_wake_result_retired "$old" || fail 'the current ready result retired'
  ! fm_wake_result_retired obligation:ready-result-demo || fail 'the open result obligation retired'
  printf '1\n1\nresult:demo:bbbb\n' > "$STATE/.obligation-ready-result-demo"
  fm_wake_result_retired "$old" || fail 'a superseded ready result stayed consumable'
  ! fm_wake_result_retired "$new" || fail 'the replacement ready result retired'
  ! fm_wake_result_retired obligation:ready-result-demo || fail 'the replaced obligation retired'
  rm -f -- "$STATE/.obligation-ready-result-demo"
  fm_wake_result_retired "$new" || fail 'a cleared ready result stayed consumable'
  fm_wake_result_retired obligation:ready-result-demo || fail 'a cleared result obligation stayed consumable'
  ln -s /nonexistent "$STATE/.obligation-ready-result-demo"
  ! fm_wake_result_retired "$new" || fail 'an unsafe obligation marker was judged cleared'
  pass 'ready result rows live exactly as long as their obligation identity'
)

# Native receivers never run the drain, so the delivery snapshot itself sheds
# rows nobody can consume (14 phantom rows held the 12 Dec p95 at 1226 s).
test_native_snapshot_purges_retired_rows() (
  local dir
  dir=$(make_case snapshot-purge)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_DIAGNOSTICS=1
  mkdir -p "$FM_HOME" "$dir/state/primary-actions/demo"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  printf '1\n1\nid\n' > "$STATE/.obligation-status-live"
  {
    printf '1\t1\tcheck\tprimary-action:demo:gone\tcheck: gone\n'
    printf '1\t2\tcheck\tobligation:status-cleared\tcheck: cleared\n'
    printf '1\t3\tcheck\tobligation:status-live\tcheck: live\n'
    printf '1\t4\tcheck\tobligation:status-shown\tcheck: shown\n'
  } > "$FM_WAKE_QUEUE"
  printf '1-1 0 1\n1-2 0 1\n1-3 0 1\n1-4 0 1\n' > "$STATE/.wake-presented"
  printf '4 abc 1.2.x\n' > "$STATE/.wake-scoped-presentations"
  fm_wake_delivery_snapshot main | jq -es 'map(.sequence) == ["3"]' >/dev/null ||
    fail 'the native snapshot offered a retired row'
  [ "$(cut -f2 "$FM_WAKE_QUEUE" | tr '\n' ' ')" = '3 4 ' ] ||
    fail "the snapshot kept dead rows or dropped live ones: $(cut -f2 "$FM_WAKE_QUEUE" | tr '\n' ' ')"
  [ "$(cut -d' ' -f1 "$STATE/.wake-presented" | tr '\n' ' ')" = '1-3 1-4 ' ] ||
    fail "purged rows kept their attention clock: $(tr '\n' ' ' < "$STATE/.wake-presented")"
  ln "$FM_WAKE_QUEUE" "$dir/queue-before" || fail 'cannot link the queue'
  fm_wake_delivery_snapshot main >/dev/null || fail 'a second snapshot failed'
  [ "$FM_WAKE_QUEUE" -ef "$dir/queue-before" ] ||
    fail 'a snapshot with nothing to purge rewrote the queue'
  pass 'a native snapshot sheds retired rows, keeps live and shown ones, and leaves a clean queue alone'
)

# A Stop delivers due rows itself only while a downtime episode is open, the
# same precondition its rewake commit requires.
test_stop_delivery_due_needs_an_open_episode() (
  local dir
  dir=$(make_case stop-due)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state"
  mkdir -p "$FM_HOME"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  printf '1\n1\nid\n' > "$STATE/.obligation-status-live"
  printf '1\t1\tcheck\tobligation:status-live\tcheck: live\n' > "$FM_WAKE_QUEUE"
  ! fm_wake_stop_delivery_due || fail 'due rows were delivered without a downtime episode'
  printf 'announced:downtime:fixture-generation\n' > "$STATE/.watcher-down"
  fm_wake_stop_delivery_due || fail 'an announced episode did not deliver due rows'
  : > "$FM_WAKE_QUEUE"
  ! fm_wake_stop_delivery_due || fail 'an empty queue was reported due'
  pass 'a Stop delivers due rows only during an open downtime episode'
)

test_resolved_subjects_retire
test_ready_result_rows_follow_their_obligation
test_native_snapshot_purges_retired_rows
test_stop_delivery_due_needs_an_open_episode
test_unread_reminder_is_not_queued_twice
test_unchanged_reminders_back_off_to_the_cap
test_main_drain_sheds_dead_rows_but_keeps_the_presented_one
