#!/usr/bin/env bash
# tests/fm-send-inbox.test.sh - fm-send's inbox data plane.
#
# An ordinary text steer to a task recorded in this home no longer types its
# payload: fm-send appends a durable sequenced record to state/<id>.inbox/ and
# rings one constant self-describing doorbell line, best-effort. These tests
# drive the real fm-send executable over a stubbed tmux and pin:
#   1. The payload is durably recorded and never typed; only the doorbell
#      crosses the terminal, and the send exits 0 at enqueue.
#      The doorbell names the inbox once and never grows with the home's depth.
#   2. Multi-line steers are legal and round-trip byte-exact.
#   3. A re-send enqueues a NEW sequence and still never retypes a payload,
#      so the terminal can never truncate, garble, or duplicate a steer.
#   4. The composer pre-check is advisory: visibly pending text skips the ring
#      with a notice, and the steer is still durably sent (exit 0).
#   5. A failed doorbell is still a sent steer (exit 0, record durable): the
#      watcher's re-ring ladder owns delivery from the record on. A
#      fire-and-forget record whose ring did not land is owed one retry ring.
#   6. Carve-outs keep the typed plane: a leading "/" (any harness), a leading
#      "$" to codex, an explicit backend target, and the --key path.
#   7. A marked secondmate steer carries its marker + corr token in the record
#      body, and the pending-reply expectation is marked delivered at enqueue.
#   8. Pending-reply bookkeeping failure after enqueue never reports a
#      retryable send failure that could duplicate the durable instruction.
#   9. An unwritable inbox is a real local failure: nonzero exit, nothing
#      typed, and a just-created pending-reply expectation is discarded.
#  10. An empty or whitespace-only text steer is refused before anything is
#      marked, recorded, or typed - on the marked secondmate path that means
#      no marker-only record and no pending-reply expectation.
# Every case below that passes a literal `$...` message quotes it on purpose
# (the point is sending an unexpanded `$` line), so SC2016 is disabled.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

SEND="$ROOT/bin/fm-send.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-inbox)

# Stub tmux: logs literal typed text to FM_SEND_LOG and lets the submit and
# composer paths reach clean verdicts. FM_FAKE_TMUX_COMPOSER=pending renders a
# composer visibly holding text; FM_FAKE_TMUX_SEND_FAIL=1 fails send-keys.
make_stubs() { # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat >"$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ] && exit 1
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s\n' "${1:-}" >> "$FM_SEND_LOG"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ "${FM_FAKE_TMUX_COMPOSER:-}" = swallowed ] && [ -s "$FM_SEND_LOG" ]; then
      printf '\n❯ %s\n\n' "$(tail -1 "$FM_SEND_LOG")"
    elif [ "${FM_FAKE_TMUX_COMPOSER:-}" = pending ]; then
      printf '╭──────────────╮\n│ leftover txt │\n╰──────────────╯\n'
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) printf 'fm-t1\nwin\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat >"$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

setup_case() { # <name> [harness] -> echoes case dir with home/state + t1 meta
  local name=$1 harness=${2:-claude} dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/home/state"
  make_stubs "$dir" >/dev/null
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=$harness"
  printf '%s\n' "$dir"
}

run_send() { # <case-dir> <err-file> [env...] -- <fm-send args...>
  local dir=$1 err=$2
  shift 2
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$dir/send.log"
  env PATH="$dir/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
    FM_SEND_SETTLE=0 ${envs[@]+"${envs[@]}"} \
    "$SEND" "$@" >/dev/null 2>"$err"
}

record_body() { # <record>
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$2"
}

test_primary_assignment_keeps_the_original_key() (
  local dir home state output
  dir=$(setup_case primary-assignment); home="$dir/home"; state="$home/state"
  action_home() {
    env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      FM_ROOT_OVERRIDE="$home" FM_TASK_ID= FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 \
      "$@"
  }
  action() { action_home bash "$ROOT/bin/fm-primary-action.sh" "$@"; }
  # shellcheck disable=SC2016 # The watcher and wait declaration are child arguments.
  ready() { action_home bash -c '. "$1"; pause_primary_action_ready origin "$2" inspect' _ \
    "$ROOT/bin/fm-watch.sh" 'paused [at=1]: Verify [wait-action=inspect]'; }
  action open origin inspect 'Verify the result' || fail 'cannot record primary action'
  printf 'park_phase=parked\n' > "$state/t1.parked"
  if action assign origin inspect worker t1; then fail 'assignment relaunched a parked worker'; fi
  [ -f "$state/primary-actions/origin/inspect" ] || fail 'a refused assignment lost its original action'
  rm -f -- "$state/t1.parked"
  output=$(printf 'origin\tinspect\tworker\tt1\n' | action reconcile) || fail 'could not assign the open key'
  assert_contains "$output" 't1.inbox/001.msg' 'the assignment did not retain its durable inbox evidence'
  assert_contains "$(record_body _ "$state/t1.inbox/001.msg")" 'Acceptance: record a verified result for origin/inspect.' \
    'the assigned worker lost the original task and key'
  [ ! -e "$state/primary-actions/origin/inspect" ] || fail 'the assigned action stayed open'
  action assign origin inspect worker t1 >/dev/null || fail 'retry did not reuse the assignment receipt'
  [ ! -e "$state/t1.inbox/002.msg" ] || fail 'retry duplicated the assignment'
  if ready; then fail 'assignment alone released the origin worker'; fi
  action open origin inspect 'Verify the result' || fail 'producer retry failed'
  [ ! -e "$state/primary-actions/origin/inspect" ] || fail 'producer retry reopened an active assignment'
  output=$(action_home env FM_TASK_ID=t1 bash "$ROOT/bin/fm-primary-action.sh" resolve origin inspect \
    --evidence 'Tip abc1234 passed its focal suites') || fail 'the assigned worker could not report its result'
  assert_contains "$output" 'returned origin/inspect to the owning primary' 'the worker result did not return to the primary'
  assert_contains "$(cat "$state/primary-actions/origin/inspect")" 'Tip abc1234 passed its focal suites' \
    'the returned action lost the worker evidence'
  assert_contains "$(cat "$state/primary-actions/origin/.settled-inspect")" 'assigned-worker' 'a worker closed the assignment'
  if ready; then fail 'a worker result released the origin worker before the primary verified it'; fi
  action resolve origin inspect --evidence 'Verified result in report.md' >/dev/null || fail 'cannot complete assignment'
  [ ! -e "$state/primary-actions/origin/inspect" ] || fail 'completing the assignment left the returned action open'
  ready || fail 'the completed assignment did not release the origin worker'
  assert_contains "$(cat "$state/primary-actions/origin/.assignment-inspect")" 't1.inbox/001.msg' 'resolution lost the delegation receipt'
  assert_contains "$(cat "$state/primary-actions/origin/.settled-inspect")" 'Verified result in report.md' 'resolution lost its evidence'
  pass 'primary assignment records the original key in the worker inbox before closing it'
)

if [ "${FM_TEST_ONLY:-}" = test_primary_assignment_keeps_the_original_key ]; then
  test_primary_assignment_keeps_the_original_key
  exit $?
fi

test_primary_assignment_batches_durable_delivery() (
  local dir home state number key count real_mv legacy_message
  dir=$(setup_case assignment-batch); home="$dir/home"; state="$home/state"
  printf 'spawn_gen=first\n' >> "$state/t1.meta"
  fm_write_meta "$state/t2.meta" 'window=sess:fm-t2' 'kind=ship' 'harness=claude' 'spawn_gen=other'
  sed 's/fm-t1\\nwin/fm-t1\\nfm-t2\\nwin/' "$dir/fakebin/tmux" > "$dir/tmux"
  mv "$dir/tmux" "$dir/fakebin/tmux"
  chmod +x "$dir/fakebin/tmux"
  action() {
    env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      FM_ROOT_OVERRIDE="$home" FM_TASK_ID= FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 \
      bash "$ROOT/bin/fm-primary-action.sh" "$@"
  }
  for number in {1..26}; do
    printf -v key 'item-%02d' "$number"
    action open origin "$key" "Verify result $number" || fail 'cannot prepare the assignment fixture'
    printf 'origin\t%s\tworker\tt1\n' "$key" >> "$dir/batch.tsv"
    if [ "$number" = 13 ]; then
      action open origin other 'Verify the other result' || fail 'cannot prepare the second destination'
      action open origin documented 'Verify the documented result' || fail 'cannot prepare the independent resolution'
      printf '%s\n' $'origin\tother\tworker\tt2' $'origin\tdocumented\tresolve\tVerified in the report' \
        $'origin\titem-01\tworker\tt1' >> "$dir/batch.tsv"
    fi
  done
  real_mv=$(command -v mv)
  cat > "$dir/fakebin/mv" <<'FAULT'
#!/usr/bin/env bash
case "${4:-}" in
  */.settled-item-02) [ "${ASSIGNMENT_INTERRUPT:-0}" != 1 ] || exit 1 ;;
  */.worker-assignment-before-send)
    if [ "${ASSIGNMENT_SWAP_META:-0}" = 1 ]; then
      "$ASSIGNMENT_REAL_MV" "$ASSIGNMENT_NEXT_META" "$ASSIGNMENT_CURRENT_META" || exit 1
    fi ;;
