#!/usr/bin/env bash
# tests/fm-wake-drain-open-decisions.test.sh - behavior tests for the OPEN
# DECISIONS section bin/fm-wake-drain.sh prints on every drain (including the
# empty-queue fast path). The section is pure wiring around
# fm-classify-lib.sh's status_open_decisions fold (the ONE authoritative
# open/resolved statement); these tests exercise the real drain script over
# crafted status logs and assert on its printed output, not on the fold's own
# source text.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-open-decisions-tests)

unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
export HOME="$TMP_ROOT/user-home" FM_HOME="$TMP_ROOT/default-home"
mkdir -p "$HOME" "$FM_HOME/state" "$FM_HOME/data" "$FM_HOME/config"

test_technical_blocker_keeps_an_action_owner() {
  local dir state out
  dir=$(make_case technical-owner)
  state="$dir/state"
  printf 'blocked [key=provenance]: authenticated native binding unavailable; standalone lab is possible\n' > "$state/producer.status"
  printf 'blocked [key=producer]: waiting for producer\nworking: preserved branch\n' > "$state/consumer.status"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null) || fail 'technical blocker drain failed'
  assert_contains "$out" 'owner=firstmate for triage' 'unresolved technical work has no triage owner'
  assert_contains "$out" 'assign the next action and its owner' 'blocker produced no actionable obligation'
  assert_contains "$out" 'route a dependency to a named worker' 'dependency handling is missing'
  assert_contains "$out" 'status alone is not a human gate' 'technical block was conflated with a human gate'
  assert_contains "$out" 'producer [key=provenance] blocked:' 'producer blocker was lost'
  assert_contains "$out" 'consumer [key=producer] blocked:' 'buried dependency was lost'
  [ ! -e "$FM_HOME/data/backlog.md" ] || fail 'triage presentation invented a captain call'
  pass 'technical and dependency blocks surface with a supervisor action obligation without fabricating a human gate'
}

test_paused_firstmate_wait_surfaces_as_open_decision() {
  local dir state out
  dir=$(make_case paused-firstmate)
  state="$dir/state"
  printf 'paused [key=main-fix]: waiting for dependency repair in main before rebase\n' > "$state/waiter.status"
  printf 'working: unrelated progress\n' >> "$state/waiter.status"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null) || fail 'main-wait drain failed'
  assert_contains "$out" 'waiter [key=main-fix] needs-decision:' 'main wait was lost from open decisions'
  assert_contains "$out" 'waiting for dependency repair in main before rebase' 'main wait lost its condition'
  printf 'resolved [key=main-fix]: dependency landed and worker resumed\n' >> "$state/waiter.status"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null) || fail 'resolved main-wait drain failed'
  assert_not_contains "$out" 'waiter [key=main-fix] needs-decision:' 'resolved main wait still surfaced'
  pass 'paused main dependency survives progress and reaches the supervisor open-decision drain'
}

test_paused_firstmate_wait_surfaces_as_open_decision

test_named_jobs_do_not_request_a_decision() {
  local dir state out cursor
  dir=$(make_case named-jobs)
  state="$dir/state"
  printf 'paused [at=100]: waiting on comparison (must fail on main) [wait-job=base]\n' > "$state/compare.status"
  printf 'paused [at=101]: waiting for tests (same failure on main) [wait-job=branch]\n' > "$state/check.status"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN") || fail 'job wait drain failed'
  assert_not_contains "$out" 'OPEN DECISIONS' 'a job description asked for a decision'
  # Before the change a cursor could keep that false request indefinitely.
  cursor="$state/.compare.open-decisions-cursor"
  sed 's/^version=[0-9]*:/version=14:/' "$cursor" > "$dir/legacy" || fail 'no job cursor'
  printf 'default\tneeds-decision\twaiting on comparison (must fail on main) [wait-job=base]' >> "$dir/legacy"
  mv "$dir/legacy" "$cursor"
  printf 'needs-decision: pick the fix\n' >> "$state/check.status"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN") || fail 'explicit decision drain failed'
  assert_contains "$out" 'check needs-decision: pick the fix' 'the next genuine request was lost'
  assert_not_contains "$out" 'compare needs-decision' 'the old cursor resurrected a job wait'
  pass 'the decision drain ignores job waits and still surfaces a later real request'
}

test_named_jobs_do_not_request_a_decision

test_buried_decision_still_surfaces() {
  local dir state out
  dir=$(make_case buried)
  state="$dir/state"
  out="$dir/drain.out"
  # The needs-decision line sits under later routine and unrelated-key lines,
  # exactly the burial scenario the fix targets: last-line-only reads would
  # show "resolved [key=other]" and hide the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task1.status"
  printf 'working: continuing other work\n' >> "$state/task1.status"
  printf 'resolved [key=other]: unrelated decision closed\n' >> "$state/task1.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a buried decision"

  grep -F 'OPEN DECISIONS' "$out" >/dev/null || fail "buried decision produced no OPEN DECISIONS section"
  grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "buried needs-decision was not surfaced with its task, key, and note"
  grep -F "close one by answering it: bin/fm-send.sh <task> --resolve-key <key>" "$out" >/dev/null \
    || fail "open section is missing the answerer-closes hint"
  pass "a needs-decision buried under later routine/other-key lines still reports as open"
}

