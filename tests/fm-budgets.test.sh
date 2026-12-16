#!/usr/bin/env bash
# Behavior tests for bin/fm-budgets.py: limits come from the one installation
# file both tests and monitoring read, an exceeded limit writes one alarm per
# 24 h, missing data is unmeasured rather than within limit, and both skip
# switches work.
# These fixture functions deliberately isolate their environment in subshells.
# shellcheck disable=SC2030,SC2031
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

BUDGETS="$ROOT/bin/fm-budgets.py"
TMP_ROOT=$(fm_test_tmproot fm-budgets-watch)

new_home() {  # -> sets HOME_DIR and exports the reader's paths
  local root
  root=$(fm_test_tmproot fm-budgets)
  HOME_DIR=$root/home
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data" "$root/diag/firstmate" "$root/slots"
  export FM_HOME=$HOME_DIR FM_DIAGNOSTICS_HOME=$root/diag FM_TEST_LOCK_DIR=$root/slots
  unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_BUDGETS
}

hook_runs() {  # <count> <ms>
  local i stamp
  stamp=$(date -u +%Y-%m-%dT%H:%M:%S.000+00:00)
  for ((i = 0; i < $1; i++)); do
    printf '{"t":"%s","c":"firstmate","e":"hook.run","hook":"pretool-cd","ms":%s,"rc":0}\n' "$stamp" "$2"
  done >> "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl"
}

hook_limit() {
  python3 "$BUDGETS" limits | jq -r '.hook_run_p95_ms.limit'
}

test_deferred_diagnosis_keeps_its_alarm() (
  new_home
  local STATE=$HOME_DIR/state limit alarm line record
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-wake-lib.sh"
  limit=$(hook_limit)
  hook_runs 20 "$((limit + 1))"
  alarm="$STATE/budget-hook_run_p95_ms.budget-alarm"
  record="$HOME_DIR/data/backlog.md"
  mkdir -p "$HOME_DIR/data/diagnose"
  printf 'Investigate hook_run_p95_ms_other.\n' > "$HOME_DIR/data/diagnose/brief.md"
  printf '# Backlog\n\n## In flight\n\n- [ ] diagnose - Review (kind: ship) (hold: Review later) (hold-kind: parked)\n\n## Queued\n\n## Done\n' > "$record"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot check initial budget'
  assert_present "$alarm"
  line=$(cat "$alarm")
  fm_wake_append check budget:hook_run_p95_ms "$line" || fail 'cannot queue initial alarm'
  rm -f -- "$alarm"
  printf 'Investigate hook_run_p95_ms.\n' > "$HOME_DIR/data/diagnose/brief.md"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot record a deferred budget'
  jq -e '.measures.hook_run_p95_ms | .exceeded and .notice_held and .diagnosis_task == "diagnose"' \
    "$STATE/budgets.json" >/dev/null || fail 'held diagnosis lost its evidence'
  assert_absent "$alarm"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'deferred budget asked for a turn'
  fm_wake_row_decide check budget:operational-slots 'check: slot pressure'
  [ "$FM_WAKE_ROW_STATE" = due ] || fail 'held behavior budget hid slot pressure'
  printf '100\nActive only\nother\n' > "$STATE/.pause-general"
  printf '# Backlog\n\n## In flight\n\n- [ ] diagnose - Review (kind: ship)\n\n## Queued\n\n## Done\n' > "$record"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'general pause lost the diagnosis'
  printf 'diagnose\n' >> "$STATE/.pause-general"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot release the deferred budget'
  assert_present "$alarm"
  fm_wake_append check budget:hook_run_p95_ms "$(cat "$alarm")" || fail 'cannot publish a resumed diagnosis'
  [ "$(wc -l < "$STATE/.wake-queue")" -eq 1 ] || fail 'release duplicated the queued alarm'
  fm_wake_delivery_snapshot main | jq -es 'length == 1 and .[0].sequence == "1"' >/dev/null ||
    fail 'original alarm failed to return on release'
  rm -f -- "$alarm"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot repeat budget check'
  assert_absent "$alarm"
  pass 'held diagnoses retain a single measured alarm and release it without bypassing operational work'
)

test_state_growth_attributes_existing_walk() (
  new_home
  local state="$HOME_DIR/state" snapshot history now
  snapshot="$state/budgets.json"
  history="$state/budgets-history.jsonl"
  now=$(date +%s)
  mkdir -p "$state/hidden-task.jobs" "$state/procevent-inbox"
  printf '0123456789' > "$state/hidden-task.jobs/check.log"
  printf '{}' > "$state/hidden-task.jobs/check.json"
  printf 'test' > "$state/procevent-inbox/hidden-event.result"
  printf '{"t":%s,"key":"state_bytes","value":15,"bytes_by_producer":{"job_logs":12,"process_events":3}}\n' \
    "$((now - 86400))" > "$history"
  printf '{"t":%s,"key":"state_bytes","value":7,"bytes_by_producer":{"job_logs":7}}\n' \
    "$((now - 172800))" >> "$history"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot record storage usage'
  jq -e '.measures.state_growth_mb_per_day | .bytes_by_producer.job_logs == 10 and
    .bytes_by_producer.job_records == 2 and .delta_bytes_by_producer.job_logs == -2 and
    .delta_bytes_by_producer.process_events == 1 and
    ([.delta_bytes_by_producer[]] | add) == (([.bytes_by_producer[]] | add) - 15)' "$snapshot" >/dev/null ||
    fail 'storage totals and deltas do not use the same sample'
  jq -es '[.[] | select(.key == "state_bytes")] | length == 3 and
    (.[1] | has("bytes_by_producer") | not) and .[2].bytes_by_producer.job_logs == 10' "$history" >/dev/null ||
    fail 'producer details grew beyond the comparison window or the aggregate expired'
  if grep -E 'hidden-(event|task)' "$snapshot" "$history" >/dev/null; then fail 'a producer leaked a name'; fi
  pass 'the existing storage walk identifies producer growth without paths or an extra scan'
)

test_stop_wait_is_outside_blocking_budget() (
  new_home
  hook_runs 20 20
  sed 's/"pretool-cd"/"stop-autoarm"/g; s/"ms":20,/"ms":27000000,/g' \
    "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl" > "$HOME_DIR/parked"
  cat "$HOME_DIR/parked" >> "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl"
  python3 "$BUDGETS" check >/dev/null || fail 'cannot measure the blocking hooks'
  jq -e '.measures.hook_run_p95_ms | .value == 20 and .exceeded == false' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail 'intentional Stop waits inflated the blocking-hook budget'
  assert_absent "$HOME_DIR/state/budget-hook_run_p95_ms.budget-alarm"
  pass 'asynchronous Stop wall time does not generate false blocking latency alarms'
)

test_exceeded_limit_alarms_once_per_day() {
  new_home
  local limit alarm
  limit=$(hook_limit)
  hook_runs 20 "$((limit + 1))"
  python3 "$BUDGETS" check >/dev/null || fail "check exits nonzero"
  alarm=$HOME_DIR/state/budget-hook_run_p95_ms.budget-alarm
  assert_present "$alarm"
  assert_grep "hook_run_p95_ms=$((limit + 1)) ms over limit $limit" "$alarm" "alarm names value and limit"
  assert_grep 'skip: FM_BUDGETS=0' "$alarm" "alarm prints how a human skips it"
  jq -e '.measures.hook_run_p95_ms.exceeded == true' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "published table does not mark the exceeded measure"
  assert_grep '"key": "hook_run_p95_ms"' "$HOME_DIR/state/budgets-history.jsonl" "hourly history line"
  rm -f -- "$alarm"
  python3 "$BUDGETS" check >/dev/null
  assert_absent "$alarm"
  pass "an exceeded limit alarms once and not again within 24 h"
}

# A relapse asks for a fresh reviewer routed by the dispatch matrix: naming
# another provider sent reviews outside the captain's matrix.
test_relapse_reviewer_follows_the_dispatch_matrix() {
  new_home
  local limit alarm cache=$HOME_DIR/state/.budgets-cache.json
  limit=$(hook_limit)
  hook_runs 20 "$((limit + 1))"
  python3 "$BUDGETS" check >/dev/null || fail "first check exits nonzero"
  alarm=$HOME_DIR/state/budget-hook_run_p95_ms.budget-alarm
  assert_present "$alarm"
  rm -f -- "$alarm"
  jq '.episodes.hook_run_p95_ms.alarms |= map(. - 172800)' "$cache" > "$cache.new" && mv "$cache.new" "$cache"
  python3 "$BUDGETS" check >/dev/null || fail "relapse check exits nonzero"
  assert_grep 'relapse: 1 earlier alarm(s) in 14 days' "$alarm" "the second alarm is a relapse"
  assert_grep 'fresh reviewer, routed by the dispatch matrix like any worker' "$alarm" "the reviewer follows the matrix"
  ! grep -q 'other provider' "$alarm" || fail "the relapse still names another provider"
  pass "a relapse asks for a reviewer routed by the dispatch matrix"
}

test_installation_file_moves_the_limit() {
  new_home
  local limit
  limit=$(hook_limit)
  hook_runs 20 "$((limit + 1))"
  printf '{"measures":{"hook_run_p95_ms":{"limit":%s}}}\n' "$((limit + 5))" > "$HOME_DIR/config/budgets.json"
  assert_equals "$((limit + 5))" "$(hook_limit)" "limits reads the installation file"
  python3 "$BUDGETS" check >/dev/null
  assert_absent "$HOME_DIR/state/budget-hook_run_p95_ms.budget-alarm"
  jq -e '.measures.hook_run_p95_ms.exceeded == false' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "the raised limit was not applied"
  pass "the installation file is the one limit that tests and monitoring read"
}