esac
exec "$ASSIGNMENT_REAL_MV" "$@"
FAULT
  chmod +x "$dir/fakebin/mv"
  export ASSIGNMENT_REAL_MV="$real_mv"
  if ASSIGNMENT_INTERRUPT=1 action reconcile < "$dir/batch.tsv" >/dev/null; then
    fail 'the per-key receipt fault did not interrupt settlement'
  fi
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "26 actions for the same worker produced $count inbox messages"
  assert_contains "$(cat "$state/primary-actions/origin/.settled-other")" 't2.inbox/001.msg' 'partial failure blocked the other recipient'
  assert_contains "$(cat "$state/primary-actions/origin/.settled-documented")" 'Verified in the report' 'partial failure blocked an independent resolution'
  [ -f "$state/primary-actions/origin/.settled-item-01" ] || fail 'the interrupted batch did not settle its first action'
  [ -f "$state/primary-actions/origin/item-02" ] || fail 'the interrupted action was lost without a receipt'
  # A successor must recover the original durable receipt even if the worker
  # already moved it to handled and only the missing action is retried.
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/"
  sed 's/^spawn_gen=first$/spawn_gen=second/' "$state/t1.meta" > "$dir/next.meta"
  mv "$dir/next.meta" "$state/t1.meta"
  printf 'origin\titem-02\tworker\tt1\n' | action reconcile >/dev/null || fail 'cannot recover the partial batch'
  action reconcile < "$dir/batch.tsv" >/dev/null || fail 'cannot replay the complete batch'
  [ ! -e "$state/t1.inbox/002.msg" ] || fail 'retry sent a duplicate to the replacement generation'
  count=$(record_body _ "$state/t1.inbox/handled/001.msg" | awk '/^\[action=item-/ { count++ } END { print count+0 }')
  [ "$count" = 26 ] || fail "shared message contains $count action keys"
  for number in {1..26}; do
    printf -v key 'item-%02d' "$number"
    [ ! -e "$state/primary-actions/origin/$key" ] || fail "action $key remained open"
    assert_contains "$(cat "$state/primary-actions/origin/.settled-$key")" 't1.inbox/001.msg' "action $key lost its receipt"
  done
  pass '26 primary actions share one durable message and recover partial settlement across a generation change'

  action open origin before-send 'Verify a result before delivery' || fail 'cannot prepare the generation fence'
  sed 's/^spawn_gen=second$/spawn_gen=third/' "$state/t1.meta" > "$dir/next.meta"
  if ASSIGNMENT_SWAP_META=1 ASSIGNMENT_CURRENT_META="$state/t1.meta" ASSIGNMENT_NEXT_META="$dir/next.meta" \
    action assign origin before-send worker t1 >/dev/null; then
    fail 'delivery crossed a recipient generation change'
  fi
  [ ! -e "$state/t1.inbox/002.msg" ] && [ -f "$state/primary-actions/origin/before-send" ] ||
    fail 'the fenced delivery wrote to the replacement or lost its action'
  if action assign origin before-send worker t1 >/dev/null; then
    fail 'retry silently retargeted an undelivered intent'
  fi
  [ ! -e "$state/t1.inbox/002.msg" ] || fail 'retry crossed the generation fence'
  action assign origin before-send worker t1 >/dev/null || fail 'cannot explicitly assign to the current generation'
  assert_contains "$(cat "$state/primary-actions/origin/.settled-before-send")" 't1.inbox/002.msg' 'the fresh assignment lost its receipt'
  pass 'a changed generation fences delivery and leaves the action available for a fresh assignment'

  action open origin legacy 'Verify the previous delivery' || fail 'cannot prepare the legacy action'
  legacy_message='[action=legacy] origin/legacy: Verify the previous delivery. Acceptance: record a verified result for origin/legacy.'
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_task_inbox_write_idempotent "$2" t1 "$3"' _ \
    "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$legacy_message" >/dev/null || fail 'cannot deposit the legacy message'
  action assign origin legacy worker t1 >/dev/null || fail 'cannot recover a legacy single-action delivery'
  assert_contains "$(cat "$state/primary-actions/origin/.settled-legacy")" 't1.inbox/003.msg' 'legacy delivery lost its original receipt'
  [ ! -e "$state/t1.inbox/004.msg" ] || fail 'the upgrade duplicated the legacy delivery'
  pass 'an interrupted single-action delivery from the previous format keeps its message'
)

if [ "${FM_TEST_ONLY:-}" = test_primary_assignment_batches_durable_delivery ]; then
  test_primary_assignment_batches_durable_delivery
  exit $?
fi