test_explicit_resolution_closes_it() {
  local dir state out
  dir=$(make_case resolved)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task2.status"
  printf 'resolved [key=api-shape]: went with REST\n' >> "$state/task2.status"
  printf 'done: shipped\n' >> "$state/task2.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an explicit resolution"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "an explicitly resolved decision still printed as open: $(cat "$out")"
  fi
  pass "an explicit resolved [key=X] closes the keyed decision"
}

test_reserved_key_namespace_is_owned_by_its_library() {
  local dir state out
  dir=$(make_case reserved-key)
  state="$dir/state"
  out="$dir/drain.out"
  # `pending-reply-<id>` names a decision bin/fm-pending-reply-lib.sh raises and
  # is the only writer that closes it. Every writer reaches this same stream - a
  # local mate appends into it directly, and a remote mate's lines are mirrored
  # into it verbatim - so another writer must not be able to take that key over
  # or clear it just by naming it.
  printf 'blocked [key=pending-reply-abcdef0123456789]: pending-reply-missed: task=ios pending-reply-id=abcdef0123456789 request=ship it\n' > "$state/task9.status"
  printf 'blocked [key=pending-reply-abcdef0123456789]: shipping is blocked on infra\n' >> "$state/task9.status"
  printf 'resolved [key=pending-reply-abcdef0123456789]: all good now\n' >> "$state/task9.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on reserved-key lines"

  grep -F 'pending-reply-id=abcdef0123456789' "$out" >/dev/null \
    || fail "a foreign resolution cleared a reserved decision it does not own: $(cat "$out")"
  if grep -F 'shipping is blocked on infra' "$out" >/dev/null; then
    fail "a foreign line took over a reserved decision key: $(cat "$out")"
  fi

  # The owner's own resolution, which speaks that namespace's vocabulary, closes it.
  printf 'resolved [key=pending-reply-abcdef0123456789]: pending-reply-resolved: task=ios pending-reply-id=abcdef0123456789 via=status\n' >> "$state/task9.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after the owner closed its decision"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the owner's own resolution did not close its reserved decision: $(cat "$out")"
  fi
  pass "a reserved decision key can only be opened or closed by its owning library"
}

test_later_unrelated_terminal_line_does_not_close_it() {
  local dir state out
  dir=$(make_case unrelated-terminal)
  state="$dir/state"
  out="$dir/drain.out"
  # A later done: with no matching [key=...] token opens/closes only the
  # "default" key; it must never clear the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task3.status"
  printf 'done: unrelated later milestone\n' >> "$state/task3.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an unrelated terminal line"

  grep -F 'task3' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "a later unrelated terminal line incorrectly cleared the open decision"
  pass "a later unrelated terminal line never clears an open decision"
}

test_no_open_decisions_prints_nothing() {
  local dir state out
  dir=$(make_case none-open)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'working: on it\n' > "$state/task4.status"
  printf 'resolved: shipped clean\n' > "$state/task5.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with no open decisions"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the empty case printed an OPEN DECISIONS section: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the empty case with no queued wakes was not silent: $(cat "$out")"
  pass "no open decisions across the fleet prints nothing"
}

test_open_decision_surfaces_even_with_an_unrelated_queued_wake() {
  local dir state out
  dir=$(make_case fleet-wide)
  state="$dir/state"
  out="$dir/drain.out"
  # task6 has a buried, still-open decision but generates NO new queue record
  # this turn; task7 is what actually wakes the drain. The fleet-wide scan
  # must still catch task6's decision alongside task7's own raw row.
  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$state/task6.status"
  printf 'working: continuing\n' >> "$state/task6.status"
  printf 'blocked: waiting on credentials\n' > "$state/task7.status"
  append_wake "$state" signal task7.status "blocked: waiting on credentials" \
    || fail "queueing the unrelated wake failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a mixed fleet"

  grep "$(printf '\tsignal\ttask7.status\t')" "$out" >/dev/null || fail "task7's own raw row is missing"
  grep -F 'task6' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "task6's buried decision was not surfaced even though only task7 queued a wake"
  pass "the open-decision section is fleet-wide, not scoped to this drain's own queued records"
}

test_buried_decision_surfaces_on_the_empty_queue_fast_path() {
  local dir state out
  dir=$(make_case empty-queue-fast-path)
  state="$dir/state"
  out="$dir/drain.out"
  # No wake is queued at all (the empty-queue exit), but the decision is still
  # open on disk - session-start relies on exactly this path.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task8.status"
  printf 'working: continuing\n' >> "$state/task8.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "empty-queue drain failed"

  grep -F 'task8' "$out" | grep -F '[key=api-shape]' >/dev/null \
    || fail "the empty-queue fast path did not surface a still-open decision"
  pass "a buried open decision surfaces even when the wake queue itself is empty"
}