test_spend_alarms_require_configured_limits() {
  new_home
  local now hour measure
  now=$(date +%s)
  mkdir -p "$HOME_DIR/data/task"
  printf '{"by":[{"usd":7}]}\n' > "$HOME_DIR/data/task/usage.json"
  printf '{"samples":{"task":[[%s,0]]}}\n' "$((now - 3600))" > "$HOME_DIR/state/.budgets-cache.json"
  for ((hour = 1; hour <= 72; hour++)); do
    printf '{"key":"task_usd_per_h_max","t":%s,"value":1}\n' "$((now - hour * 3600))"
    printf '{"key":"usd_per_day","t":%s,"value":2}\n' "$((now - hour * 3600))"
  done > "$HOME_DIR/state/budgets-history.jsonl"
  printf '{"key":"usd_total","t":%s,"value":0}\n' "$((now - 86400))" >> "$HOME_DIR/state/budgets-history.jsonl"

  python3 "$BUDGETS" check >/dev/null || fail 'check spend with historical samples'
  for measure in task_usd_per_h_max usd_per_day; do
    assert_absent "$HOME_DIR/state/budget-$measure.budget-alarm" \
      "historical spend should not set an alarm threshold: $measure"
    jq -e --arg measure "$measure" '.measures[$measure] | .value == 7 and .limit == null and .exceeded == null' \
      "$HOME_DIR/state/budgets.json" >/dev/null \
      || fail "measured spend has no implicit limit: $measure"
  done

  printf '{"measures":{"task_usd_per_h_max":{"limit":6},"usd_per_day":{"limit":6}}}\n' > "$HOME_DIR/config/budgets.json"
  python3 "$BUDGETS" check >/dev/null || fail 'check spend with explicit limits'
  for measure in task_usd_per_h_max usd_per_day; do
    assert_grep "USD over limit 6" "$HOME_DIR/state/budget-$measure.budget-alarm" "explicit spend limit alarms"
  done
  pass "spend is measured with mature history and only alarms on a configured limit"
}

test_missing_data_is_unmeasured() {
  new_home
  python3 "$BUDGETS" check >/dev/null
  jq -e '.measures.hook_run_p95_ms.value == null and .measures.hook_run_p95_ms.exceeded == null
    and .measures.home_summary_age_s.value == null' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "missing data was not published as unmeasured: $(cat "$HOME_DIR/state/budgets.json")"
  assert_equals "" "$(find "$HOME_DIR/state" -name '*.budget-alarm')" "no alarm without data"
  pass "a measure with no samples is unmeasured, never within limit"
}

test_wake_budget_measures_first_presentation_for_the_owning_home() {
  new_home
  local diag i own other alarm
  diag="$ROOT/bin/fm-diag.sh"
  own=$("$diag" id "home:$(cd "$HOME_DIR" && pwd -P)")
  other=$("$diag" id "home:another-home")
  for i in 1 2 3 4 5; do
    "$diag" emit wake.ack kind=check age_s=4919
    "$diag" emit wake.present home="$other" actor=main row="other-$i" kind=check age_s=4919
    "$diag" emit wake.present home="$own" actor=main row="own-$i" kind=check age_s=10
    "$diag" emit wake.ack home="$own" actor=main row="own-$i" kind=check age_s=4919 after_present_s=4909
  done
  alarm="$HOME_DIR/state/budget-wake_attention_p95_s.budget-alarm"
  python3 "$BUDGETS" check >/dev/null || fail "check failed"
  assert_absent "$alarm" "legacy acknowledgement ages and other homes must not trigger a wake alarm"
  jq -e '.measures.wake_attention_p95_s | .scope == "home" and .value == 10 and (.detail | contains("5 first presentations"))' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail "budget counted an acknowledgement or another home"
  "$diag" emit wake.present home="$own" actor=branch row=own-6 kind=signal age_s=601
  python3 "$BUDGETS" check >/dev/null || fail "check failed after a late presentation"
  assert_grep 'actor branch, row own-6' "$alarm" "alarm attributes the measured delay"
  pass "wake budget measures the local home's presentation delay and attributes late samples"
}

test_wake_budget_uses_the_presentation_window_and_identity() {
  new_home
  local diag now own i
  diag="$ROOT/bin/fm-diag.sh"
  own=$("$diag" id "home:$(cd "$HOME_DIR" && pwd -P)")
  now=$(date +%s)
  for i in 1 2 3 4 5; do
    "$diag" emit wake.present home="$own" actor=main row="$((now - 1400))-$i" kind=check       presented_at="$((now - 100))" eligible_age_s=10 age_s=1300 proof=claude-transcript
  done
  "$diag" emit wake.present home="$own" actor=main row="$((now - 1400))-1" kind=check     presented_at="$((now - 10))" eligible_age_s=900 age_s=1390 proof=codex-rpc
  "$diag" emit wake.present home="$own" actor=main row="$((now - 4800))-6" kind=check     presented_at="$((now - 3800))" eligible_age_s=1000 age_s=1000 proof=claude-transcript
  "$diag" emit wake.present home="$own" actor=main row="$((now - 900))-7" kind=check     presented_at="$now" age_s=900 proof=fallback-output
  printf '{"e":"wake.present","t":"%s","home":"%s","row":"%s-9","presented_at":%s,"eligible_age_s":10}\n' \
    "$(python3 -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).isoformat())' "$((now - 3700))")" \
    "$own" "$((now - 4000))" "$((now - 3700))" > "$FM_DIAGNOSTICS_HOME/firstmate/events.1.jsonl"
  "$diag" emit wake.present home="$own" actor=main row="$((now - 4000))-9" kind=check \
    presented_at="$now" eligible_age_s=4000 age_s=4000 proof=fallback-output
  printf '%s\t8\tcheck\tstill-queued\tpending row\n' "$((now - 700))" > "$HOME_DIR/state/.wake-queue"
  printf '%s-8 0 %s\n' "$((now - 700))" "$((now - 700))" > "$HOME_DIR/state/.wake-presented"
  python3 "$BUDGETS" check >/dev/null || fail "budget check failed on a mixed window"
  jq -e '.measures.wake_attention_p95_s | .value == 10 and .limit == 600 and
    (.detail | contains("6 first presentations; 5 timed") and contains("1 queued past 600 s")
      and contains("total age 1300 s"))' "$HOME_DIR/state/budgets.json" >/dev/null ||
    fail "budget used retirement time, replay or elapsed time before eligibility"
  pass "wake budget keeps the first proven window and shows unresolved waits without changing p95"
}

test_skip_switches() {
  new_home
  local limit
  limit=$(hook_limit)
  hook_runs 20 "$((limit + 1))"
  FM_BUDGETS=0 python3 "$BUDGETS" check >/dev/null
  assert_absent "$HOME_DIR/state/budgets.json"
  printf '{"measures":{"hook_run_p95_ms":{"alarm":false}}}\n' > "$HOME_DIR/config/budgets.json"
  python3 "$BUDGETS" check >/dev/null
  assert_absent "$HOME_DIR/state/budget-hook_run_p95_ms.budget-alarm"
  jq -e '.measures.hook_run_p95_ms.exceeded == true' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "a silenced measure must still be measured"
  pass "FM_BUDGETS=0 disables the check and alarm=false keeps the measure without alarming"
}

test_watcher_queues_the_alarm_for_firstmate() {
  local dir state out pid child stale i watcher="$ROOT/bin/fm-watch.sh"
  dir=$(make_supercase budget-watch); state="$dir/state"; out="$dir/watch.out"
  child=$(make_supercase budget-owner)
  new_home
  mkdir -p "$dir"/{config,data,projects} "$child"/{config,data,projects,bin}
  printf 'mate\n' > "$child/.fm-secondmate-home"
  printf '# Fixture owner\n' > "$child/AGENTS.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$child/data/backlog.md"
  printf -- '- mate - fixture domain (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
    "$child" > "$dir/data/secondmates.md"
  FM_HOME="$child" "$ROOT/bin/fm-home-summary-refresh.sh" || fail 'could not publish the initial ledger'
  stale=$(( $(date +%s) - 901 ))
  jq --argjson stale "$stale" '.generated_epoch = $stale' "$child/state/home-summary.json" > "$child/aged"
  mv "$child/aged" "$child/state/home-summary.json"
  touch -t 200001010000 "$child/state/home-summary.json"
  printf '{"age_seconds":64,"observed_epoch":1}\n' > "$state/.home-summary-read.json"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_DATA_OVERRIDE="$dir/data" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$watcher" > "$out" &
  pid=$!
  wait_for_exit "$pid" 300 || fail "watcher did not deliver the alarm: $(cat "$out")"
  assert_grep 'check: behavior budget exceeded: home_summary_age_s=' "$out" "watcher delivers the alarm"
  awk -F '\t' '$3 == "check" && $4 == "budget:home_summary_age_s" && $5 ~ /mate via local-ledger/ { found=1 }
    END { exit !found }' "$state/.wake-queue" || fail "alarm did not identify the local route"
  assert_equals "" "$(find "$state" -name '*.budget-alarm')" "the alarm file is consumed"

  PATH="$child/fakebin:$PATH" FM_HOME="$child" FM_POLL=1 FM_BUDGETS=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$watcher" > "$child/watch.out" &
  pid=$!
  for i in $(seq 1 300); do
    jq -e --argjson stale "$stale" '.generated_epoch > $stale' "$child/state/home-summary.json" >/dev/null && break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  jq -e --argjson stale "$stale" '.generated_epoch > $stale' "$child/state/home-summary.json" >/dev/null ||
    fail "owner watcher did not recover publication: $(cat "$child/watch.out")"
  rm -f -- "$state/.budgets-tick"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_DATA_OVERRIDE="$dir/data" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$watcher" > "$dir/recovery.out" &
  pid=$!
  for i in $(seq 1 300); do
    jq -e '.measures.home_summary_age_s.exceeded == false' "$state/budgets.json" >/dev/null && break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  jq -e '.measures.home_summary_age_s.exceeded == false' "$state/budgets.json" >/dev/null ||
    fail "parent watcher did not recover the budget after owner publication: $(cat "$dir/recovery.out")"
  assert_absent "$state/budget-home_summary_age_s.budget-alarm"
  assert_absent "$state/home-summary.json"
  pass "ordinary owner publication and parent budget ticks raise and clear the freshness measure without a fleet view"
}