test_local_review_returns_changes_to_the_owner() (
  local dir home state repo head
  dir=$(setup_case review-changes); home="$dir/home"; state="$home/state"; repo="$dir/repo"
  mkdir -p "$repo" "$home/data"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'BACKLOG'
## In flight

- [ ] t1 - Local delivery (kind: ship)
- [ ] reviewer - Independent review (kind: scout)

## Queued

## Done
BACKLOG
  git -C "$repo" init -q || fail 'cannot initialize review fixture'
  git -C "$repo" -c user.email=example@example.invalid -c user.name=Fixture commit -qm delivery --allow-empty ||
    fail 'cannot prepare reviewed revision'
  head=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" branch fm/t1 "$head" || fail 'cannot name head for review'
  printf 'mode=local-only\nproject=%s\nspawn_gen=delivery-1\n' "$repo" >> "$state/t1.meta"
  printf 'kind=scout\nspawn_gen=reviewer-1\n' > "$state/reviewer.meta"
  run() {
    env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FM_ROOT_OVERRIDE="$home" \
      FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 "$@"
  }
  review() { run bash "$ROOT/bin/fm-local-review.sh" "$@"; }
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Pending review' >/dev/null || fail 'cannot hold delivery'
  FM_TASK_ID='' review link t1 "$head" reviewer first || fail 'cannot link review'
  FM_TASK_ID=reviewer review verdict t1 "$head" first changes 'First review evidence.' || fail 'cannot save changes verdict'
  run bash "$ROOT/bin/fm-tasks-axi.sh" unhold t1 >/dev/null || fail 'cannot retire first review'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Pending review' >/dev/null || fail 'cannot recreate review hold'
  review --reconcile t1 || fail 'cannot reconcile replaced hold'
  [ ! -e "$state/t1.inbox/001.msg" ] || fail 'the old changes verdict returned the newly held delivery'
  FM_TASK_ID='' review link t1 "$head" reviewer second || fail 'cannot link second review'
  if FM_TASK_ID=reviewer review verdict t1 "$head" first changes 'First review evidence.'; then
    fail 'a late changes verdict reached the second review'
  fi
  FM_TASK_ID=reviewer review verdict t1 "$head" second changes 'Fix the observed data loss.' || fail 'cannot save current changes verdict'
  review --reconcile t1 || fail 'cannot reconcile changes verdict'
  assert_contains "$(record_body _ "$state/t1.inbox/001.msg")" "Independent review requested changes for $head." \
    'the owner did not get a durable return for the correct revision'
  if review approved t1 "$head"; then fail 'the rejected revision became eligible for landing'; fi
  review --reconcile t1 || fail 'cannot replay changes verdict'
  [ ! -e "$state/t1.inbox/002.msg" ] || fail 'the changes verdict was sent again'
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/" || fail 'cannot acknowledge second review'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Pending review' >/dev/null || fail 'cannot hold for third review'
  FM_TASK_ID='' review link t1 "$head" reviewer third || fail 'cannot link third review'
  FM_TASK_ID=reviewer review verdict t1 "$head" third changes 'Fix the observed data loss.' || fail 'cannot save identical evidence for third review'
  review --reconcile t1 || fail 'cannot reconcile third review'
  assert_contains "$(record_body _ "$state/t1.inbox/002.msg")" 'Review instance: third.' 'the third review reused the acknowledged message'
  review --reconcile t1 || fail 'cannot replay third review'
  [ ! -e "$state/t1.inbox/003.msg" ] || fail 'the third review was sent again'
  pass 'a changes verdict reaches the delivery owner once and leaves automatic landing gated'

  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review before the outage' >/dev/null ||
    fail 'cannot hold the delivery before the inbox outage'
  FM_TASK_ID='' review link t1 "$head" reviewer fourth || fail 'cannot link the review before the outage'
  FM_TASK_ID=reviewer review verdict t1 "$head" fourth changes 'Evidence from the released revision.' ||
    fail 'cannot record the return before the outage'
  mv "$state/t1.inbox" "$dir/inbox-before-outage" || fail 'cannot simulate an unwritable inbox'
  printf 'not a directory\n' > "$state/t1.inbox"
  if review --reconcile t1; then fail 'the reconciliation ignored the failed inbox write'; fi
  assert_contains "$(run bash "$ROOT/bin/fm-tasks-axi.sh" show t1)" 'held: no' 'the failed send did not follow release'
  local record="$state/local-reviews/t1.json"
  jq 'del(.returns)' "$record" > "$dir/old-review.json" || fail 'cannot prepare the previous record format'
  mv "$dir/old-review.json" "$record" || fail 'cannot install the previous record format'
  git -C "$repo" -c user.email=example@example.invalid -c user.name=Fixture commit -qm successor --allow-empty ||
    fail 'cannot prepare the next revision'
  local next_head
  next_head=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" branch -f fm/t1 "$next_head" || fail 'cannot update the delivery tip'
  mv "$state/t1.inbox" "$dir/inbox-fault" || fail 'cannot remove the simulated outage'
  mv "$dir/inbox-before-outage" "$state/t1.inbox" || fail 'cannot recover the inbox'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review of the next revision' >/dev/null ||
    fail 'cannot hold the next revision'
  FM_TASK_ID='' review link t1 "$next_head" reviewer fifth || fail 'cannot link the next revision while a return is pending'
  # shellcheck disable=SC2016 # The isolated watcher gets its path as an argument.
  run bash -c '. "$1"; local_review_tick; wait' _ "$ROOT/bin/fm-watch.sh" || fail 'cannot retry returns from the watcher'
  review --reconcile t1 || fail 'cannot reconcile the same return twice'
  local returned
  returned=$(record_body _ "$state/t1.inbox/003.msg")
  assert_contains "$returned" "requested changes for $head." 'the old tip was lost from the return'
  assert_contains "$returned" 'Review instance: fourth. Evidence: Evidence from the released revision.' 'the accepted return was lost'
  [ ! -e "$state/t1.inbox/004.msg" ] || fail 'a recovered return was duplicated'
  assert_contains "$(run bash "$ROOT/bin/fm-tasks-axi.sh" show t1)" 'fm-review=fifth' 'the old return modified the new hold'
  pass 'a failed return survives a different review and is delivered once to the same worker'

  FM_TASK_ID=reviewer review verdict t1 "$next_head" fifth changes 'Evidence before approval.' ||
    fail 'cannot record a return before approval'
  mv "$state/t1.inbox" "$dir/inbox-before-outage" || fail 'cannot simulate a second inbox outage'
  printf 'not a directory\n' > "$state/t1.inbox"
  if review --reconcile t1; then fail 'the second inbox failure did not defer the return'; fi
  git -C "$repo" -c user.email=example@example.invalid -c user.name=Fixture commit -qm corrected --allow-empty ||
    fail 'cannot prepare a different revision for approval'
  next_head=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" branch -f fm/t1 "$next_head" || fail 'cannot publish the corrected revision'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review before landing' >/dev/null ||
    fail 'cannot hold the delivery before approval'
  FM_TASK_ID='' review link t1 "$next_head" reviewer sixth || fail 'cannot link the approval after a return'
  FM_TASK_ID=reviewer review verdict t1 "$next_head" sixth approve 'Approval evidence.' || fail 'cannot approve the next review'
  if review --reconcile t1; then fail 'the approval hid the failed return'; fi
  if review approved t1 "$next_head"; then fail 'an undelivered return allowed the delivery to land'; fi
  mv "$state/t1.inbox" "$dir/second-inbox-fault" || fail 'cannot remove the second simulated outage'
  mv "$dir/inbox-before-outage" "$state/t1.inbox" || fail 'cannot recover the second inbox outage'
  review --reconcile t1 || fail 'cannot retry the return after approval'
  assert_contains "$(record_body _ "$state/t1.inbox/004.msg")" 'Review instance: fifth.' 'the approval lost the previous return'
  review approved t1 "$next_head" || fail 'the confirmed return still prevented landing'
  pass 'automatic landing waits for accepted returns while their recipient can still receive them'

  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review before relaunch' >/dev/null ||
    fail 'cannot hold the delivery before relaunch'
  FM_TASK_ID='' review link t1 "$next_head" reviewer seventh || fail 'cannot link the review before relaunch'
  FM_TASK_ID=reviewer review verdict t1 "$next_head" seventh changes 'Evidence for the previous generation.' ||
    fail 'cannot record the return before relaunch'
  mv "$state/t1.inbox" "$dir/inbox-before-outage" || fail 'cannot simulate the inbox outage before relaunch'
  printf 'not a directory\n' > "$state/t1.inbox"
  if review --reconcile t1; then fail 'the inbox failure before relaunch did not defer the return'; fi
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Replacement before relaunch' >/dev/null ||
    fail 'cannot hold the replacement before relaunch'
  FM_TASK_ID='' review link t1 "$next_head" reviewer eighth || fail 'cannot link the replacement before relaunch'
  mv "$state/t1.inbox" "$dir/relaunch-inbox-fault" || fail 'cannot remove the relaunch inbox outage'
  mv "$dir/inbox-before-outage" "$state/t1.inbox" || fail 'cannot recover the relaunch inbox outage'
  sed 's/^spawn_gen=delivery-1$/spawn_gen=delivery-2/' "$state/t1.meta" > "$dir/relaunched.meta" ||
    fail 'cannot prepare the new recipient generation'
  mv "$dir/relaunched.meta" "$state/t1.meta" || fail 'cannot update the recipient generation'
  # shellcheck disable=SC2016 # The isolated watcher gets fixture paths as arguments.
  run bash -c '
    . "$1"
    attempts=$2
    review_bin=$3
    local_review_reconcile() {
      printf "%s\n" "$1" >> "$attempts"
      bash "$review_bin" --reconcile "$1"
    }
    local_review_tick
    wait
    local_review_tick
    wait
  ' _ "$ROOT/bin/fm-watch.sh" "$dir/reconcile-attempts" "$ROOT/bin/fm-local-review.sh" ||
    fail 'cannot run the watcher after relaunch'
  [ "$(cat "$dir/reconcile-attempts")" = t1 ] || fail 'a second pass retried the same ineligible return'
  [ ! -e "$state/t1.inbox/005.msg" ] || fail 'the previous return went to the replacement generation'
  local receipt
  receipt=$(jq -ec '.undelivered_returns[] | select(.instance == "seventh")' "$record") ||
    fail 'the previous return has no undelivered receipt'
  jq -e --arg head "$next_head" '
    .head == $head and .generation == "delivery-1" and .observed_generation == "delivery-2" and
    .evidence == "Evidence for the previous generation." and .result == "recipient-generation-changed"
  ' <<< "$receipt" >/dev/null || fail 'the receipt lost the original recipient, revision or evidence'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review after relaunch' >/dev/null ||
    fail 'cannot hold the delivery after relaunch'
  FM_TASK_ID='' review link t1 "$next_head" reviewer ninth || fail 'cannot link the review after relaunch'
  [ "$(jq -ec '.undelivered_returns[] | select(.instance == "seventh")' "$record")" = "$receipt" ] ||
    fail 'the new link did not keep the undelivered receipt'
  assert_contains "$(run bash "$ROOT/bin/fm-tasks-axi.sh" show t1)" 'fm-review=ninth' 'the previous return changed the new hold'
  pass 'a replacement recipient leaves one durable result without repeating the attempt'

  FM_TASK_ID=reviewer review verdict t1 "$next_head" ninth changes 'Evidence before a direct replacement.' ||
    fail 'cannot record the return before a direct replacement'
  mv "$state/t1.inbox" "$dir/inbox-before-outage" || fail 'cannot simulate the direct replacement inbox outage'
  printf 'not a directory\n' > "$state/t1.inbox"
  if review --reconcile t1; then fail 'the direct replacement fixture did not defer the return'; fi
  mv "$state/t1.inbox" "$dir/direct-inbox-fault" || fail 'cannot remove the direct replacement inbox outage'
  mv "$dir/inbox-before-outage" "$state/t1.inbox" || fail 'cannot recover the direct replacement inbox outage'
  sed 's/^spawn_gen=delivery-2$/spawn_gen=delivery-3/' "$state/t1.meta" > "$dir/relaunched.meta" ||
    fail 'cannot prepare the next recipient generation'
  mv "$dir/relaunched.meta" "$state/t1.meta" || fail 'cannot replace the recipient generation again'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Next review after relaunch' >/dev/null ||
    fail 'cannot hold the delivery before the direct replacement'
  FM_TASK_ID='' review link t1 "$next_head" reviewer tenth || fail 'cannot link before the watcher sees the relaunch'
  jq -e '
    .returns == [] and
    (.undelivered_returns | map(.instance) == ["seventh", "ninth"]) and
    (.undelivered_returns[1] |
      .generation == "delivery-2" and .observed_generation == "delivery-3" and
      .evidence == "Evidence before a direct replacement." and .result == "recipient-generation-changed")
  ' "$record" >/dev/null || fail 'the direct replacement lost the undelivered return'
  [ ! -e "$state/t1.inbox/005.msg" ] || fail 'the direct replacement received a superseded return'
  pass 'a new link settles a superseded return before the watcher polls'

  local real_mv
  real_mv=$(command -v mv)
  cat > "$dir/fakebin/mv" <<'FAULT'
#!/usr/bin/env bash
if [ "${REVIEW_FAIL_SAVE:-0}" = 1 ] && [ "${4:-}" = "$REVIEW_RECORD" ] &&
  jq -e '.processed == true' "$3" >/dev/null; then
  exit 1
fi
exec "$REVIEW_REAL_MV" "$@"
FAULT
  chmod +x "$dir/fakebin/mv"
  export REVIEW_RECORD="$record" REVIEW_REAL_MV="$real_mv"
  FM_TASK_ID=reviewer review verdict t1 "$next_head" tenth changes 'Evidence already in the inbox.' ||
    fail 'cannot record the return before a failed review save'
  if REVIEW_FAIL_SAVE=1 review --reconcile t1; then fail 'the review save fault did not occur'; fi
  assert_contains "$(record_body _ "$state/t1.inbox/005.msg")" 'Review instance: tenth.' 'the inbox write did not precede the fault'
  sed 's/^spawn_gen=delivery-3$/spawn_gen=delivery-4/' "$state/t1.meta" > "$dir/relaunched.meta" ||
    fail 'cannot prepare relaunch with a pending message'
  mv "$dir/relaunched.meta" "$state/t1.meta" || fail 'cannot relaunch with a pending message'
  review --reconcile t1 || fail 'cannot recover the release with a pending message'
  jq -e '.processed == true and (.undelivered_returns | map(.instance) == ["seventh", "ninth"])' "$record" >/dev/null ||
    fail 'the pending inbox receipt was misclassified as an undelivered return'
  [ ! -e "$state/t1.inbox/006.msg" ] || fail 'reconciliation duplicated a pending message'
  pass 'the pending inbox receipt survives a failed review save and recipient change'

  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review before acknowledging the return' >/dev/null ||
    fail 'cannot hold the delivery before the acknowledgement case'
  FM_TASK_ID='' review link t1 "$next_head" reviewer eleventh || fail 'cannot link the acknowledgement case'
  FM_TASK_ID=reviewer review verdict t1 "$next_head" eleventh changes 'Evidence acknowledged before relaunch.' ||
    fail 'cannot record the acknowledged return'
  if REVIEW_FAIL_SAVE=1 review --reconcile t1; then fail 'the acknowledged review save fault did not occur'; fi
  assert_contains "$(record_body _ "$state/t1.inbox/006.msg")" 'Review instance: eleventh.' 'the acknowledged case did not write its message'
  mv "$state/t1.inbox/006.msg" "$state/t1.inbox/handled/" || fail 'cannot acknowledge before relaunch'
  sed 's/^spawn_gen=delivery-4$/spawn_gen=delivery-5/' "$state/t1.meta" > "$dir/relaunched.meta" ||
    fail 'cannot prepare relaunch with an acknowledged message'
  mv "$dir/relaunched.meta" "$state/t1.meta" || fail 'cannot relaunch with an acknowledged message'
  local handled_receipt="$state/t1.inbox/handled/006.msg"
  chmod 000 "$handled_receipt" || fail 'cannot induce a receipt read error'
  if [ -r "$handled_receipt" ]; then
    # A privileged test runner can bypass mode bits. Keep the same directory
    # entry present but unopenable as a receipt in that environment.
    mv "$handled_receipt" "$dir/receipt-before-outage" || fail 'cannot stage the privileged receipt fixture'
    mkdir "$handled_receipt" || fail 'cannot induce a receipt read error for a privileged test runner'
  fi
  review --reconcile t1 || fail 'cannot defer a review with an unreadable receipt'
  jq -e '.processed != true and (.undelivered_returns | map(.instance) == ["seventh", "ninth"])' "$record" >/dev/null ||
    fail 'an unreadable receipt was classified as absent instead of waiting'
  if [ -d "$handled_receipt" ]; then
    rmdir "$handled_receipt" || fail 'cannot remove the receipt fixture directory'
    mv "$dir/receipt-before-outage" "$handled_receipt" || fail 'cannot restore the receipt'
  fi
  chmod 600 "$handled_receipt" || fail 'cannot restore receipt permissions'
  run bash "$ROOT/bin/fm-tasks-axi.sh" hold t1 --kind external --reason 'Review after acknowledging the return' >/dev/null ||
    fail 'cannot hold the delivery after acknowledgement'
  FM_TASK_ID='' review link t1 "$next_head" reviewer twelfth || fail 'cannot link before the watcher checks the acknowledged message'
  review --reconcile t1 || fail 'cannot check the link after recovering the acknowledged receipt'
  jq -e '.returns == [] and (.undelivered_returns | map(.instance) == ["seventh", "ninth"])' "$record" >/dev/null ||
    fail 'the new link misclassified the acknowledged receipt as undelivered'
  [ ! -e "$state/t1.inbox/007.msg" ] || fail 'the acknowledged return was enqueued again'
  assert_contains "$(run bash "$ROOT/bin/fm-tasks-axi.sh" show t1)" 'fm-review=twelfth' 'the acknowledged message changed the new hold'
  pass 'the new link keeps the acknowledged inbox receipt after a failed review save'
)