test_status_symlink_is_not_followed() {
  local dir state out
  dir=$(make_case status-symlink)
  state="$dir/state"
  out="$dir/drain.out"
  mkdir -p "$dir/outside"
  printf 'needs-decision [key=local]: keep this visible\n' > "$state/local.status"
  printf 'needs-decision [key=foreign]: do not expose this\n' > "$dir/outside/foreign.status"
  ln -s ../outside/foreign.status "$state/linked.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a symlinked status file"

  grep -F 'local [key=local] needs-decision: keep this visible' "$out" >/dev/null \
    || fail "the valid local decision did not surface alongside a rejected status symlink"
  if grep -F 'do not expose this' "$out" >/dev/null; then
    fail "the fleet scan followed a status symlink outside the state directory"
  fi
  pass "the fleet-wide decision scan does not follow status symlinks"
}

# The per-item cut now comes from bin/fm-line-cap-lib.sh, shared with the
# session-start digest's status tails so one truncation marker means the same
# thing wherever an agent meets it. This pins the drain's own end of that
# contract: the lede survives, the marker appears, and the item still fits the
# section's per-item budget including the newline it is charged for.
test_over_long_decision_note_is_capped_with_a_marker() {
  local dir state out line longest
  dir=$(make_case long-note)
  state="$dir/state"
  out="$dir/drain.out"
  {
    printf 'needs-decision [key=api-shape]: pick REST or RPC'
    awk 'BEGIN { while (i++ < 200) printf " and-then-some" }'
    printf '\n'
  } > "$state/task-long.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on an over-long decision note"

  line=$(grep -F 'task-long' "$out")
  case "$line" in
    'task-long [key=api-shape] needs-decision: pick REST or RPC'*' [truncated]') : ;;
    *) fail "an over-long decision note was not capped with its lede intact: $line" ;;
  esac
  longest=${#line}
  [ "$longest" -le 219 ] || fail "a capped decision item ran $longest characters past its per-item budget"

  printf 'needs-decision [key=short]: brief enough to keep whole\n' > "$state/task-short.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a short decision note"
  grep -F 'task-short [key=short] needs-decision: brief enough to keep whole' "$out" >/dev/null \
    || fail "a decision note already under the cap was altered"
  if grep -F 'brief enough to keep whole [truncated]' "$out" >/dev/null; then
    fail "a decision note already under the cap was marked truncated"
  fi

  pass "an over-long open decision is cut to its per-item budget with the shared truncation marker"
}

test_worker_decision_presents_current_home_rules() {
  local dir state data out
  dir=$(make_case current-rule)
  state="$dir/state"
  data="$dir/data"
  mkdir -p "$data"
  printf 'The pilot retirement confirmation is "Retirement confirmed."\n' > "$data/captain.md"
  printf 'The piece owner delivers their result.\n' > "$data/captain-shared.md"
  printf 'needs-decision [key=confirmation]: What should I say to confirm pilot retirement?\n' > "$state/pilot.status"
  printf 'needs-decision [key=color]: Which color should the next view use?\n' >> "$state/pilot.status"
  out=$(FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" "$DRAIN" 2>/dev/null) || fail 'rule context drain failed'
  assert_contains "$out" 'The pilot retirement confirmation is "Retirement confirmed."' 'the wake did not present the current home rule'
  assert_contains "$out" 'The piece owner delivers their result.' 'the wake did not present the shared rule'
  assert_contains "$out" 'pilot [key=color] needs-decision:' 'decision without a rule was lost'
  printf 'The pilot retirement confirmation is "Pilot retired."\n' > "$data/captain.md"
  printf '%.12001d\n%s\n' 0 'End of the long rule' > "$data/captain-extra.md"
  out=$(FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" "$DRAIN" 2>/dev/null) || fail 'updated rule context drain failed'
  assert_contains "$out" 'The pilot retirement confirmation is "Pilot retired."' 'an already open decision did not get the updated rule'
  assert_not_contains "$out" 'Retirement confirmed.' 'the superseded rule was presented'
  assert_contains "$out" "read current rules directly from $data/captain-extra.md" 'oversized rules have no fallback'
  assert_not_contains "$out" '0000000000' 'an incomplete rule was presented'
  pass 'new and existing worker decisions receive the current home rules in their normal drain'
}

test_technical_blocker_keeps_an_action_owner
test_worker_decision_presents_current_home_rules
test_buried_decision_still_surfaces
test_over_long_decision_note_is_capped_with_a_marker
test_explicit_resolution_closes_it
test_later_unrelated_terminal_line_does_not_close_it
test_reserved_key_namespace_is_owned_by_its_library
test_no_open_decisions_prints_nothing
test_open_decision_surfaces_even_with_an_unrelated_queued_wake
test_buried_decision_surfaces_on_the_empty_queue_fast_path
test_status_symlink_is_not_followed