# A confirmed owner close dates a local landing; an unconfirmed one is left out.
# completion_receipt projects the close as delivered_time, so a reader of the
# raw receipt failed every budget check once a project held a local close.
test_local_close_dates_its_landing() {
  local dir repo epoch
  dir=$(make_supercase local-close-receipt)
  repo="$dir/repo"
  mkdir -p "$repo"
  epoch=$(date +%s)
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  GIT_COMMITTER_DATE="@$((epoch - 600))" git -C "$repo" commit -q --allow-empty -m base
  git -C "$repo" checkout -qb fm/landed main
  GIT_COMMITTER_DATE="@$((epoch - 500))" git -C "$repo" commit -q --allow-empty -m landed
  git -C "$repo" checkout -q main
  GIT_COMMITTER_DATE="@$((epoch - 400))" git -C "$repo" merge -q --ff-only fm/landed
  python3 - "$ROOT/bin" "$dir" "$repo" "$((epoch - 400))" <<'PY' || fail 'a local close did not date its landing'
import datetime, json, sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])
import fm_integration
home, repo, landed = Path(sys.argv[2]), sys.argv[3], int(sys.argv[4])
closed = datetime.datetime.fromtimestamp(landed + 60, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
completion = {'verb': 'done'}
rows, presentations = {}, {}
for task in ('landed', 'unconfirmed'):
    rows[task] = dict(id=task, repo='alpha', state='done', kind='ship', local_note='local main', completion=completion)
    presentations[task] = {'presentation': {'request': {'id': 'request-' + task}}, 'progress_record': {'gates': {}}}
(home / 'data/landed').mkdir(parents=True)
(home / 'data/landed/completion.json').write_text(json.dumps(dict(
    schema='fm-delivery-completion.v1', home=str(home), id='landed', completion=completion,
    artifact='local main', valid=True, at=closed)))
owner = SimpleNamespace(home=home, rows=rows, presentations=presentations)
events, _ = fm_integration.local_events(owner, repo, 'alpha')
assert events == [dict(task='landed', request='request-landed', at=landed, source='owner-close-and-reflog')], events
PY
  pass 'a confirmed local close dates its own landing and an unconfirmed close is skipped'
}

# Reuse the watcher's actual queued payload and the same aged request throughout.
check_parked_integration_alarm() (
  local receipt="$state/captain-request.parked" status="$state/captain-request.status"
  local backlog="$dir/data/backlog.md" notice queue before result
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  queue="$state/.wake-queue"
  notice=$(awk -F '\t' '$4=="budget:operational-progress" {print $5; exit}' "$queue")
  [ -n "$notice" ] || fail 'missing operational notice'
  before=$(cat "$queue")

  queued_state() {
    local target=$1 label=$2
    fm_wake_row_decide check budget:operational-progress "$notice"
    [ "$FM_WAKE_ROW_STATE" = "$target" ] || fail "$label: queued notice is $FM_WAKE_ROW_STATE, expected $target"
    if fm_wake_pause_held check budget:operational-progress "$notice"; then result=held; else result=due; fi
    [ "$result" = "$target" ] || fail "$label: watcher treated the notice as $result"
  }
  check_clock() {
    python3 "$BUDGETS" check >/dev/null || fail "$2: reconcile clocks"
    if [ "$1" = held ]; then
      jq -e '.integration.overdue == []' "$state/budgets.json" >/dev/null || fail "$2: request still overdue"
      assert_absent "$alarm"
    else
      jq -e '.integration.overdue[0].tasks[0] == "captain-request"' "$state/budgets.json" >/dev/null ||
        fail "$2: lost the overdue request"
    fi
    queued_state "$1" "$2"
  }

  queued_state due 'initial request'
  printf 'park_phase=stopping\npark_wait=needs-decision [key=approval-a]\n' > "$receipt"
  check_clock due 'incomplete park'
  printf 'park_phase=parked\n' >> "$receipt"
  check_clock held 'completed decision park before the backlog call'
  printf 'needs-decision [key=approval-a]: approve this delivery\nresolved [key=another]: unrelated reply\n' > "$status"
  check_clock held 'reply to a different key'
  printf 'resolved [key=approval-a]: approved\n' >> "$status"
  check_clock due 'matching answer with the receipt still present'
  assert_present "$alarm"
  printf 'resolved [key=approval-a]: approved\n' > "$status"
  queued_state due 'answer retained after the original request rotated out'
  printf 'needs-decision [key=approval-a]: renewed choice\n' >> "$status"
  check_clock held 'reopened decision'
  printf 'spawn_gen=old\n' >> "$receipt"
  cp "$state/captain-request.meta" "$dir/before-decision.meta"
  printf 'spawn_gen=current\n' >> "$state/captain-request.meta"
  check_clock due 'park from an earlier launch'
  rm -f "$receipt"
  check_clock due 'unparked worker still needs review'
  rm -f "$status"
  printf 'spawn_gen=current\npark_phase=stopping\npark_wait=paused: check results\npark_phase=parked\n' > "$receipt"
  check_clock due 'unrelated park'
  printf 'spawn_gen=current\npark_phase=parked\npark_wait=needs-decision [key=approval-a]\npark_phase=stopping\n' > "$receipt"
  queued_state due 'last phase is still stopping'
  rm -f "$receipt"

  tasks-axi hold captain-request --kind captain --reason 'Approve landing' --file "$backlog" >/dev/null || fail 'add late hold'
  check_clock held 'approval hold added after queueing'
  drained=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain held notice: $drained"
  case "$drained" in *'integration overdue'*) fail 'held alarm was presented' ;; esac
  [ "$(cat "$queue")" = "$before" ] || fail 'held alarm was consumed or replaced'
  tasks-axi unhold captain-request --file "$backlog" >/dev/null || fail 'clear late hold'
  check_clock due 'approval hold released'

  tasks-axi add review-approval 'Approve the shared review' --kind captain --file "$backlog" >/dev/null || fail 'create approval'
  tasks-axi hold review-approval --kind captain --reason 'Review pending' --file "$backlog" >/dev/null || fail 'open approval'
  queued_state due 'unrelated approval'
  printf 'spawn_gen=current\npark_phase=stopping\npark_wait=needs-decision [key=approval-a]: approve\npark_phase=parked\n' > "$receipt"
  printf 'needs-decision [key=approval-a]: approve\ncaptain-held [key=approval-a]: tracked by review-approval\n' > "$status"
  printf 'decisions_reviewed=1\ndecision_keys=review-approval\n' >> "$state/captain-request.meta"
  check_clock held 'the reviewed captain call took over the key'
  tasks-axi unhold review-approval --file "$backlog" >/dev/null || fail 'release transferred approval'
  check_clock due 'transferred approval cleared while still parked'
  rm -f "$status" "$receipt"
  mv "$dir/before-decision.meta" "$state/captain-request.meta"
  tasks-axi hold review-approval --kind captain --reason 'New review pending' --file "$backlog" >/dev/null || fail 'reopen approval'
  tasks-axi hold captain-request --kind external --reason 'Preserve branch' --file "$backlog" >/dev/null || fail 'preserve branch'
  tasks-axi block captain-request --by review-approval --file "$backlog" >/dev/null || fail 'link pending approval'
  tasks-axi hold captain-request --kind external --reason 'Preserve branch' --until "$(date +%Y-%m-%d)" \
    --file "$backlog" >/dev/null || fail 'date the external hold today'
  check_clock held 'expired branch hold with open approval dependency'
  tasks-axi unblock captain-request --by review-approval --file "$backlog" >/dev/null || fail 'unlink approval'
  check_clock due 'last approval dependency cleared'
  tasks-axi unhold captain-request --file "$backlog" >/dev/null || fail 'remove expired hold'
  [ "$(cat "$queue")" = "$before" ] || fail 'checking the alarm changed the wake queue'

  # A held notice shares its key with the next ship. A repeated check
  # must preserve its original sequence without starving that ship.
  tasks-axi add another 'Next delivery' --kind ship --repo alpha --file "$backlog" >/dev/null || fail 'add second ship'
  tasks-axi hold captain-request --kind captain --reason 'Pending review' --file "$backlog" >/dev/null || fail 'hold first ship'
  fm_wake_append check budget:operational-progress "$notice" || fail 'repeat held notice'
  [ "$(cat "$queue")" = "$before" ] || fail 'a repeated check replaced the original sequence'
  python3 -B - "$BUDGETS" <<'PY' || fail 'generate simultaneous alarms'