if [ "${FM_TEST_ONLY:-}" = test_local_review_returns_changes_to_the_owner ]; then
  test_local_review_returns_changes_to_the_owner
  exit $?
fi

test_parked_record_with_live_agent_still_rings() {
  local dir err phase
  for phase in stopping parked; do
    dir=$(setup_case "parked-live-$phase")
    err="$dir/send.err"
    cat >"$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" -t "*) printf '100 100 100 claude\n' ;;
  *" -p "*) printf 'claude\n' ;;
esac
SH
    chmod +x "$dir/fakebin/ps"
    printf 'park_phase=%s\n' "$phase" > "$dir/home/state/t1.parked"
    run_send "$dir" "$err" -- t1 'worker is alive and idle' \
      || fail "a $phase parked record over a live agent must still deliver: $(cat "$err")"
    assert_contains "$(cat "$dir/send.log")" 'Firstmate instruction waiting' "doorbell not typed ($phase)"
    [ -f "$dir/home/state/t1.parked" ] || fail "the parked record was discarded ($phase)"
  done
  pass 'fm-send: a parked record over a live agent rings it instead of failing resume'
}

test_text_steer_rides_inbox() {
  local dir err rc rec body typed
  dir=$(setup_case rides)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "please rebase onto main"
  rc=$?
  expect_code 0 "$rc" "an inbox-plane steer should exit 0 at enqueue"
  rec="$dir/home/state/t1.inbox/001.msg"
  [ -f "$rec" ] || fail "the steer was not durably recorded at $rec"
  body=$(record_body _ "$rec")
  [ "$body" = "please rebase onto main" ] || fail "the recorded body differs: $body"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" \
    "the doorbell should direct the worker to drain the inbox"
  case "$typed" in
  *"please rebase onto main"*) fail "the payload must never be typed:"$'\n'"$typed" ;;
  esac
  pass "fm-send inbox: the payload is recorded durably and only the doorbell is typed"
}

test_inbox_does_not_confirm_a_swallowed_enter() {
  local dir err
  dir=$(setup_case swallowed)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=swallowed -- t1 'keep the recorded steer' ||
    fail 'the durable steer must remain successful'
  assert_contains "$(cat "$err")" 'doorbell submission unconfirmed' 'typing the reminder was reported as confirmed submission'
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail 'the durable record was lost after a swallowed Enter'
  [ "$(wc -l < "$dir/send.log" | tr -d ' ')" = 1 ] || fail 'the retry retyped the notice'
  pass 'the inbox preserves its record and reports the unconfirmed doorbell'
}

# A home nested deep must not lengthen the doorbell: a long line wraps past
# what a composer read can prove, so a Herdr submit reports it never reached
# the pane and every re-ring fails the same way.
test_deep_home_doorbell_stays_short() {
  local shallow deep home err rest typed shallow_typed found
  shallow=$(setup_case shallow-home)
  run_send "$shallow" "$shallow/send.err" -- t1 "please continue" || fail "the shallow-home send failed"
  shallow_typed=$(cat "$shallow/send.log")
  deep="$TMP_ROOT/deep-home"
  home="$deep/one/two/three/four/five/six/seven/eight-secondmate-homes-nest-under-long-worktree-paths"
  mkdir -p "$home/state"
  make_stubs "$deep" >/dev/null
  fm_write_meta "$home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  err="$deep/send.err"
  env PATH="$deep/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$deep/send.log" \
    FM_SEND_SETTLE=0 "$SEND" t1 "please continue" >/dev/null 2>"$err" ||
    fail "the deep-home send failed: $(cat "$err")"
  [ -f "$home/state/t1.inbox/001.msg" ] || fail "the deep-home steer was not durably recorded"
  typed=$(cat "$deep/send.log")
  [ "$typed" = "$shallow_typed" ] ||
    fail "the doorbell should not depend on the home's depth:"$'\n'"shallow: $shallow_typed"$'\n'"deep:    $typed"
  [ "${#typed}" -le 200 ] || fail "the doorbell should stay under 200 characters, got ${#typed}: $typed"
  case "$typed" in
  *"$deep"* | *"$TMP_ROOT"*) fail "the doorbell should not carry the home's absolute path: $typed" ;;
  esac
  rest=${typed#*t1.inbox}
  [ "$rest" != "$typed" ] || fail "the doorbell should name the inbox: $typed"
  case "$rest" in
  *t1.inbox*) fail "the doorbell should name the inbox once: $typed" ;;
  esac
  found=$(cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'ls "$FM_TASK_INBOX"/*.msg') ||
    fail "a shell with FM_TASK_INBOX exported could not list the deep inbox"
  [ "$found" = "$home/state/t1.inbox/001.msg" ] ||
    fail "the doorbell's list instruction did not resolve the deep inbox from an unrelated cwd: $found"
  (cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'mv "$FM_TASK_INBOX"/001.msg "$FM_TASK_INBOX"/handled/') ||
    fail "the doorbell's mv instruction did not acknowledge through FM_TASK_INBOX"
  [ -f "$home/state/t1.inbox/handled/001.msg" ] || fail "the acknowledged record did not land in handled/"
  pass "fm-send inbox: a deep home rings the same short doorbell naming the inbox once"
}

test_multiline_steer_is_legal() {
  local dir err rc body
  dir=$(setup_case multiline)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 $'first line\nsecond line\nthird: with punctuation'
  rc=$?
  expect_code 0 "$rc" "a multi-line steer should succeed"
  body=$(record_body _ "$dir/home/state/t1.inbox/001.msg")
  [ "$body" = $'first line\nsecond line\nthird: with punctuation' ] ||
    fail "the multi-line body did not round-trip:"$'\n'"$body"
  case "$(cat "$dir/send.log")" in
  *"second line"*) fail "a payload line leaked onto the typed channel" ;;
  esac
  pass "fm-send inbox: newlines are legal and the terminal can no longer truncate a steer"
}

test_resend_enqueues_new_sequence() {
  local dir err doorbells typed
  dir=$(setup_case resend)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "first send failed"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "second send failed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] && [ -f "$dir/home/state/t1.inbox/002.msg" ] ||
    fail "a re-send should enqueue a new sequence:"$'\n'"$(ls "$dir/home/state/t1.inbox")"
  doorbells=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
  [ "$doorbells" = 1 ] || fail "each send rings once (the log is truncated per send), got $doorbells"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "numeric order" \
    "a newer record's doorbell should preserve inbox sequence ordering"
  case "$typed" in
  *"check the CI result"*) fail "a re-send typed the payload" ;;
  esac
  pass "fm-send inbox: a re-send is a new durable record, never a retyped payload"
}

test_pending_composer_skips_ring_advisorily() {
  local dir err rc
  dir=$(setup_case pendingskip)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- t1 "steer past a stuck composer"
  rc=$?
  expect_code 0 "$rc" "a skipped ring is still a sent steer"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  [ ! -s "$dir/send.log" ] || fail "a visibly pending composer should skip the ring:"$'\n'"$(cat "$dir/send.log")"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the skip notice should point at the re-ring"
  pass "fm-send inbox: a visibly pending composer skips the ring, and the steer stays durably sent"
}

test_failed_ring_is_still_sent() {
  local dir err rc
  dir=$(setup_case ringfail)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_SEND_FAIL=1 -- t1 "steer into a dead pane"
  rc=$?
  expect_code 0 "$rc" "a failed doorbell must not fail the send"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the failed-ring notice should point at the re-ring"
  pass "fm-send inbox: a failed doorbell is still a durably sent steer"
}

# Contract: a fire-and-forget record stays outside the re-ring ladder, so a
# ring that did not land at enqueue is owed exactly one retry by the watcher.
test_fire_and_forget_unlanded_ring_owes_one_retry() {
  local dir err rc
  dir=$(setup_case faf-retry)
  mkdir -p "$dir/home/config"
  : > "$dir/home/config/wait-no-turns"
  err="$dir/send.err"
  # The stub lists only window fm-t1, so the secondmate takes it over.
  rm -f "$dir/home/state/t1.meta"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-t1" alpha claude
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- \
    fm-domain --fire-and-forget 0123456789abcdef "reconcile your books"; rc=$?
  expect_code 0 "$rc" "a skipped fire-and-forget ring is still a sent steer"
  [ "$(cat "$dir/home/state/domain.inbox/.retry-ring" 2>/dev/null)" = 001.msg ] \
    || fail "a skipped fire-and-forget ring did not owe its one retry"
  assert_contains "$(cat "$err")" "the watcher will ring it once more" \
    "the skip notice should promise exactly one retry"

  run_send "$dir" "$err" -- fm-domain --fire-and-forget 1123456789abcdef "reconcile again"; rc=$?
  expect_code 0 "$rc" "a rung fire-and-forget steer should succeed"
  [ "$(cat "$dir/home/state/domain.inbox/.retry-ring" 2>/dev/null)" = 001.msg ] \
    || fail "a ring that landed must not owe a retry for its own record"

  dir=$(setup_case ordinary-no-retry)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- t1 "ordinary steer"
  [ ! -e "$dir/home/state/t1.inbox/.retry-ring" ] \
    || fail "an ordinary record rides the ladder and must not owe a separate retry"
  pass "fm-send inbox: a fire-and-forget ring that did not land owes one retry ring"
}

# Without the flag a skipped fire-and-forget ring is not owed a retry.
test_fire_and_forget_retry_stays_off_without_the_flag() {
  local dir err rc
  dir=$(setup_case faf-retry-off)
  err="$dir/send.err"
  [ ! -e "$dir/home/config/wait-no-turns" ]
  rm -f "$dir/home/state/t1.meta"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-t1" alpha claude
  run_send "$dir" "$err" FM_FAKE_TMUX_COMPOSER=pending -- \
    fm-domain --fire-and-forget 0123456789abcdef "reconcile your books"; rc=$?
  expect_code 0 "$rc" "a skipped fire-and-forget ring is still a sent steer"
  [ ! -e "$dir/home/state/domain.inbox/.retry-ring" ] \
    || fail "an absent flag still owed a fire-and-forget retry"
  assert_contains "$(cat "$err")" "the watcher will re-ring" \
    "an absent flag should keep the ordinary re-ring notice"
  pass "fm-send inbox: without config/wait-no-turns a fire-and-forget ring is not retried"
}

test_harness_invocations_stay_typed() {
  local dir err typed
  # A slash command must reach the harness's own parser, on any harness.
  dir=$(setup_case slash)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "/no-mistakes" || fail "a slash send should succeed"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "/no-mistakes" "the slash command should be typed literally"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a slash command must not be routed to the inbox"
  # A codex `$<skill>` invocation likewise stays typed.
  dir=$(setup_case codexskill codex)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 '$no-mistakes' || fail "a codex \$skill send should succeed"
  assert_contains "$(cat "$dir/send.log")" '$no-mistakes' "the codex \$skill should be typed literally"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a codex \$skill must not be routed to the inbox"
  # The same `$` message to a non-codex harness is plain text: inbox plane.
  dir=$(setup_case dollartext claude)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 '$5/month is cheap' || fail "a claude \$-text send should succeed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "a non-codex \$-message should ride the inbox"
  case "$(cat "$dir/send.log")" in
  *'$5/month'*) fail "a non-codex \$-message payload was typed" ;;
  esac
  pass "fm-send planes: slash and codex \$skill invocations stay typed; plain \$-text rides the inbox"
}

test_explicit_target_stays_typed() {
  local dir err
  dir=$(setup_case explicit)
  err="$dir/send.err"
  run_send "$dir" "$err" -- sess:win "hello there" || fail "an explicit-target send should succeed"
  assert_contains "$(cat "$dir/send.log")" "hello there" \
    "an explicit backend target should receive the literal text"
  [ -z "$(find "$dir/home/state" -maxdepth 1 -name '*.inbox' -print 2>/dev/null)" ] ||
    fail "an explicit target has no task record here and must not grow an inbox"
  pass "fm-send planes: an explicit backend target keeps the typed plane"
}

test_key_path_never_touches_inbox() {
  local dir err
  dir=$(setup_case keypath)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should succeed"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "the --key path must never write an inbox record"
  pass "fm-send planes: the --key lifecycle path never touches the inbox"
}

test_secondmate_marker_and_enqueue_delivery() {
  local dir err body corr pr_rec delivered
  dir=$(setup_case secondmate)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  run_send "$dir" "$err" -- fm-domain "please summarize fleet health" ||
    fail "a secondmate steer should succeed"
  body=$(record_body _ "$dir/home/state/domain.inbox/001.msg")
  case "$body" in
  "$FM_FROMFIRST_MARK"corr=*) : ;;
  *) fail "the recorded body lost the from-firstmate marker/corr framing:"$'\n'"$body" ;;
  esac
  corr=$(printf '%s' "$body" | grep -oE 'corr=[a-f0-9]{16}' | head -1 | cut -d= -f2)
  [ -n "$corr" ] || fail "no corr token in the recorded body"
  pr_rec="$dir/home/state/pending-replies/$corr"
  [ -f "$pr_rec" ] || fail "no pending-reply expectation was recorded at $pr_rec"
  delivered=$(grep '^delivered_epoch=' "$pr_rec" | cut -d= -f2)
  [ -n "$delivered" ] || fail "enqueue IS delivery: delivered_epoch should be set at enqueue time:"$'\n'"$(cat "$pr_rec")"
  case "$(cat "$dir/send.log")" in
  *"summarize fleet health"*) fail "the marked payload was typed" ;;
  esac
  pass "fm-send inbox: a secondmate steer records marker+corr in the body and is delivered at enqueue"
}

test_post_enqueue_bookkeeping_failure_is_not_retryable() {
  local dir err rc rec body
  dir=$(setup_case bookkeeping-failure)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
set -u
source_arg=${@: -2:1}
target_arg=${@: -1}
if [ "${FM_FAIL_DELIVERY_CONFIRM:-0}" = 1 ] \
  && grep -q '^confirmed=' "$source_arg" 2>/dev/null; then
  # Simulate losing both the delivery commit and its prepared recovery marker.
  rm -f "$target_arg"
  exit 1
fi
exec /bin/mv "$@"
SH
  chmod +x "$dir/fakebin/mv"

  run_send "$dir" "$err" FM_FAIL_DELIVERY_CONFIRM=1 -- domain "durable once"
  rc=$?
  # The durable record IS the delivery: even with the commit AND its recovery
  # marker both lost, the steer was delivered, so fm-send must not signal a
  # status that invites a resend (a nonzero would make automated callers
  # enqueue the same instruction again under a new sequence). The degradation
  # surfaces as its own distinct do-not-resend condition instead.
  expect_code 0 "$rc" "a delivered steer must not report a resend-inviting failure over lost bookkeeping"
  rec="$dir/home/state/domain.inbox/001.msg"
  [ -f "$rec" ] || fail "bookkeeping failure test did not durably enqueue the steer"
  [ "$(find "$dir/home/state/domain.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" = 1 ] ||
    fail "the delivered steer was duplicated:"$'\n'"$(ls "$dir/home/state/domain.inbox")"
  body=$(record_body _ "$rec")
  case "$body" in
  "$FM_FROMFIRST_MARK"corr=*) : ;;
  *) fail "bookkeeping failure test lost the secondmate marker: $body" ;;
  esac
  assert_contains "$(cat "$err")" "reply-tracking-degraded" \
    "lost bookkeeping should surface as its own distinct degraded condition"
  assert_contains "$(cat "$err")" "do not resend" \
    "the degraded condition should give explicit do-not-resend guidance"
  assert_contains "$(cat "$err")" "durably recorded at" \
    "the degraded condition should name the already-delivered record"
  pass "fm-send inbox: lost reply bookkeeping never invites a resend, and the delivered steer is never duplicated"
}

test_meta_lock_contention_fails_bounded() {
  local dir err rc holder marker release lock i
  dir=$(setup_case meta-lock)
  err="$dir/send.err"
  marker="$dir/meta-lock-held"
  release="$dir/meta-lock-release"
  lock="$dir/home/state/.meta-t1.lock"
  # Held until the send returns: on a loaded host the send reaches the lock
  # more than 30 s after it starts, past a fixed hold.
  bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    touch "$3"
    i=0
    while [ ! -e "$4" ] && [ "$i" -lt 6000 ]; do sleep 0.1; i=$((i + 1)); done
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$marker" "$release" &
  holder=$!
  i=0
  while [ ! -e "$marker" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$marker" ] || {
    kill "$holder" 2>/dev/null
    fail "the metadata lock holder did not start"
  }
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=0 -- t1 "must not hang"
  rc=$?
  : > "$release"
  wait "$holder" 2>/dev/null
  [ "$rc" -ne 0 ] || fail "metadata lock contention should fail after the bounded wait"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a lock refusal must not enqueue a record"
  assert_contains "$(cat "$err")" "metadata could not be locked" \
    "the bounded metadata lock refusal should be explicit"
  pass "fm-send inbox: metadata lock contention fails bounded without enqueue"
}