from pathlib import Path
import runpy, sys, time
sys.path.insert(0, str(Path(sys.argv[1]).parent))
alarm = runpy.run_path(sys.argv[1])['operational_alarm']
overdue = [dict(project='alpha', request='second', since=1, tasks=['another'], next_step='review task continuation')]
alarm(int(time.time()), {}, dict(overdue=overdue), dict(runs=3, slots=2))
PY
  local slot_alarm="$state/budget-operational-slots.budget-alarm" presented
  assert_present "$slot_alarm"
  fm_wake_append check budget:operational-progress "$(cat "$alarm")" || fail 'queue second ship'
  fm_wake_append check budget:operational-slots "$(cat "$slot_alarm")" || fail 'queue slot pressure'
  fm_wake_append check budget:operational-progress "$(cat "$slot_alarm")" || fail 'repeat slot pressure'
  presented=$(fm_wake_print_presentable_notices "$queue") || fail 'read independent notices'
  [ "$(printf '%s\n' "$presented" | wc -l | tr -d ' ')" = 2 ] || fail "unexpected notices: $presented"
  case "$presented" in *'next task another;'*'3 test runs for 2 host test slots'*) ;; *) fail "missing companion: $presented" ;; esac
  case "$presented" in *'next task captain-request;'*) fail 'held ship surfaced with its companion' ;; esac
  tasks-axi unhold captain-request --file "$backlog" >/dev/null || fail 'clear first ship'
  presented=$(fm_wake_print_presentable_notices "$queue") || fail 'read released notice'
  printf '%s\n' "$presented" | grep -Fxq "$before" || fail 'original notice was not restored unchanged'
  tasks-axi 'done' another --note 'Delivered' --file "$backlog" >/dev/null || fail 'complete second ship'
  fm_wake_row_decide check budget:operational-progress "$(cat "$alarm")"
  [ "$FM_WAKE_ROW_STATE" = retired ] || fail 'completed ship still requests a turn'
  fm_wake_result_retired budget:operational-progress "$(cat "$alarm")" || fail 'completed notice cannot retire'
  fm_wake_result_retired budget:operational-progress "$(cat "$alarm")" ack && fail 'in-flight receipt lost its sequence'
  pass 'a held ship does not block another delivery or independent test capacity'
  pass 'pending approvals hold the integration clock and existing notice until the exact wait clears'
)