test_unwritable_inbox_fails_loudly() {
  local dir err rc
  dir=$(setup_case unwritable)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  : >"$dir/home/state/domain.inbox" # a FILE where the inbox dir must go
  run_send "$dir" "$err" -- fm-domain "this cannot be recorded"
  rc=$?
  [ "$rc" -ne 0 ] || fail "an unwritable inbox must fail the send"
  assert_contains "$(cat "$err")" "inbox record could not be written" \
    "the failure should name the unwritable inbox"
  [ ! -s "$dir/send.log" ] || fail "a failed enqueue still typed something:"$'\n'"$(cat "$dir/send.log")"
  [ -z "$(find "$dir/home/state/pending-replies" -type f -not -name '.*' 2>/dev/null)" ] ||
    fail "a failed enqueue should discard the just-created pending-reply expectation"
  pass "fm-send inbox: an unwritable record is a loud local failure that leaves no false expectation"
}

test_empty_message_refused() {
  local dir err rc
  # The lived defect: an empty marked secondmate steer used to deliver a
  # marker+corr record with no body and mint a pending-reply expectation the
  # parent could never see resolved.
  dir=$(setup_case empty-marked)
  err="$dir/send.err"
  fm_write_secondmate_meta "$dir/home/state/domain.meta" "$dir/home" "sess:fm-domain"
  run_send "$dir" "$err" -- fm-domain
  rc=$?
  [ "$rc" -ne 0 ] || fail "an empty secondmate steer should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-message refusal should be explicit"
  [ ! -d "$dir/home/state/domain.inbox" ] || fail "an empty steer still wrote an inbox record"
  [ -z "$(find "$dir/home/state/pending-replies" -type f -not -name '.*' 2>/dev/null)" ] ||
    fail "an empty steer still minted a pending-reply expectation"
  [ ! -s "$dir/send.log" ] || fail "an empty steer still typed something:"$'\n'"$(cat "$dir/send.log")"

  # An explicit empty-string argument is the same refusal.
  dir=$(setup_case empty-string-arg)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 ""
  rc=$?
  [ "$rc" -ne 0 ] || fail "an explicit empty-string message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-string refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "an empty-string steer still wrote an inbox record"

  # A whitespace-only message is equally contentless and refuses.
  dir=$(setup_case whitespace-only)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "   "
  rc=$?
  [ "$rc" -ne 0 ] || fail "a whitespace-only message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the whitespace-only refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a whitespace-only steer still wrote an inbox record"

  # The --key lifecycle path is unaffected: it takes no text at all.
  dir=$(setup_case keypath-after-refusal)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should still succeed"
  pass "fm-send: an empty or whitespace-only text steer refuses before marking, recording, or typing"
}

# A steer that corrects or pushes a worker is recorded under its general cause
# in the correction ledger after delivery; a malformed cause sends nothing.
test_correction_steer_is_recorded() {
  local dir err ledger
  dir=$(setup_case correction)
  err="$dir/send.err"
  ledger="$dir/home/state/nudges.jsonl"
  if run_send "$dir" "$err" -- t1 --correction 'Not A Slug' 'resume now'; then
    fail 'a malformed correction cause was accepted'
  fi
  [ ! -e "$dir/home/state/t1.inbox/001.msg" ] || fail 'a refused correction still delivered the steer'
  run_send "$dir" "$err" -- t1 --correction expired-wait 'resume: your wait expired' || fail "correction steer failed: $(cat "$err")"
  [ "$(record_body _ "$dir/home/state/t1.inbox/001.msg")" = 'resume: your wait expired' ] || fail 'the flag leaked into the steer'
  jq -e '.level == "primary" and .cause == "expired-wait" and .target == "t1"
      and .text == "resume: your wait expired" and .source == "fm-send" and (.event_id | length > 0)' \
    "$ledger" >/dev/null || fail 'the correction was not recorded with its provenance'
  assert_contains "$(cat "$err")" 'has no root task' 'an unlinked cause was not reported'
  run_send "$dir" "$err" -- t1 --correction expired-wait 'resume: your wait expired' || fail 'distinct correction with identical text failed'
  jq -se 'length == 2 and (map(.event_id) | unique | length == 2)' "$ledger" >/dev/null ||
    fail 'two ordinary sends with the same text collapsed into one correction'

  fm_write_meta "$dir/home/state/fm-domain.meta" "window=sess:fm-domain" "kind=secondmate" "harness=claude"
  run_send "$dir" "$err" -- fm-domain --fire-and-forget 0123456789abcdef --correction expired-wait 'resume now' ||
    fail "correction with idempotent delivery failed: $(cat "$err")"
  run_send "$dir" "$err" -- fm-domain --fire-and-forget 0123456789abcdef --correction expired-wait 'resume now' ||
    fail "idempotent delivery retry failed: $(cat "$err")"
  jq -se 'length == 3 and (last | .event_id == "delivery:fm-domain:0123456789abcdef")' "$ledger" >/dev/null ||
    fail 'an idempotent delivery retry duplicated the correction'
  pass 'fm-send: a correction steer is delivered and recorded under its cause'
}

test_revision_during_pause() {
  local dir state
  dir=$(setup_case pause-order codex)
  state=$dir/home/state
  printf '123\nhold queue\n' > "$state/.pause-general"
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$state/t1.parked"
  if run_send "$dir" "$dir/err" FM_TASK_ID=t1 -- t1 --during-pause 'self grant'; then fail 'worker self-authorized'; fi
  if run_send "$dir" "$dir/err" -- t1 --during-pause '/status'; then fail 'harness command authorized work'; fi
  [ ! -f "$state/t1.inbox/001.msg" ] || fail 'refused order reached the inbox'
  run_send "$dir" "$dir/err" -- t1 'ordinary note' || fail 'could not queue ordinary note'
  [ "$(wc -l < "$state/.pause-general")" -eq 2 ] && [ ! -s "$dir/send.log" ] || fail 'ordinary note woke a covered worker'
  run_send "$dir" "$dir/err" -- t1 --during-pause 'revise the report' || fail "$(cat "$dir/err")"
  [ "$(cat "$state/.pause-general")" = $'123\nhold queue\nt1' ] || fail 'revision granted the wrong scope'
  assert_contains "$(record_body _ "$state/t1.inbox/002.msg")" 'revise the report' 'missing durable revision'
  [ ! -s "$dir/send.log" ] || fail 'rang a parked worker before capacity admission'
  pass 'a directed revision grants only its task and queues for admitted resume'
}

test_parked_resume_failure_keeps_response_pending() {
  local dir err
  dir=$(setup_case parked-start-failure)
  err="$dir/send.err"
  printf 'park_phase=stopping\n' > "$dir/home/state/t1.parked"
  if run_send "$dir" "$err" FM_SUPERVISION_ACTOR=main -- t1 'answer survives startup failure'; then
    fail 'incomplete parking must refuse resume'
  fi
  assert_contains "$(cat "$err")" 'response remains pending' 'failure identifies the pending response'
  assert_contains "$(cat "$dir/home/state/t1.inbox/001.msg")" 'answer survives startup failure' 'answer remains durable'
  [ ! -s "$dir/send.log" ] || fail 'failed resume rang the absent pane'
  [ -f "$dir/home/state/t1.parked" ] || fail 'failed resume discarded parking state'
  pass 'fm-send: failed resume retains the response and never rings an absent endpoint'
}

record_material_grant() { # <case-dir> <action> [project-scope]
  local home="$1/home"
  mkdir -p "$home/data"
  printf '%s\n' 'The operator approves this scoped delivery.' > "$home/decision.txt"
  python3 "$ROOT/bin/fm-standing-grants.py" add "$home/data/standing-grants.json" \
    "$2" "${3-firstmate}" "$home/decision.txt" 'Only for the configured Firstmate worker'
}

set_material_target() { # <case-dir> <harness> <mode> [project]
  fm_write_meta "$1/home/state/t1.meta" "window=sess:fm-t1" 'kind=ship' \
    "harness=$2" "approval_mode=$3" "project=${4:-$ROOT}"
}

test_task_material_uses_scoped_grants() {
  local dir err state body harness mode
  dir=$(setup_case material-existing codex)
  err="$dir/send.err"
  state="$dir/home/state"
  set_material_target "$dir" codex approve-for-me
  record_material_grant "$dir" send-internal-review-verdict-to-codex || fail 'legacy grant fixture'
  body=$'Verdict for the author\nThe reproduction is attached.'
  run_send "$dir" "$err" -- t1 --task-material verdict "$body" ||
    fail "existing scoped verdict grant should permit the send: $(cat "$err")"
  [ "$(record_body _ "$state/t1.inbox/001.msg")" = "$body" ] ||
    fail 'the legacy verdict must reach the author unchanged'
  assert_contains "$(cat "$dir/send.log")" 'Firstmate instruction waiting' 'the authored verdict should ring only its inbox'

  for harness in codex claude; do
    case "$harness" in codex) mode=approve-for-me ;; claude) mode=auto ;; esac
    dir=$(setup_case "material-$harness" "$harness")
    err="$dir/send.err"
    state="$dir/home/state"
    set_material_target "$dir" "$harness" "$mode"
    record_material_grant "$dir" "send-internal-task-material-to-$harness" || fail 'material grant fixture'
    run_send "$dir" "$err" -- t1 --task-material brief $'/brief\nFollow these instructions.' ||
      fail "the scoped brief should be delivered: $(cat "$err")"
    [ "$(record_body _ "$state/t1.inbox/001.msg")" = $'/brief\nFollow these instructions.' ] ||
      fail 'slash-prefixed brief should remain literal inbox material'
    printf '%s\n' '$diff' '+updated behavior' > "$dir/diff.txt"
    run_send "$dir" "$err" -- t1 --task-material diff < "$dir/diff.txt" ||
      fail "the scoped diff should be delivered: $(cat "$err")"
    record_body _ "$state/t1.inbox/002.msg" > "$dir/received-diff.txt"
    cmp -s "$dir/diff.txt" "$dir/received-diff.txt" ||
      fail 'dollar-prefixed diff should remain literal inbox material'
    run_send "$dir" "$err" -- t1 --task-material verdict 'Review complete' ||
      fail "the scoped verdict should be delivered: $(cat "$err")"
    [ "$(record_body _ "$state/t1.inbox/003.msg")" = 'Review complete' ] ||
      fail 'the scoped grant must apply to steering the author with a verdict'
    case "$(cat "$dir/send.log")" in
      *'Review complete'*) fail 'task material leaked into the terminal' ;;
    esac
  done
  pass 'fm-send: existing verdict authority and scoped grants deliver task material through the inbox'
}

assert_material_refused() { # <case-dir> <reason> <target> <kind>
  local dir=$1 reason=$2 target=$3 kind=$4 rc=0
  run_send "$dir" "$dir/send.err" -- "$target" --task-material "$kind" 'private task material' || rc=$?
  [ "$rc" -ne 0 ] || fail "expected refusal for $reason"
  assert_contains "$(cat "$dir/send.err")" "$reason" 'the refusal should explain the failed check'
  [ ! -d "$dir/home/state/t1.inbox" ] && [ ! -s "$dir/send.log" ] ||
    fail "refused material was delivered for $reason"
}

test_task_material_checks_authority_and_destination() {
  local dir grant_file
  dir=$(setup_case material-deny codex)
  set_material_target "$dir" codex approve-for-me
  assert_material_refused "$dir" 'no current scoped standing grant' t1 verdict
  record_material_grant "$dir" send-internal-review-verdict-to-codex || fail 'legacy grant fixture'
  assert_material_refused "$dir" 'no current scoped standing grant' t1 brief
  set_material_target "$dir" claude auto
  assert_material_refused "$dir" 'no current scoped standing grant' t1 verdict
  set_material_target "$dir" codex approve-for-me
  record_material_grant "$dir" send-internal-task-material-to-codex '' || fail 'unscoped grant fixture'
  assert_material_refused "$dir" 'no current scoped standing grant' t1 diff
  record_material_grant "$dir" send-internal-task-material-to-codex other || fail 'wrong project grant fixture'
  assert_material_refused "$dir" 'no current scoped standing grant' t1 diff

  record_material_grant "$dir" send-internal-task-material-to-codex || fail 'scoped grant fixture'
  if printf 'text\000data' | run_send "$dir" "$dir/send.err" -- t1 --task-material diff; then
    fail 'NUL-containing stdin must be refused before delivery'
  fi
  assert_contains "$(cat "$dir/send.err")" 'without NUL bytes' 'invalid stdin refusal'
  assert_material_refused "$dir" 'exact home-local task ID' 'sess:fm-t1' diff
  assert_material_refused "$dir" 'exact home-local task ID' fm-t1 diff
  printf 'remote_host=elsewhere\n' >> "$dir/home/state/t1.meta"
  assert_material_refused "$dir" 'exact home-local task ID' t1 diff
  fm_write_meta "$dir/home/state/t1.meta" 'window=sess:fm-t1' 'kind=secondmate' \
    'harness=codex' 'approval_mode=approve-for-me' "project=$ROOT"
  assert_material_refused "$dir" 'configured native ship or scout worker' t1 diff
  [ ! -d "$dir/home/state/pending-replies" ] || fail 'refused material created a parent reply expectation'
  mkdir -p "$dir/outside/firstmate"
  git -C "$dir/outside/firstmate" init -q || fail 'unrelated project fixture'
  set_material_target "$dir" codex approve-for-me "$dir/outside/firstmate"
  assert_material_refused "$dir" 'outside the Firstmate project' t1 diff
  set_material_target "$dir" codex ''
  assert_material_refused "$dir" 'configured native worker' t1 diff
  set_material_target "$dir" claude auto
  assert_material_refused "$dir" 'no current scoped standing grant' t1 diff
  set_material_target "$dir" codex approve-for-me

  grant_file="$dir/home/data/standing-grants.json"
  printf '{"version":1,"grants":[]}\n' > "$grant_file"
  assert_material_refused "$dir" 'no current scoped standing grant' t1 verdict
  printf '{\n' > "$grant_file"
  assert_material_refused "$dir" 'cannot verify the standing grant' t1 verdict
  pass 'fm-send: absent, revoked, malformed and out-of-scope grants or destinations refuse before delivery'
}

test_declared_scope_change_requires_authority() {
  local dir state err status
  dir=$(setup_case declared-scope-change codex)
  state="$dir/home/state"
  err="$dir/send.err"
  status='needs-decision [key=scope-authority] [at=100]: Confirm the current scope.'
  printf '%s\n' "$status" >"$state/t1.status"

  if run_send "$dir" "$err" -- t1 --resolve-key scope-authority --scope-change \
    'Continue the existing work and require a new fail-closed coordinator.'; then
    fail 'a declared scope change reached the worker without a decision'
  fi
  assert_contains "$(cat "$err")" 'requires --authority' 'the refusal did not explain how to declare authority'
  assert_absent "$state/t1.inbox" 'the refused scope change created an inbox'
  [ ! -s "$dir/send.log" ] || fail 'the refused scope change rang the worker'
  [ "$(cat "$state/t1.status")" = "$status" ] || fail 'the refused scope change closed the decision'

  run_send "$dir" "$err" -- t1 --resolve-key scope-authority --correction scope-authority \
    'Continue only with the existing brief.' || fail "in-scope correction failed: $(cat "$err")"
  [ "$(record_body _ "$state/t1.inbox/001.msg")" = 'Continue only with the existing brief.' ] ||
    fail 'the correction did not take the first record with its original text'
  assert_grep 'resolved [key=scope-authority]' "$state/t1.status" 'the accepted correction did not close its key'
  [ -s "$dir/send.log" ] || fail 'the accepted correction did not ring the worker'
  pass 'fm-send rejects a declared scope change before creating an inbox, ringing or closing its key'
}