test_overdue_delivery_with_no_lanes() (
  command -v tasks-axi >/dev/null || { printf 'SKIP: tasks-axi required\n'; return 0; }
  local dir repo epoch state alarm pid task drained seqs generation
  dir=$(make_supercase integration-clock)
  state="$dir/state"
  repo="$dir/projects/alpha"
  mkdir -p "$dir/data" "$dir/config" "$repo" "$dir/slots"
  ln -s "$ROOT/bin" "$dir/bin" || fail 'mount fixture commands'
  export FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_DATA_OVERRIDE="$dir/data" FM_DIAGNOSTICS_HOME="$dir/diag" FM_TEST_LOCK_DIR="$dir/slots"
  export FM_BUDGETS=1 FM_DIAGNOSTICS=1
  printf '{}\n' > "$state/home-summary.json"
  printf '1\nmin-avail-gb 1000000\n' > "$dir/config/lane-capacity"
  printf '%s\n' '- alpha [local-only +yolo] - Test project' > "$dir/data/projects.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"

  epoch=$(date +%s)
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  GIT_COMMITTER_DATE="@$((epoch - 7500))" git -C "$repo" commit -q --allow-empty -m base
  for task in captain-request unrelated; do
    bash "$ROOT/bin/fm-tasks-axi.sh" add "$task" "$task" --repo alpha --kind ship >/dev/null \
      || fail "create task $task"
    git -C "$repo" checkout -qb "fm/$task" main
    GIT_COMMITTER_DATE="@$((epoch - 7470))" git -C "$repo" commit -q --allow-empty -m "$task"
  done
  git -C "$repo" checkout -q main
  printf '# Task\n\n## Captain\047s intent\n\nDeliver the fixture change.\n' > "$dir/data/captain-request/brief.md"
  # A retained pre-upgrade brief can exceed the reader bound solely because
  # old relaunch notes follow the complete task section.
  printf '\n# Setup\n' >> "$dir/data/captain-request/brief.md"
  python3 - "$dir/data/captain-request/brief.md" <<'PYLARGE'
import sys
with open(sys.argv[1], 'a') as out:
    out.write('legacy progress ' * 100000)
PYLARGE
  python3 - "$dir/data/captain-request/creation.json" "$((epoch - 7260))" <<'PY' || fail "age the original request"
import datetime, json, pathlib, sys
path = pathlib.Path(sys.argv[1])
record = json.loads(path.read_text())
record['created_at'] = datetime.datetime.fromtimestamp(int(sys.argv[2]), datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
path.write_text(json.dumps(record))
PY
  for task in unrelated captain-request; do
    printf 'kind=ship\nproject=%s\nmode=local-only\nbranch=fm/%s\n' "$repo" "$task" > "$state/$task.meta"
  done
  bash "$ROOT/bin/fm-merge-local.sh" unrelated >/dev/null || fail "land the unrelated request"
  # The landing queues its own outcome notice for the owner. Handle it as the
  # owner would, so the watcher below starts from an empty queue.
  drained=$(bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "drain the landing notice: $drained"
  printf '%s\n' "$drained" | grep -q 'merge landed: unrelated local' \
    || fail "the landing queued no outcome notice: $drained"
  seqs=$(printf '%s\n' "$drained" | awk -F '\t' 'NF >= 5 && $3 ~ /^(signal|stale|check|heartbeat)$/ { print $2 }' | paste -sd, -)
  generation=$(printf '%s\n' "$drained" | sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-]*\).*/\1/p' | sort -u)
  bash "$ROOT/bin/fm-wake-drain.sh" --ack "$seqs" --recovery-generation "$generation" >/dev/null 2>&1 \
    || fail "acknowledge the landing notice"
  python3 "$BUDGETS" check >/dev/null || fail "reconcile integration clocks"
  alarm="$state/budget-operational-progress.budget-alarm"
  jq -e '.integration.projects.alpha.requests.unrelated.last_at != null
    and .integration.projects.alpha.requests["captain-request"].last_at == null
    and .integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null \
    || fail "the other request's ref movement concealed the overdue request: $(cat "$state/budgets.json")"
  assert_present "$alarm"
  # A UTF-8 character split at the read boundary must not hide a completed intent.
  python3 - "$dir/data/captain-request/brief.md" <<'PYBOUNDARY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
prefix = b"# Task\n\n## Captain's intent\n\nDeliver the fixture change.\n\n# Setup\n"
path.write_bytes(prefix + b'x' * (1048575 - len(prefix)) + 'é'.encode() + b'x')
PYBOUNDARY
  python3 "$BUDGETS" check >/dev/null || fail 'read a split UTF-8 character'
  jq -e '.integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null \
    || fail 'a complete intent disappeared at a UTF-8 boundary'
  # An intent extending beyond the limit must not be mistaken for a complete one.
  python3 - "$dir/data/captain-request/brief.md" <<'PYTRUNCATED'
import sys
from pathlib import Path
Path(sys.argv[1]).write_text("# Task\n\n## Captain's intent\n\n" + 'x' * 1100000)
PYTRUNCATED
  python3 "$BUDGETS" check >/dev/null || fail 'read a truncated intent'
  jq -e '.integration.overdue == []' "$state/budgets.json" >/dev/null \
    || fail 'a truncated intent was accepted'
  printf '# Task\n\n## Captain\047s intent\n\nDeliver the fixture change.\n\n# Setup\n' > "$dir/data/captain-request/brief.md"
  printf '1\nfixture\n' > "$state/.pause-general"
  python3 "$BUDGETS" check >/dev/null || fail 'recheck during general pause'
  jq -e '.integration.overdue == []' "$state/budgets.json" >/dev/null || fail 'paused task remained overdue'
  assert_absent "$alarm"
  printf 'captain-request\n' >> "$state/.pause-general"
  python3 "$BUDGETS" check >/dev/null || fail 'recheck exempt task'
  jq -e '.integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null || fail 'exempt task lost its overdue notice'
  bash "$ROOT/bin/fm-pause-general.sh" off >/dev/null || fail 'resume the installation'
  python3 "$BUDGETS" check >/dev/null || fail 'recheck after general pause'
  jq -e '.integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null || fail 'overdue notice did not resume'
  PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-capacity.sh" --json | jq -e '.verdict.admit == false' >/dev/null \
    || fail "fixture must refuse new lanes"
  PATH="$dir/fakebin:$PATH" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SECONDMATE_LIVENESS_SECS=99999999 "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" &
  pid=$!
  wait_for_exit "$pid" 300 || fail "watcher withheld the delivery wake at zero lanes: $(cat "$dir/watch.out")"
  grep -q 'check: integration overdue .*request captain-request' "$dir/watch.out" \
    || fail "delivery wake names its own request: $(cat "$dir/watch.out")"
  assert_grep 'budget:operational-progress' "$state/.wake-queue" "wake is durable"
  check_parked_integration_alarm || fail 'parked integration alarm regression'
  python3 "$BUDGETS" check >/dev/null || fail "recheck the open obligation"
  jq -e '.integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null \
    || fail "waking the owner settled a request whose branch did not move"

  # A declared timed wait silences the alarm until its time, then it speaks again.
  wait_time() { python3 -c 'import sys,time; print(time.strftime("%Y-%m-%dT%H:%MZ",time.gmtime(int(sys.argv[1]))))' "$1"; }
  printf 'paused [at=%s]: real measurement until %s\n' "$epoch" "$(wait_time "$((epoch + 3600))")" > "$state/captain-request.status"
  python3 "$BUDGETS" check >/dev/null || fail "recheck during the declared wait"
  jq -e '.integration.overdue == []' "$state/budgets.json" >/dev/null \
    || fail "an overdue alarm ignored the declared wait: $(cat "$state/budgets.json")"
  assert_absent "$alarm"
  printf 'paused [at=%s]: real measurement until %s\n' "$epoch" "$(wait_time "$((epoch - 120))")" > "$state/captain-request.status"
  python3 "$BUDGETS" check >/dev/null || fail "recheck after the declared wait expired"
  jq -e '.integration.overdue[0].request == "captain-request"' "$state/budgets.json" >/dev/null \
    || fail "an expired wait without progress must alarm again"
  rm -f "$state/captain-request.status"

  # The already-authorized local landing still uses its normal guard. Its
  # current reflog time is distinct from the old author/commit timestamps.
  git -C "$repo" branch -f fm/captain-request main
  git -C "$repo" checkout -q fm/captain-request
  GIT_COMMITTER_DATE="@$((epoch - 7400))" git -C "$repo" commit -q --allow-empty -m delivery
  git -C "$repo" checkout -q main
  bash "$ROOT/bin/fm-merge-local.sh" captain-request >/dev/null || fail "land the overdue request"
  python3 "$BUDGETS" check >/dev/null || fail "reconcile the successful landing"
  jq -e --argjson recent "$epoch" '.integration.overdue == []
    and .integration.projects.alpha.requests["captain-request"].last_at >= $recent' "$state/budgets.json" >/dev/null \
    || fail "the successful landing must settle only its own overdue clock"
  assert_grep '"e":"integration.ok"' "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl" "the integration was diagnosed"
  assert_absent "$alarm"
  git -C "$repo" update-ref -m 'reset: simulated rewritten default' refs/heads/main HEAD^ \
    || fail "rewrite the disposable project reference"
  python3 "$BUDGETS" check >/dev/null || fail "reconcile the rewritten reference"
  jq -e '.integration.overdue == [] and .integration.projects.alpha.last_at == null' "$state/budgets.json" >/dev/null \
    || fail "a rewritten reference was counted as a successful integration"
  pass "the watcher brings forward due delivery with no lane, retaining it until its ref actually advances"
)

if [ "${FM_TEST_ONLY:-}" = held-budget ]; then
  test_state_growth_attributes_existing_walk
  test_stop_wait_is_outside_blocking_budget
  test_deferred_diagnosis_keeps_its_alarm
  test_exceeded_limit_alarms_once_per_day
  exit
fi
if [ "${FM_TEST_ONLY:-}" = integration-clock ]; then
  test_overdue_delivery_with_no_lanes
  exit
fi

test_obligation_events_count_for_a_day() {
  new_home
  FM_DIAGNOSTICS=1 bash "$ROOT/bin/fm-diag.sh" emit obligation.overdue category=ready-work
  python3 "$BUDGETS" check >/dev/null || fail 'overdue obligation budget failed'
  jq -e '.measures.obligations_overdue_per_day.value == 1 and .measures.obligations_overdue_per_day.limit == 0 and .measures.obligations_overdue_per_day.exceeded == true' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail 'overdue event was not counted against zero'
  jq -e 'select(.e == "obligation.overdue" and .category == "ready-work")' "${HOME_DIR%/home}/diag/firstmate/events.jsonl" >/dev/null \
    || fail 'diagnostic event lost its category'
  pass 'overdue obligations are diagnosed and counted against the daily limit'
}

test_obligation_events_count_for_a_day

# The watcher re-pages an unresolved obligation every period; the measure's
# unit is obligations, so repeated pages of one obligation count once.
test_repeated_pages_count_one_obligation() {
  new_home
  local prior=$HOME_DIR/state/prior events=${HOME_DIR%/home}/diag/firstmate/events.jsonl
  : > "$prior"
  touch -t 202001010000 "$prior"
  # A child shell loads the real emitter, as the watcher does.
  STATE=$HOME_DIR/state CONFIG=$HOME_DIR/config FM_OBLIGATION_SECONDS=1 FM_DIAGNOSTICS=1 \
    bash -c '
      . "$1/bin/fm-platform-lib.sh"; . "$1/bin/fm-obligation-lib.sh"; . "$1/bin/fm-diag.sh"
      watch_event_append() { :; }
      wake() { :; }
      for i in 1 2 3; do
        [ "$i" = 1 ] || sleep 1.1
        fm_obligation_observe ready-brief-alpha ready-work brief:alpha "alpha (prepare its brief)" "$2" || exit 1
      done
      fm_obligation_observe status-beta blocked blocked "beta: blocked" "$2"
    ' _ "$ROOT" "$prior" || fail 'fixture: page the obligations'
  # The log records each obligation when it first falls due, not every page.
  [ "$(grep -c '"obligation.overdue"' "$events")" = 2 ] \
    || fail 'fixture: expected one overdue event per obligation'
  python3 "$BUDGETS" check >/dev/null || fail 'overdue obligation budget failed'
  jq -e '.measures.obligations_overdue_per_day.value == 2 and .measures.obligations_overdue_per_day.exceeded == true' \
    "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "repeated pages were counted as obligations: $(jq -c .measures.obligations_overdue_per_day "$HOME_DIR/state/budgets.json")"
  if grep -F 'alpha' "$events" >/dev/null; then
    fail 'the diagnostic log carries a raw obligation key'
  fi
  pass 'repeated pages of one overdue obligation count once against the daily limit'
}

test_repeated_pages_count_one_obligation
# Every message a worker receives is one inbox record. The first notice of a
# wait the worker declared is its own requested wake, so only a repeated notice
# of that wait counts; a Lavish result delivered to its owner is the same
# message as its procevent-inbox result, and an unowned result reached no worker.
test_worker_messages_count_steers_and_repeated_wait_notices() {
  new_home
  local notice i
  # The real watcher text, so a change to it cannot silently bypass the measure.
  # shellcheck disable=SC2016 # the pattern matches a literal $last
  notice=$(sed -n 's/^  message="\(Your declared pause condition has been reached[^$]*\)\$last"$/\1/p' "$ROOT/bin/fm-watch.sh")
  [ -n "$notice" ] || fail 'fixture: wait notice text not found in the watcher'
  STATE=$HOME_DIR/state NOTICE=$notice bash -c '
    . "$1/bin/fm-task-inbox-lib.sh"
    for i in 1 2 3 4 5 6 7; do
      fm_task_inbox_write "$STATE" alpha "${NOTICE}paused [at=$i]: [wait-job=job-$i] own test run" >/dev/null || exit 1
    done
    fm_task_inbox_write "$STATE" alpha "${NOTICE}paused [at=7]: [wait-job=job-7] own test run" >/dev/null || exit 1
    fm_task_inbox_write "$STATE" alpha "Rebase onto main before continuing." >/dev/null || exit 1
    fm_task_inbox_write "$STATE" beta "Lavish review feedback is captured for task beta." >/dev/null || exit 1
  ' _ "$ROOT" || fail 'fixture: write inbox records'
  mkdir -p "$HOME_DIR/state/procevent-inbox"
  : > "$HOME_DIR/state/procevent-inbox/lavish-b.1.result"
  printf 'beta\n' > "$HOME_DIR/state/procevent-inbox/lavish-b.1.owner-task"
  for i in 1 2 3; do : > "$HOME_DIR/state/procevent-inbox/lavish-u.$i.result"; done
  python3 "$BUDGETS" check >/dev/null || fail 'worker message budget failed'
  jq -e '.measures.worker_messages_per_h_max | .value == 2 and (.detail | test("busiest worker alpha \\(7 requested"))' \
    "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "requested wait notices or duplicated results were counted: $(jq -c .measures.worker_messages_per_h_max "$HOME_DIR/state/budgets.json")"
  rm -rf "$HOME_DIR/state/alpha.inbox"
  python3 "$BUDGETS" check >/dev/null || fail 'worker message budget failed'
  jq -e '.measures.worker_messages_per_h_max.value == 1' "$HOME_DIR/state/budgets.json" >/dev/null \
    || fail "a delivered result counted twice or an unowned one counted: $(jq -c .measures.worker_messages_per_h_max "$HOME_DIR/state/budgets.json")"
  pass 'worker messages count steers and repeated wait notices, each delivered result once'
}

test_worker_messages_count_steers_and_repeated_wait_notices
test_legacy_summary_age_is_display_history() {
  new_home
  printf '{"age_seconds":1800,"observed_epoch":1}\n' > "$HOME_DIR/state/.home-summary-read.json"
  python3 "$BUDGETS" table > "$HOME_DIR/table" || fail "legacy table failed"
  grep -Eq '^home_summary_age_s +1800 +900 +unknown +legacy age sample' "$HOME_DIR/table" ||
    fail 'legacy age is display history'
  python3 "$BUDGETS" check >/dev/null || fail "summary budget check failed"
  jq -e '.measures.home_summary_age_s | .value == null and .exceeded == null and .observation.routes == []' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail "legacy scalar displaced a complete standalone observation"
  assert_absent "$HOME_DIR/state/budget-home_summary_age_s.budget-alarm"
  assert_present "$HOME_DIR/state/.home-summary-read.json"
  pass "legacy summary ages remain readable until the first collection and never alarm"
}

if [ "${FM_TEST_ONLY:-}" = home-summary-flow ]; then
  test_legacy_summary_age_is_display_history
  test_watcher_queues_the_alarm_for_firstmate
  exit
fi
test_legacy_summary_age_is_display_history
test_local_close_dates_its_landing
if [ "${FM_TEST_ONLY:-}" = wake-window ]; then
  test_wake_budget_uses_the_presentation_window_and_identity
  exit
fi
test_wake_budget_uses_the_presentation_window_and_identity

test_state_growth_attributes_existing_walk
test_stop_wait_is_outside_blocking_budget
test_deferred_diagnosis_keeps_its_alarm
test_exceeded_limit_alarms_once_per_day
test_relapse_reviewer_follows_the_dispatch_matrix
test_watcher_queues_the_alarm_for_firstmate
test_installation_file_moves_the_limit
test_spend_alarms_require_configured_limits
test_missing_data_is_unmeasured
test_wake_budget_measures_first_presentation_for_the_owning_home
test_skip_switches
test_overdue_delivery_with_no_lanes

# The integration clock reads the default branch's reflog after the backlog
# owner has loaded. A load that spends the shared five-second progress budget
# must not blind it: under load on 11 Dec the clock measured no integration at
# all, so the overdue notice could never fire.
test_integration_clock_survives_a_spent_progress_budget() (
  local dir repo
  dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-budgets-clock.XXXXXX")
  repo="$dir/repo"
  git init -q -b main "$repo"
  git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m one
  git -C "$repo" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m two
  python3 - "$ROOT/bin" "$repo" <<'PY' || { rm -rf "$dir"; fail "a spent progress budget blinded the integration clock"; }
import sys, time
sys.path.insert(0, sys.argv[1])
import fm_progress, fm_integration
fm_progress._deadline = time.monotonic() - 1
moves, since = fm_integration.ref_history(sys.argv[2])
assert moves and since is not None, (moves, since)
PY
  rm -rf "$dir"
  pass "the integration clock reads the reflog after the progress budget is spent"
)
test_integration_clock_survives_a_spent_progress_budget

# A long-running captain request grows its brief past 64 KiB with relaunch
# progress notes; the overdue clock must still recognize it as the captain's.
test_integration_clock_reads_a_large_captain_brief() (
  local dir
  dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-budgets-brief.XXXXXX")
  mkdir -p "$dir/data/big-request"
  {
    printf '# Task\n## Captain\047s intent\n"Fix the slow machine."\n\n## Firstmate spec\n'
    for _ in $(seq 1 1200); do printf '## Progress note\nContinue from this saved progress note; nothing else to add here.\n'; done
  } > "$dir/data/big-request/brief.md"
  [ "$(wc -c < "$dir/data/big-request/brief.md")" -gt 65536 ] || { rm -rf "$dir"; fail "fixture brief is not larger than 64 KiB"; }
  python3 - "$ROOT/bin" "$dir" <<'PY' || { rm -rf "$dir"; fail "a large captain brief was not recognized as the captain's request"; }
import sys, types
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_integration
owner = types.SimpleNamespace(structure={'order': []}, home=Path(sys.argv[2]))
assert fm_integration.captain_request(owner, 'big-request')
PY
  rm -rf "$dir"
  pass "the integration clock recognizes a captain request whose brief exceeds 64 KiB"
)
test_integration_clock_reads_a_large_captain_brief

test_legacy_categories_do_not_alarm() {
  new_home
  local epoch
  printf 'backend = "markdown"\n' > "$HOME_DIR/.tasks.toml"
  printf '%s\n' '## Queued' '- [ ] root-already-linked - A root that is still open' > "$HOME_DIR/data/backlog.md"
  epoch=$(date +%s)
  printf '{"episodes":{"nudges_resources_per_day":{"alarms":[%s]}}}\n' "$((epoch - 172800))" > "$HOME_DIR/state/.budgets-cache.json"
  printf '{"measures":{"nudges_resources_per_day":{"limit":0}}}\n' > "$HOME_DIR/config/budgets.json"
  TZ=UTC+8 python3 - "$HOME_DIR/state/nudges.jsonl" <<'PYFIXTURE'
import datetime as dt
import json
from pathlib import Path
import sys

midnight = dt.datetime.combine(dt.date.today(), dt.time())
rows = [
    dict(time=midnight.astimezone(dt.timezone.utc).isoformat(),
         cause='covered', task='root-already-linked', category='resources'),
    dict(time=(midnight - dt.timedelta(minutes=10)).astimezone(dt.timezone.utc).isoformat(),
         cause='covered', task='root-already-linked', category='dispatch'),
    dict(time=midnight.astimezone().isoformat(), category='new-orders'),
]
Path(sys.argv[1]).write_text(''.join(json.dumps(row) + '\n' for row in rows))
PYFIXTURE
  TZ=UTC+8 python3 "$BUDGETS" check >/dev/null || fail 'measure existing corrections'
  assert_absent "$HOME_DIR/state/budget-nudges_resources_per_day.budget-alarm" \
    'a tagged correction with an existing root still triggered a false relapse'
  jq -e '.measures | (keys | map(select(startswith("nudges_"))) | length == 0)
        and (.correction_causes_unrooted.value == 0)
        and (.supervisor_interventions_per_day | .value == 1 and .alarm == false and .detail == "covered: 1")' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail 'legacy categories alarmed or the local calendar day was counted incorrectly'
  jq -e '.episodes | has("nudges_resources_per_day") | not' "$HOME_DIR/state/.budgets-cache.json" >/dev/null \
    || fail 'a retired measure kept its alarm episode'
  if bash "$ROOT/bin/fm-nudge.sh" record --level overseer --category resources --text 'check load'; then
    fail 'accepted a correction without a general cause'
  fi
  bash "$ROOT/bin/fm-nudge.sh" record --level overseer --category resources --cause covered --text 'check load' \
    || fail 'old category option broke the correction'
  jq -s -e 'last | .cause == "covered" and .task == "root-already-linked" and (has("category") or has("recurred") | not)' \
    "$HOME_DIR/state/nudges.jsonl" >/dev/null || fail 'old option still stores a category or an absent root is reported as recurrence'
  bash "$ROOT/bin/fm-nudge.sh" record --level captain --category new-orders --text 'new order' >/dev/null || fail 'legacy new order'
  jq -s -e 'length == 4' "$HOME_DIR/state/nudges.jsonl" >/dev/null || fail 'a new order was written to the correction ledger'
  pass 'legacy categories stay readable without alarms and UTC rows count on their local date'
}
test_legacy_categories_do_not_alarm

# Every correction, at every level, names a general cause; each cause needs an
# open root task in the real backlog, and a cause recorded after its root task
# closed is a recurrence that reopens the debt.
test_corrections_link_root_tasks_and_detect_recurrence() {
  command -v tasks-axi >/dev/null 2>&1 || { echo 'skip: tasks-axi is not installed'; return 0; }
  new_home
  local out
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$HOME_DIR/.tasks.toml"
  : > "$HOME_DIR/data/backlog.md"
  bash "$ROOT/bin/fm-tasks-axi.sh" add root-parallel 'Root: independent work runs in parallel' --kind ship >/dev/null 2>&1 || fail 'open root task'
  : > "$HOME_DIR/SUPERVISOR.md"
  bash "$ROOT/bin/fm-nudge.sh" record --level primary --cause idle-capacity --target t1 --text 'lane cap left capacity idle' >/dev/null || fail 'record primary correction of idle capacity'
  bash "$ROOT/bin/fm-nudge.sh" record --level captain --cause sequenced-work --text 'sequenced independent work' >/dev/null || fail 'record captain correction'
  python3 "$BUDGETS" check >/dev/null || fail 'measure unrooted causes'
  jq -e '.measures.correction_causes_unrooted | .value == 2 and .exceeded and (.detail | contains("idle-capacity") and contains("sequenced-work"))' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail 'causes without a root task are not reported'
  if bash "$ROOT/bin/fm-nudge.sh" link --cause sequenced-work --task no-such-task >/dev/null 2>&1; then
    fail 'linked a root task that is not in the backlog'
  fi
  bash "$ROOT/bin/fm-nudge.sh" link --cause sequenced-work --task root-parallel || fail 'link root task'
  bash "$ROOT/bin/fm-nudge.sh" link --cause idle-capacity --task root-parallel >/dev/null || fail 'link the idle-capacity root task'
  bash "$ROOT/bin/fm-nudge.sh" record --level primary --cause sequenced-work --target t1 --text 'run it in parallel' >/dev/null || fail 'record primary correction'
  jq -s -e 'last | .task == "root-parallel" and .level == "primary"' "$HOME_DIR/state/nudges.jsonl" >/dev/null || fail 'a known cause did not inherit its root task'
  python3 "$BUDGETS" check >/dev/null || fail 'measure linked causes'
  jq -e '.measures.correction_causes_unrooted.value == 0' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'linked causes still counted as debt'
  bash "$ROOT/bin/fm-tasks-axi.sh" add root-merged 'Root: surviving task' --kind ship >/dev/null 2>&1 || fail 'open merged root'
  bash "$ROOT/bin/fm-nudge.sh" link --cause idle-capacity --task root-merged || fail 'move cause to the surviving task'
  bash "$ROOT/bin/fm-tasks-axi.sh" 'done' root-parallel >/dev/null 2>&1 || fail 'close root task'
  bash "$ROOT/bin/fm-nudge.sh" record --level overseer --cause idle-capacity --text 'still working on the merged cause' >/dev/null \
    || fail 'record a correction after merging its root'
  jq -s -e 'last | .task == "root-merged" and (has("recurred") | not)' "$HOME_DIR/state/nudges.jsonl" >/dev/null \
    || fail 'merged cause did not keep its surviving root'
  out=$(bash "$ROOT/bin/fm-nudge.sh" causes) || fail 'list causes'
  assert_contains "$out" 'fixed, no recurrence since' 'a closed root task without recurrence is not shown as fixed'
  if bash "$ROOT/bin/fm-nudge.sh" link --cause sequenced-work --task root-parallel >/dev/null 2>&1; then
    fail 'linked a closed root task'
  fi
  out=$(bash "$ROOT/bin/fm-nudge.sh" record --level captain --cause sequenced-work --text 'sequenced again') || fail 'record recurrence'
  assert_contains "$out" 'RECURRENCE' 'a correction after the root task closed is not flagged'
  python3 "$BUDGETS" check >/dev/null || fail 'measure recurrence'
  jq -e '.measures.correction_causes_unrooted | .value == 1 and (.detail | contains("recurred: sequenced-work"))' \
    "$HOME_DIR/state/budgets.json" >/dev/null || fail 'a recurred cause is not reported'
  assert_contains "$(bash "$ROOT/bin/fm-nudge.sh" causes)" 'recurred' 'causes list hides the recurrence'
  bash "$ROOT/bin/fm-tasks-axi.sh" add root-parallel-2 'Root: parallel dispatch, second fix' --kind ship >/dev/null 2>&1 || fail 'open second root task'
  bash "$ROOT/bin/fm-nudge.sh" link --cause sequenced-work --task root-parallel-2 >/dev/null || fail 'link second root task'
  python3 "$BUDGETS" check >/dev/null || fail 'measure relinked cause'
  jq -e '.measures.correction_causes_unrooted.value == 0' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'relinked cause still counted as debt'
  pass 'corrections group by cause, link open root tasks, and flag a recurrence after the fix'
}
test_corrections_link_root_tasks_and_detect_recurrence

test_correction_root_authority() {
  command -v tasks-axi >/dev/null 2>&1 || { echo 'skip: tasks-axi is not installed'; return 0; }
  new_home
  local nudge tasks backlog archive ledger out
  nudge=$ROOT/bin/fm-nudge.sh
  tasks=$ROOT/bin/fm-tasks-axi.sh
  backlog=$HOME_DIR/data/backlog.md
  archive=$HOME_DIR/data/closed-roots.md
  ledger=$HOME_DIR/state/nudges.jsonl
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\narchive = "data/closed-roots.md"\ndone_keep = 1\n' > "$HOME_DIR/.tasks.toml"
  : > "$backlog"
  bash "$tasks" add root-archive 'General producer problem' --kind primary >/dev/null || fail 'add open root'
  bash "$nudge" record --level captain --cause archived-root --task root-archive --text 'correct the producer' >/dev/null || fail 'record with open root'
  bash "$tasks" 'done' root-archive >/dev/null || fail 'close root'
  bash "$tasks" add root-filler 'Another closed record' --kind primary >/dev/null || fail 'add another root'
  bash "$tasks" 'done' root-filler >/dev/null || fail 'rotate the first closure into the archive'
  assert_grep '- [x] root-archive - ' "$archive" 'the first root is physically archived'
  out=$(bash "$nudge" record --level captain --cause archived-root --text 'the producer did it again') || fail 'record after the archived closure'
  assert_contains "$out" 'RECURRENCE' 'archived closure proves recurrence'
  jq -se 'last | .recurred and .closed_root == "root-archive"' "$ledger" >/dev/null || fail 'preserve the archived root on the recurrence event'
  bash "$tasks" add root-archive 'Reopened general producer problem' --kind primary >/dev/null || fail 'reopen root that is still in the archive'
  assert_grep 'root-archive' "$archive" 'keep the archive when testing reopened-root precedence'
  python3 "$BUDGETS" check >/dev/null || fail 'measure reopened debt'
  jq -e '.measures.correction_causes_unrooted.value == 0' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'a current open root must supersede archived recurrence'

  mv "$backlog" "$backlog.saved" || fail 'simulate unreadable backlog'
  if bash "$nudge" link --cause unresolved-root --task root-archive >/dev/null 2>&1; then
    fail 'accepted an unverified link'
  fi
  out=$(bash "$nudge" record --level primary --cause archived-root --text 'another correction during outage') || fail 'preserve the observation during a read failure'
  assert_contains "$out" 'could not verify' 'record reports unreadable root'
  python3 "$BUDGETS" check >/dev/null || fail 'measure unreadable backlog'
  jq -e '.measures.correction_causes_unrooted | .value == 1 and (.detail | contains("unverified"))' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'unreadable root disappeared from debt'
  mv "$backlog.saved" "$backlog" || fail 'restore backlog'
  out=$(bash "$nudge" record --level captain --cause unresolved-root --task absent-task --text 'previous link is missing') || fail 'preserve correction even with a missing explicit root'
  assert_contains "$out" 'absent' 'record reports absent root'
  python3 "$BUDGETS" check >/dev/null || fail 'measure missing root'
  jq -e '.measures.correction_causes_unrooted | .value == 1 and (.detail | contains("root absent"))' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'missing root ceased to count or a restored root did not clear'

  printf '\n%s\n' '- [x] root-history - Old closure (done 2026-01-01)' >> "$archive"
  printf '%s\n' '{"time":"2026-01-02T08:00:00-07:00","level":"captain","cause":"legacy-recurrence","task":"root-history","text":"seen again after close"}' >> "$ledger"
  python3 "$BUDGETS" check >/dev/null || fail 'measure a historical recurrence'
  jq -e '.measures.correction_causes_unrooted | .value == 2 and (.detail | contains("recurred: legacy-recurrence"))' "$HOME_DIR/state/budgets.json" >/dev/null ||
    fail 'a historical observation after the archive date stayed falsely covered'
  pass 'current, archived, missing, and unreadable roots drive the correction measure'
}
test_correction_root_authority

test_correction_retirement_and_event_identity() {
  new_home
  local nudge ledger original evidence report first second retries_ok=1
  nudge=$ROOT/bin/fm-nudge.sh
  ledger=$HOME_DIR/state/nudges.jsonl
  evidence=$HOME_DIR/data/retirement.json
  original='{"time":"2026-11-24T16:09:09-07:00","gap":"retired-route","level":"overseer","text":"historical fix","target":"old-worker","source":"old observation"}'
  printf '%s\n' "$original" > "$ledger"
  printf '%s\n' '{"producer":"old route","version":"1.2.3","verification":{"state":"missing","evidence":"NOT_FOUND"},"migration":{"state":"applied","evidence":"fixture setup"}}' > "$evidence"
  if bash "$nudge" retire --cause retired-route --event legacy:1 --evidence "$evidence" >/dev/null 2>&1; then
    fail 'accepted retirement without positive evidence'
  fi
  [ "$(cat "$ledger")" = "$original" ] || fail 'rejected retirement changed history'
  printf '%s\n' '{"producer":"old route","version":"1.2.3","verification":{"state":"retired","evidence":"isolated sender verified the old route was retired"},"migration":{"state":"applied","evidence":"fixture setup"}}' > "$evidence"
  if bash "$nudge" retire --cause unrelated --event legacy:1 --evidence "$evidence" >/dev/null 2>&1; then
    fail 'accepted a retirement for an event belonging to a different cause'
  fi
  bash "$nudge" retire --cause retired-route --event legacy:1 --evidence "$evidence" || fail 'record a verified retirement'
  bash "$nudge" retire --cause retired-route --event legacy:1 --evidence "$evidence" || fail 'retry the retirement'
  [ "$(head -1 "$ledger")" = "$original" ] || fail 'retirement rewrote historical correction'
  [ "$(wc -l < "$ledger" | tr -d ' ')" = 2 ] || fail 'retirement retry duplicated the transition'
  report=$(bash "$nudge" causes --json) || fail 'read folded retirement'
  jq -e '."retired-route" | .status == "retired" and .count == 1
      and (.retirements[0] | .event == "legacy:1" and .evidence.version == "1.2.3")' <<<"$report" >/dev/null || fail 'retirement lost traceability'
  python3 "$BUDGETS" check >/dev/null || fail 'measure retirement'
  jq -e '.measures | .correction_causes_unrooted.value == 0 and .correction_causes_retired.value == 1 and .correction_causes_total.value == 1' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'budget conflated retirement and debt'

  bash "$nudge" record --level captain --cause retired-route --text 'same observation text' --event-id observation-one >/dev/null &
  first=$!
  bash "$nudge" record --level captain --cause retired-route --text 'same observation text' --event-id observation-one >/dev/null &
  second=$!
  wait "$first" || retries_ok=0
  wait "$second" || retries_ok=0
  [ "$retries_ok" = 1 ] || fail 'record concurrently retried correction'
  bash "$nudge" record --level captain --cause retired-route --text 'same observation text' --event-id observation-two >/dev/null || fail 'record a distinct observation with matching text'
  bash "$nudge" retire --cause retired-route --event legacy:1 --evidence "$evidence" || fail 'retry historical retirement after a later correction'
  python3 "$BUDGETS" check >/dev/null || fail 'measure later corrections'
  jq -e '.measures | .correction_causes_unrooted.value == 1 and .correction_causes_retired.value == 0 and .correction_causes_total.value == 1' "$HOME_DIR/state/budgets.json" >/dev/null || fail 'historical retirement hid new debt'
  report=$(bash "$nudge" causes --json) || fail 'read later corrections'
  jq -e '."retired-route" | .count == 3 and .pending == 2 and (.retirements | length == 1)' <<<"$report" >/dev/null || fail 'duplicate retry or distinct observations were conflated'
  pass 'ledger event identity preserves history and retirement never covers a later correction'
}
test_correction_retirement_and_event_identity
test_local_completion_receipts() (
  command -v tasks-axi >/dev/null || { printf 'SKIP: tasks-axi required\n'; return 0; }
  local dir repo task head tree next before after
  dir=$(make_supercase receipt-clock)
  repo="$dir/projects/alpha"
  mkdir -p "$dir/data" "$dir/config" "$repo" "$dir/slots"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_DATA_OVERRIDE="$dir/data" FM_DIAGNOSTICS_HOME="$dir/diag" FM_TEST_LOCK_DIR="$dir/slots"
  printf '%s\n' '- alpha [local-only +yolo] - Test project' > "$dir/data/projects.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  git -C "$repo" commit -q --allow-empty -m base
  for task in valid empty historical; do
    bash "$ROOT/bin/fm-tasks-axi.sh" add "$task" "$task" --repo alpha --kind ship >/dev/null || fail "add $task"
    head=$(git -C "$repo" rev-parse main)
    tree=$(git -C "$repo" rev-parse 'main^{tree}')
    next=$(printf '%s\n' "$task" | git -C "$repo" commit-tree "$tree" -p "$head")
    git -C "$repo" update-ref -m "merge fm/$task: Fast-forward" refs/heads/main "$next" "$head" || fail 'create legacy reflog move'
    bash "$ROOT/bin/fm-tasks-axi.sh" 'done' "$task" --note 'local main' >/dev/null || fail "close $task"
  done
  printf '{}\n' > "$dir/data/empty/completion.json"
  python3 - "$dir/data/historical/completion.json" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
record = json.loads(path.read_text())
record.pop('at', None)
path.write_text(json.dumps(record))
PY
  python3 "$BUDGETS" table > "$dir/legacy.out" || fail 'table reads legacy receipts'
  grep -E 'Integration alpha: age \(s\) [0-9]' "$dir/legacy.out" >/dev/null || fail 'valid receipt pairs its legacy merge'
  cp "$dir/data/valid/completion.json" "$dir/valid.saved"
  printf '{}\n' > "$dir/data/valid/completion.json"
  python3 "$BUDGETS" table > "$dir/empty.out" || fail 'table reads missing timestamps'
  assert_grep 'Integration alpha: age (s) None' "$dir/empty.out" 'incomplete receipts do not create events'
  cp "$dir/valid.saved" "$dir/data/valid/completion.json"
  head=$(git -C "$repo" rev-parse main)
  tree=$(git -C "$repo" rev-parse 'main^{tree}')
  next=$(printf 'explicit\n' | git -C "$repo" commit-tree "$tree" -p "$head")
  git -C "$repo" update-ref -m 'firstmate integrate ["explicit", "explicit-request"]' refs/heads/main "$next" "$head" || fail 'create explicit integration'
  before=$(shasum -a 256 "$dir"/data/{valid,empty,historical}/completion.json)
  python3 "$BUDGETS" table > "$dir/table.out" || fail 'table reads valid, empty and incomplete receipts'
  after=$(shasum -a 256 "$dir"/data/{valid,empty,historical}/completion.json)
  assert_equals "$before" "$after" 'table preserves all receipts'
  grep -E 'Integration alpha/explicit-request: age \(s\) [0-9]' "$dir/table.out" >/dev/null || fail 'explicit integration remains counted'
  if grep -E 'Integration alpha/(empty|historical):' "$dir/table.out" >/dev/null; then
    fail 'empty and incomplete receipts must not create events'
  fi
  pass 'table preserves and interprets completion receipts and explicit integrations'
)
test_local_completion_receipts

test_autonomy_reports_live_queues_and_violation_age_without_writes() (
  new_home
  local out before after state holder=0 i
  state=$HOME_DIR/state
  export FM_OWNED_WAIT_SECS=3 FM_GOVERNOR_DIR="$HOME_DIR/governor" FM_USAGE_PROFILE=agents-first
  mkdir -p "$FM_GOVERNOR_DIR/units" "$state/owned-waits/dispatch"
  printf 'worktree=%s\n' "$HOME_DIR" > "$state/probe.meta"
  python3 - "$state" "$FM_GOVERNOR_DIR" "$FM_TEST_LOCK_DIR" <<'PY' &
import fcntl, json, os, pathlib, subprocess, sys, time
state, governor, locks = map(pathlib.Path, sys.argv[1:])
pid = os.getpid()
inventory = state / "worker-inventory"
inventory.mkdir()
for task, presence, generation in (("live", "present", "g1"), ("parked", "dead", "g1"),
                                   ("replaced", "present", "old")):
    (state / f"{task}.meta").write_text(f"window={task}\nspawn_gen=g1\n")
    (inventory / task).write_text(f"{int(time.time())}\t{generation}\t{task}\t{presence}\tworking\tt1\n")
    marker = state / f".worker-idle-{task}"
    marker.write_text(f"{int(time.time()) - 1900}\tg1\t{task}\n")
(state / "worker-visited").mkdir()
(state / "worker-visited/tmux-live").touch()
(state / "tmux-live.meta").write_text("backend=tmux\nwindow=tmux-live\nspawn_gen=g2\n")
(state / ".worker-idle-tmux-live").write_text(f"{int(time.time()) - 10}\tg2\ttmux-live\n")
(state / "legacy.meta").write_text("window=legacy\nspawn_gen=g3\n")
(inventory / "legacy").write_text(f"{int(time.time())}\tg3\tlegacy\tpresent\tworking\tt3\n")
(state / ".worker-idle-legacy").touch()
(state / ".stale-since-parked").touch()
data = governor / "units/probe.json"
handle = data.with_suffix(".lock").open("w")
fcntl.flock(handle, fcntl.LOCK_EX)
now = time.time()
data.write_text(json.dumps(dict(id="probe", owner_state=str(state.resolve()), queued_at=now-20,
                                state="queued", wait=dict(since=now-20, cause_since=now-10,
                                cause="memory kept for the owner", revision="g1"))))
(governor / "state.json").write_text(json.dumps(dict(at=now-200)))
(state / "owned-waits/dispatch/pending").write_text(json.dumps(dict(
    identity="pending", since=now-10, cause_since=now-10, cause="no free lanes", revision="d1")))
run = locks / "fm-test-run.fixture"
run.mkdir()
root = locks / f"firstmate-testrun-{os.getuid()}-{pid}.root"
root.write_text(str(state.parent.resolve()) + "\n")
started = subprocess.check_output(["ps", "-p", str(pid), "-o", "lstart="], text=True,
                                   env=dict(os.environ, TZ="UTC0", LC_ALL="C"))
root.with_suffix(".activity").write_text(f"{run.resolve()}\n{' '.join(started.split())}\n")
(run / "out.0.suite").write_text("fixture.test.sh\n")
(run / "out.0.pid").write_text(f"{pid}\n")
(run / "out.0.remote").touch()
phase = run / "out.0.remote-phase"
phase.write_text("queued\n")
# The phase heartbeat is new. The pinned phase start is older.
begin = phase.with_suffix(".remote-phase.since")
begin.write_text("queued\n")
# The receipt may not predate the owning process.
os.utime(run / "out.0.pid", (now, now))
os.utime(begin, (now-10, now-10))
(state / "fixture-ready").touch()
time.sleep(120)
PY
  holder=$!
  trap 'kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :' EXIT
  for i in {1..100}; do [ ! -f "$state/fixture-ready" ] || break; sleep .1; done
  sleep 6
  touch "$FM_TEST_LOCK_DIR/fm-test-run.fixture/out.0.remote-phase"
  before=$(find "$state" "$FM_GOVERNOR_DIR" "$FM_TEST_LOCK_DIR" -type f | sort)
  out=$(python3 "$BUDGETS" autonomy) || fail 'autonomy command failed'
  after=$(find "$state" "$FM_GOVERNOR_DIR" "$FM_TEST_LOCK_DIR" -type f | sort)
  assert_equals "$before" "$after" 'query must not create state or governor locks'
  jq -e '.invariants | keys == [
      "closed_workers_with_processes", "disk_trend", "eligible_work_unattended",
      "governor_freshness", "governor_queue_age", "home_git_index", "hook_timeouts", "idle_panes",
      "parked_work_ready", "processes_per_second_at_rest", "remote_host_use", "watcher_round"
    ]' <<< "$out" >/dev/null || fail 'autonomy returned an unexpected set of invariants'
  jq -e '.invariants | .idle_panes.tasks == ["legacy", "live", "tmux-live"] and
      .idle_panes.unverified == ["replaced"] and .idle_panes.violation_age_s >= 100 and
      .idle_panes.status == "violated" and .eligible_work_unattended.violation_age_s >= 4 and
      .governor_queue_age.waits[0].cause == "memory kept for the owner" and
      .governor_queue_age.violation_age_s >= 15 and .governor_freshness.violation_age_s >= 100 and
      .remote_host_use.value.queued == 1 and .remote_host_use.violation_age_s >= 1 and
      .remote_host_use.waits[0].cause_age_s >= 1' \
    <<< "$out" >/dev/null || fail "autonomy omitted live age or exact cause: $out"
  pass 'autonomy reports all invariants, live queue causes and ages without mutating inputs'
)
test_autonomy_reports_live_queues_and_violation_age_without_writes