test_scope_and_phase_delivery() {
  local dir home meta brief record source authority out harness old_source
  for harness in claude codex; do
    dir=$(setup_case "scope-$harness" "$harness")
    home="$dir/home"
    meta="$home/state/t1.meta"
    brief="$home/data/t1/brief.md"
    mkdir -p "$home/data/t1"
    fm_write_meta "$meta" 'window=sess:fm-t1' 'kind=scout' "harness=$harness" 'spawn_gen=first'
    cat > "$brief" <<'EOF'
# Task
## Captain's intent
Diagnostica el atasco.

## Firstmate spec
Plan y revisión ciega.
EOF
    run_send "$dir" "$dir/send.err" -- t1 'Encarga la revisión ciega del plan.' ||
      fail "$harness: authorized method did not reach the inbox"
    record="$home/state/t1.inbox/001.msg"
    grep -Fxq 'task-kind=scout' "$record" || fail "$harness: review did not retain the sending phase"
    grep -Fxq 'sender=firstmate' "$record" || fail "$harness: review did not retain the sender"
    assert_contains "$(record_body _ "$record")" 'revisión ciega' "$harness: review body changed"
    if out=$(FM_HOME="$home" bash "$ROOT/bin/fm-promote.sh" t1 --mode local-only --yolo off 2>&1); then
      fail "$harness: a plan with only historical intent was promoted"
    fi
    assert_contains "$out" 'requires --authority' "$harness: missing implementation authority"
    assert_absent "$home/data/t1/ship-instructions.md" "$harness: refusal wrote ship instructions"
    grep -Fxq 'kind=scout' "$meta" || fail "$harness: refusal changed the phase"

    old_source=$(printf '%s' 'Implementa los cambios aprobados en su momento.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --record-source t1 captain 'chat/old' --retrospective) ||
      fail "$harness: retrospective attribution could not be retained"
    if printf '%s' 'Implementar el nuevo plan.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 promotion "$old_source" >"$dir/refusal" 2>&1; then
      fail "$harness: retrospective evidence granted new authority"
    fi
    if printf '%s' 'Implementar el nuevo plan.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 promotion grant:task >"$dir/refusal" 2>&1; then
      fail "$harness: a missing standing grant authorized a promotion"
    fi
    source=$(printf '%s' 'Repara el atasco y conserva las claves explícitas.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --record-source t1 captain 'chat/decision-17') ||
      fail "$harness: current source could not be recorded"
    authority=$(printf '%s' 'Reparar el atasco con claves explícitas.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 promotion "$source") ||
      fail "$harness: scoped promotion authority could not be recorded"
    FM_HOME="$home" bash "$ROOT/bin/fm-promote.sh" t1 --mode local-only --yolo off --authority "$authority" >/dev/null ||
      fail "$harness: authorized promotion refused"
    grep -Fxq 'kind=ship' "$meta" || fail "$harness: authorized promotion did not change the phase"
    assert_grep 'Reparar el atasco con claves explícitas.' "$brief" "$harness: promoted scope was not retained"
    run_send "$dir" "$dir/send.err" -- t1 "$(cat "$home/data/t1/ship-instructions.md")" ||
      fail "$harness: promoted instructions did not reach the inbox"
    grep -Fxq "promotion-authority=$authority" "$home/state/t1.inbox/002.msg" ||
      fail "$harness: promotion lost its authority reference"
    FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 002.msg promotion >/dev/null ||
      fail "$harness: worker could not verify the exact ship contract"
    if run_send "$dir" "$dir/send.err" -- t1 --scope-change --authority "$authority" "$(cat "$home/data/t1/ship-instructions.md")"; then
      fail "$harness: a promotion decision authorized a scope change"
    fi
    assert_absent "$home/state/t1.inbox/003.msg" "$harness: the wrong type of decision reached the inbox"

    if printf '%s' 'Conserva la clave explícita en la ruta de integración.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 scope-change "$source" >"$dir/refusal" 2>&1; then
      fail "$harness: authorized scope did not have to appear in the durable brief"
    fi
    awk '{print} $0 == "## Firstmate spec" {print "Conserva la clave explícita en la ruta de integración."}' "$brief" >"$dir/amended.md"
    awk -v source="$old_source" '$0 == "## Firstmate spec" {print "## Captain\047s sources\n" source "\n"} {print}' \
      "$dir/amended.md" >"$brief"
    if printf '%s' 'Conserva la clave explícita en la ruta de integración.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 scope-change "$source" >"$dir/refusal" 2>&1; then
      fail "$harness: an amendment accepted a mismatched source citation"
    fi
    assert_contains "$(cat "$dir/refusal")" 'absent from the recorded captain sources' "$harness: wrong source refusal"
    mv "$dir/amended.md" "$brief"
    authority=$(printf '%s' 'Conserva la clave explícita en la ruta de integración.' |
      FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 scope-change "$source") ||
      fail "$harness: scope decision could not be recorded"
    if run_send "$dir" "$dir/send.err" -- t1 --scope-change --authority "$authority" 'Agrega identificación automática de claves.'; then
      fail "$harness: different guarantee accepted under the recorded scope"
    fi
    assert_absent "$home/state/t1.inbox/003.msg" "$harness: refused guarantee reached the inbox"
    [ ! -s "$dir/send.log" ] || fail "$harness: refused guarantee rang the worker"
    run_send "$dir" "$dir/send.err" -- t1 --scope-change --authority "$authority" 'Conserva la clave explícita en la ruta de integración.' ||
      fail "$harness: exact authorized instruction refused"
    grep -Fxq "scope-authority=$authority" "$home/state/t1.inbox/003.msg" ||
      fail "$harness: scope decision reference was dropped"
    FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 003.msg scope-change >/dev/null ||
      fail "$harness: exact scope could not be verified by the worker"
    if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 003.msg promotion >"$dir/refusal" 2>&1; then
      fail "$harness: a scope change was accepted as a promotion"
    fi
    mv "$home/state/t1.inbox/002.msg" "$home/state/t1.inbox/handled/002.msg"
    printf '\n# Updated contract\n' >>"$brief"
    if run_send "$dir" "$dir/send.err" -- t1 --scope-change --authority "$authority" 'Conserva la clave explícita en la ruta de integración.'; then
      fail "$harness: a scope decision for an older brief was sent"
    fi
    assert_absent "$home/state/t1.inbox/004.msg" "$harness: a stale decision reached the inbox"
    if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 003.msg scope-change >"$dir/refusal" 2>&1; then
      fail "$harness: the worker accepted scope from a stale brief"
    fi
    if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 001.msg promotion >"$dir/refusal" 2>&1; then
      fail "$harness: the earlier blind-review steer acquired implementation authority"
    fi
    run_send "$dir" "$dir/send.err" -- t1 'Agrega identificación automática de claves.' ||
      fail "$harness: ordinary text could not be delivered"
    if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 004.msg scope-change >"$dir/refusal" 2>&1; then
      fail "$harness: a steer without a decision authorized a new guarantee"
    fi
  done
  pass 'scoped steering preserves phase, blind review and exact promotion and scope decisions for Claude and Codex'
}

# A refused scope steer names one correction for its first wrong input, never
# echoes recorded text, and never falls back to ordinary delivery.
test_scope_steer_names_one_correction() {
  local dir home state brief err source authority scope='Keep the explicit key on the integration path.'
  dir=$(setup_case scope-guidance codex)
  home="$dir/home"; state="$home/state"; brief="$home/data/t1/brief.md"; err="$dir/send.err"
  mkdir -p "$home/data/t1"
  fm_write_meta "$state/t1.meta" 'window=sess:fm-t1' 'kind=scout' 'harness=codex' 'spawn_gen=first'
  printf '# Task\n## Captain%ss intent\nDiagnose the stall.\n\n## Firstmate spec\n%s\n' "'" "$scope" > "$brief"
  source=$(printf '%s' 'Keep the explicit key.' |
    FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --record-source t1 captain 'chat/fixture') || fail 'source fixture'
  if printf '%s' 'A paragraph outside the brief.' |
    FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 scope-change "$source" > "$err" 2>&1; then
    fail 'a scope change absent from the current brief was authorized'
  fi
  assert_contains "$(cat "$err")" '## Firstmate spec' 'a refusal did not identify the accepted heading'
  assert_contains "$(cat "$err")" 'bin/fm-brief.sh --authorize t1 scope-change' 'a refusal did not explain the exact route'
  assert_not_contains "$(cat "$err")" "$scope" 'a refusal disclosed text from the brief'
  # This fixture records a final newline to exercise the stdin route.
  authority=$(printf '%s\n' "$scope" |
    FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" --authorize t1 scope-change "$source") || fail 'decision fixture'

  if run_send "$dir" "$err" -- t1 --scope-change "$scope"; then fail 'a scope change without a decision was sent'; fi
  assert_contains "$(cat "$err")" 'fm-brief.sh --authorize t1 scope-change' 'missing decision had no corrective example'
  if run_send "$dir" "$err" -- t1 "$scope" --scope-change --authority "$authority"; then
    fail 'a trailing scope flag fell back to ordinary steering'
  fi
  assert_contains "$(cat "$err")" 'must precede the message text' 'trailing flag refusal'
  if run_send "$dir" "$err" -- t1 "--authority=$authority" "$scope"; then
    fail 'an attached authority flag fell back to ordinary steering'
  fi
  assert_absent "$state/t1.inbox" 'a refused scope steer created an inbox'
  [ ! -s "$dir/send.log" ] || fail 'a refused scope steer rang the worker'

  if run_send "$dir" "$err" -- t1 --scope-change --authority "$authority" "$scope"; then
    fail 'a steer without the recorded final newline was sent'
  fi
  assert_contains "$(cat "$err")" 'only the trailing line breaks differ' 'trailing newline was not located'
  assert_contains "$(cat "$err")" "FM_SEND_INBOX_STDIN=1 fm-send.sh t1 --scope-change --authority $authority" \
    'mismatch had no corrective example'
  [ "$(grep -c 'Next:' "$err")" = 1 ] || fail 'the omission was not explained exactly once'
  if run_send "$dir" "$err" -- t1 --authority "$authority" 'Add automatic key detection.'; then
    fail 'a different guarantee was sent under the decision'
  fi
  assert_contains "$(cat "$err")" 'the first difference is on line 1' 'wrong text was not located'
  assert_not_contains "$(cat "$err")" "$scope" 'the refusal disclosed the recorded scope'
  assert_absent "$state/t1.inbox" 'a mismatched scope steer reached the inbox'

  printf '%s\n' "$scope" > "$dir/authorized-scope.txt"
  run_send "$dir" "$err" FM_SEND_INBOX_STDIN=1 -- t1 --scope-change --authority "$authority" \
    < "$dir/authorized-scope.txt" || fail "the corrective example was refused: $(cat "$err")"
  FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 001.msg scope-change >/dev/null ||
    fail 'the corrected steer could not be verified'
  if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 001.msg promotion >"$err" 2>&1; then
    fail 'a scope decision verified as a promotion'
  fi
  assert_contains "$(cat "$err")" 'for another effect' 'wrong-effect refusal'

  run_send "$dir" "$err" -- t1 'Continue within the current brief.' || fail 'in-scope ordinary steer failed'
  if FM_HOME="$home" python3 -I "$ROOT/bin/fm-task-authority.py" verify-steer t1 002.msg scope-change >"$err" 2>&1; then
    fail 'an ordinary steer verified as a scope change'
  fi
  assert_contains "$(cat "$err")" 'arrived as ordinary steering' 'ordinary-route refusal'

  printf '\n# Updated contract\n' >> "$brief"
  if run_send "$dir" "$err" FM_SEND_INBOX_STDIN=1 -- t1 --scope-change --authority "$authority" \
    < "$dir/authorized-scope.txt"; then fail 'a stale decision was sent'; fi
  assert_contains "$(cat "$err")" 'authority receipt does not cover' 'stale refusal changed'
  assert_contains "$(cat "$err")" 'fm-brief.sh --authorize t1 scope-change' 'stale decision had no corrective example'
  assert_absent "$state/t1.inbox/003.msg" 'a stale decision reached the inbox'
  pass 'fm-send names one scope correction, keeps scope flags typed and preserves stale and wrong-effect refusals'
}

case "${FM_TEST_ONLY:-}" in
  test_declared_scope_change_requires_authority|test_scope_and_phase_delivery|test_scope_steer_names_one_correction)
    "$FM_TEST_ONLY"; exit ;;
esac

test_declared_scope_change_requires_authority
test_scope_and_phase_delivery
test_scope_steer_names_one_correction
test_task_material_uses_scoped_grants
test_task_material_checks_authority_and_destination
test_primary_assignment_keeps_the_original_key
test_primary_assignment_batches_durable_delivery
test_local_review_returns_changes_to_the_owner
test_revision_during_pause
test_parked_record_with_live_agent_still_rings
test_text_steer_rides_inbox
test_inbox_does_not_confirm_a_swallowed_enter
test_deep_home_doorbell_stays_short
test_multiline_steer_is_legal
test_resend_enqueues_new_sequence
test_pending_composer_skips_ring_advisorily
test_failed_ring_is_still_sent
test_fire_and_forget_unlanded_ring_owes_one_retry
test_fire_and_forget_retry_stays_off_without_the_flag
test_harness_invocations_stay_typed
test_explicit_target_stays_typed
test_key_path_never_touches_inbox
test_secondmate_marker_and_enqueue_delivery
test_post_enqueue_bookkeeping_failure_is_not_retryable
test_meta_lock_contention_fails_bounded
test_unwritable_inbox_fails_loudly
test_empty_message_refused
test_correction_steer_is_recorded

test_parked_resume_failure_keeps_response_pending