test_idle_rate_requires_a_quiet_interval() {
  python3 -B - "$ROOT/bin" <<'PY' || fail 'busy samples were treated as idle'
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import fm_autonomy as a

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    state, pool = root / 'state', root / 'pool'
    state.mkdir()
    (pool / 'units').mkdir(parents=True)
    os.environ.update(FM_GOVERNOR_DIR=str(pool), FM_TEST_LOCK_DIR=str(root),
                      FM_AUTONOMY_IDLE_PROCESSES_PER_SEC='60', FM_USAGE_PROFILE='occasional')
    now = 100000
    def read(at, previous=None):
        with patch.object(a, 'closed_scopes', return_value=[]), patch.object(a, 'forks', return_value=at*194):
            view, cache = a.inspect(state, root, at, previous, [], False)
        return view['processes_per_second_at_rest'], cache

    _, base = read(now-60)
    (state / '.lock').write_text('123\n')
    turn = state / '.primary-turn'
    turn.write_text('active\t99950\t123\tfixture\n')
    row, busy = read(now, base)
    assert not row['at_rest'] and row['value'] is None, row
    assert row['observed_rate'] == 194 and row['status'] == 'unknown', row
    turn.write_text('idle\t100002\t123\tfixture\n')
    os.utime(turn, (100002, 100002))
    assert read(now+60, busy)[0]['value'] is None
    assert read(now+60, base)[0]['value'] is None, 'a turn ended inside the interval'
    handle = (pool / 'units/test.lock').open('w')
    fcntl.flock(handle, fcntl.LOCK_EX)
    record = pool / 'units/test.json'
    (state / 't.parked').write_text('park_phase=parked\n')
    for kind in ('test', 'job', 'lint', 'lab'):
        record.write_text(json.dumps(dict(id='test', state='active', pid=os.getpid(), kind=kind)))
        row, _ = read(now, base)
        assert not row['at_rest'] and row['observed_rate'] == 194, (kind, row)
    record.write_text(json.dumps(dict(id='test', state='active', pid=os.getpid(), kind='test', paused=now)))
    turn.unlink()
    row, _ = read(now, base)
    assert row['at_rest'] and row['status'] == 'violated' and row['value'] == 194, row
    record.write_text(json.dumps(dict(id='test', state='active', pid=os.getpid(), kind='job')))
    (pool / 'state.json').write_text(json.dumps(dict(at=now, sample={'idle_units': ['test']})))
    assert read(now, base)[0]['at_rest']
    assert not read(now+300, base)[0]['at_rest'], 'stale idle classifications are not evidence'
    handle.close()
    cost = pool / 'costs.json'
    cost.write_text('{}')
    os.utime(cost, (now-10, now-10))
    assert read(now, base)[0]['value'] is None, 'an entire job finished between endpoint samples'
PY
  pass 'primary turns and detached work preserve the host rate without claiming an idle sample'
}
test_idle_rate_requires_a_quiet_interval
