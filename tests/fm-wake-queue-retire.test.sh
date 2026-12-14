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

test_worker_pin_failure_isolation() (
  local dir generation real_mktemp
  dir=$(make_case worker-pin-failure)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_DIAGNOSTICS=0
  mkdir -p "$FM_HOME"
  real_mktemp=$(command -v mktemp)
  export REAL_MKTEMP="$real_mktemp"
  cat > "$dir/fakebin/mktemp" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in */.wake-worker-offers.XXXXXX) [ "${FAIL_PIN:-1}" != 1 ] || exit 1 ;; */fm-wake-held.XXXXXX) [ "${FAIL_HELD:-0}" != 1 ] || exit 1 ;; esac
exec "$REAL_MKTEMP" "$@"
SH
  chmod +x "$dir/fakebin/mktemp"
  printf '100\t1\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: waiting\n101\t2\tcheck\tinbox\tindependent control\n' > "$dir/state/.wake-queue"
  printf '99-8\n' > "$dir/state/.wake-worker-offers"
  printf 'abandoned\n' > "$dir/state/.wake-worker-offers.ABC123"
  PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/out" 2> "$dir/err" || fail 'unrelated fallback delivery failed when pin allocation failed'
  grep -Fq 'independent control' "$dir/out" || fail 'unrelated notice was withheld'
  ! grep -Fq 'last message: waiting' "$dir/out" || fail 'unprotected worker notice was offered'
  [ ! -e "$dir/state/.wake-worker-offers.ABC123" ] || fail 'abandoned scratch was not reaped'
  generation=$(fm_test_wake_generation "$dir/err")
  [ -n "$generation" ] || fail 'missing unrelated notice receipt'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 1,2 --recovery-generation "$generation" > "$dir/ack" 2> "$dir/ack.err" || fail 'unrelated acknowledgement failed'
  [ "$(cut -f2 "$dir/state/.wake-queue")" = 1 ] || fail 'acknowledgement changed the withheld worker notice'
  # A mixed batch remains deliverable when the worker-only held scratch fails.
  printf '100\t9\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: retained\n' > "$dir/state/.wake-queue"
  bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/held-prior" 2> "$dir/held-prior.err" || fail 'prior held-scratch control delivery failed'
  generation=$(fm_test_wake_generation "$dir/held-prior.err")
  printf '101\t10\tcheck\tworker-message:other\tcheck: worker other stopped without declared status; last message: new\n102\t11\tcheck\tinbox\tmixed independent\n' >> "$dir/state/.wake-queue"
  FAIL_HELD=1 PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/held-mixed" 2> "$dir/held-mixed.err" || fail 'mixed delivery failed on held scratch allocation'
  grep -Fq 'mixed independent' "$dir/held-mixed" || fail 'mixed independent notice was withheld'
  ! grep -Fq 'last message: new' "$dir/held-mixed" || fail 'new unprotected worker was offered'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 9,10,11 --recovery-generation "$generation" > "$dir/held-ack" 2> "$dir/held-ack.err" || fail 'mixed receipt failed'
  [ "$(cut -f2 "$dir/state/.wake-queue")" = 10 ] || fail 'mixed receipt lost prior claim or consumed new worker'
  printf '100\t12\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: protected\n101\t13\tcheck\tinbox\theld-only independent\n' > "$dir/state/.wake-queue"
  FAIL_HELD=1 FAIL_PIN=0 PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/held-only" 2> "$dir/held-only.err" || fail 'mixed delivery failed when only held scratch was unavailable'
  grep -Fq 'held-only independent' "$dir/held-only" || fail 'held-only independent notice was withheld'
  grep -Fq 'last message: protected' "$dir/held-only" || fail 'protected worker was withheld'
  generation=$(fm_test_wake_generation "$dir/held-only.err")
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 12,13 --recovery-generation "$generation" > "$dir/held-only-ack" 2> "$dir/held-only-ack.err" || fail 'held-only receipt failed'
  [ ! -s "$dir/state/.wake-queue" ] || fail 'held-only receipt did not consume both offered rows'
  printf '100\t1\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: waiting\n' > "$dir/state/.wake-queue"
  # A failed filtered snapshot must not claim an unshown independent row.
  printf '100\t14\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: previous\n' > "$dir/state/.wake-queue"
  bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/copy-prior" 2> "$dir/copy-prior.err" || fail 'copy control prior delivery failed'
  generation=$(fm_test_wake_generation "$dir/copy-prior.err")
  [ -n "$generation" ] || fail 'copy control missing prior receipt'
  printf '101\t15\tcheck\tinbox\tcopy independent\n' >> "$dir/state/.wake-queue"
  cp "$dir/state/.main-eligible-rows" "$dir/prior-claims"
  export REAL_CAT
  REAL_CAT=$(command -v cat)
  cat > "$dir/fakebin/cat" <<'SHCAT'
#!/usr/bin/env bash
case "${1:-}" in */.wake-queue.actor-view.*) [ "${FAIL_COPY:-0}" != 1 ] || exit 1 ;; esac
exec "$REAL_CAT" "$@"
SHCAT
  chmod +x "$dir/fakebin/cat"
  if FAIL_COPY=1 PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/copy-failed" 2> "$dir/copy-failed.err"; then fail 'copy failure unexpectedly succeeded'; fi
  [ ! -s "$dir/copy-failed" ] || fail 'failed copy presented output'
  cmp -s "$dir/prior-claims" "$dir/state/.main-eligible-rows" || fail 'failed copy changed claims'
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  [ "$(fm_wake_main_pending_reminder "$dir/state/.main-eligible-rows")" = 1 ] || fail 'failed copy suppressed reminder'
  bash "$ROOT/bin/fm-wake-grant.sh" activate "$$" copy-branch || fail 'copy branch activation failed'
  bash "$ROOT/bin/fm-wake-grant.sh" publish copy-branch 15 || fail 'unshown row could not be granted'
  bash "$ROOT/bin/fm-wake-grant.sh" deactivate "$$" copy-branch || fail 'copy branch deactivation failed'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 14,15 --recovery-generation "$generation" > "$dir/copy-ack" 2> "$dir/copy-ack.err" || fail 'prior copy receipt failed'
  [ "$(cut -f2 "$dir/state/.wake-queue")" = 15 ] || fail 'prior receipt consumed unshown independent row'
  printf '100\t1\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: waiting\n' > "$dir/state/.wake-queue"
  # Native delivery must make the same safe selection on pin failure.
  printf '101\t3\tcheck\tinbox\tnative control\n' >> "$dir/state/.wake-queue"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  PATH="$dir/fakebin:$PATH" fm_wake_delivery_snapshot main > "$dir/native" || fail 'native snapshot failed for unrelated notice'
  jq -es 'map(.sequence) == ["3"]' "$dir/native" >/dev/null || fail 'native snapshot offered an unprotected worker or lost its control'
  printf '100\t4\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: final\n' > "$dir/state/.wake-queue"
  bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/final" 2> "$dir/final.err" || fail 'final worker delivery failed'
  generation=$(fm_test_wake_generation "$dir/final.err")
  [ -n "$generation" ] || fail 'missing final worker receipt'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 4 --recovery-generation "$generation" > "$dir/final-ack" 2> "$dir/final-ack.err" || fail 'final worker acknowledgement failed'
  [ ! -s "$dir/state/.wake-queue" ] && [ ! -e "$dir/state/.wake-worker-offers" ] || fail 'last acknowledgement left stale pin state'
  # An earlier, genuinely offered worker retains its receipt if a later
  # allocation fails, even though that later drain cannot offer it again.
  printf '100\t5\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: prior\n' > "$dir/state/.wake-queue"
  bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/prior" 2> "$dir/prior.err" || fail 'prior worker delivery failed'
  generation=$(fm_test_wake_generation "$dir/prior.err")
  [ -n "$generation" ] || fail 'missing prior receipt'
  PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/retry" 2> "$dir/retry.err" || fail 'retry failed with prior receipt'
  ! grep -Fq 'last message: prior' "$dir/retry" || fail 'retry offered unprotected worker'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 5 --recovery-generation "$generation" > "$dir/prior-ack" 2> "$dir/prior-ack.err" || fail 'prior acknowledgement failed'
  [ ! -s "$dir/state/.wake-queue" ] || fail 'prior receipt was lost after pin failure'
  # A native retry must keep the already pinned row in its manifest so both
  # adapters resume authenticated partial progress, even with another notice.
  printf '100\t6\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: multipart\n101\t7\tcheck\tinbox\tother\n' > "$dir/state/.wake-queue"
  fm_wake_delivery_snapshot main > "$dir/initial" || fail 'initial native snapshot failed'
  PATH="$dir/fakebin:$PATH" fm_wake_delivery_snapshot main > "$dir/retry-native" || fail 'native retry failed'
  python3 - "$ROOT" "$dir/initial" "$dir/retry-native" "$dir" <<'PYTEST' || fail 'native adapter partial progress was lost'
import hashlib, importlib.util, json, pathlib, sys, types
root, initial, retry, directory = map(pathlib.Path, sys.argv[1:])
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
old = [json.loads(x) for x in initial.read_text().splitlines()]
new = [json.loads(x) for x in retry.read_text().splitlines()]
worker = next(row for row in old if row['sequence'] == '6')
claude = load('claude_receipt', root / 'bin/fm-claude-wake-receipt.py')
attempt = {'token': 'test', 'part': None, 'progress': {'offset': 1}}
assert claude.choose_rows(attempt, new, worker) == [worker]
assert attempt['part'][0] == 1
codex = load('codex_rpc', root / 'bin/fm-codex-native-rpc.py')
old_line = (json.dumps(worker) + '\n').encode()
previous = directory / 'previous-attempt'
previous.write_bytes(old_line)
progress = {'attempt_sha256': hashlib.sha256(old_line).hexdigest(), 'next_byte': 1, 'total': len(worker['body'].encode())}
codex.read_input = lambda limit: ''
args = types.SimpleNamespace(progress=json.dumps(progress), previous_attempt=str(previous), manifest=str(retry), message_file=str(directory / 'message'), attempt=str(directory / 'attempt'))
result = codex.form_batch(args)
assert result['resumed'] and result['part']['start'] == 1
PYTEST
  : > "$dir/state/.wake-queue"
  printf '100-6\n' > "$dir/state/.wake-worker-offers"
  fm_wake_delivery_snapshot main > "$dir/empty-native" || fail 'empty native snapshot failed'
  [ ! -e "$dir/state/.wake-worker-offers" ] || fail 'empty native snapshot did not retry stale pin cleanup'
  printf '101\t8\tcheck\tinbox\tindependent only\n' > "$dir/state/.wake-queue"
  FAIL_HELD=1 PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/only" 2> "$dir/only.err" || fail 'independent delivery depended on worker scratch'
  grep -Fq 'independent only' "$dir/only" || fail 'independent notice not delivered'
  [ -n "$(fm_test_wake_generation "$dir/only.err")" ] || fail 'independent notice missing receipt'
  pass 'pin allocation failure withholds worker notices and delivers unrelated notices'
)

if [ "${FM_TEST_ONLY:-}" = worker-pin-failure ]; then
  test_worker_pin_failure_isolation
  exit $?
fi

test_fallback_worker_receipt_race() (
  local dir generation diagnostics
  for diagnostics in 0 1; do
    dir=$(make_case "fallback-worker-receipt-$diagnostics")
    export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_DIAGNOSTICS="$diagnostics"
    mkdir -p "$FM_HOME"
    printf '100\t1\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: old\n100\t2\tcheck\tinbox\tindependent control\n' > "$dir/state/.wake-queue"
    printf '100-1 0 100\n100-2 0 100\n' > "$dir/state/.wake-presented"
    printf 'working [at=90]: before notice\n' > "$dir/state/task.status"
    export RACE_DIR="$dir" RACE_ROOT="$ROOT" RACE_DATE
    RACE_DATE=$(command -v date)
    cat > "$dir/fakebin/date" <<'HOOK'
#!/usr/bin/env bash
if grep -Fq 'last message: old' "$RACE_DIR/out" 2>/dev/null && mkdir "$RACE_DIR/raced" 2>/dev/null; then
  grep -qxF 1 "$FM_STATE_OVERRIDE/.main-eligible-rows" || exit 1
  printf 'working [at=200]: resumed\n' > "$FM_STATE_OVERRIDE/task.status"
  bash "$RACE_ROOT/bin/fm-wake-drain.sh" --fingerprint-row 2 check inbox > "$RACE_DIR/scoped" 2> "$RACE_DIR/scoped.err" || exit 1
fi
exec "$RACE_DATE" "$@"
HOOK
    chmod +x "$dir/fakebin/date"
    PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/out" 2> "$dir/err" || fail "fallback failed during turnover (diagnostics=$diagnostics)"
    [ -s "$dir/scoped" ] || fail 'concurrent scoped lookup did not run'
    generation=$(fm_test_wake_generation "$dir/err")
    [ -n "$generation" ] || fail 'missing fallback generation'
    bash "$ROOT/bin/fm-wake-drain.sh" --ack 1 --recovery-generation "$generation" > "$dir/ack" 2> "$dir/ack.err" || fail 'fallback acknowledgement failed'
    ! grep -Fq 'no presented wake matched' "$dir/ack.err" || fail "fallback lost exact receipt (diagnostics=$diagnostics)"
    [ "$(cut -f2 "$dir/state/.wake-queue")" = 2 ] || fail 'acknowledgement lost independent row'
    [ ! -e "$dir/state/.wake-worker-offers" ] || fail 'acknowledgement left a completed pin'
  done
  pass 'fallback preserves an exact receipt through turnover with and without diagnostics'
)

if [ "${FM_TEST_ONLY:-}" = fallback-worker-receipt ]; then
  test_fallback_worker_receipt_race
  exit $?
fi

test_superseded_worker_turns() (
  local dir generation
  dir=$(make_case superseded-worker-turn)
  export FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/state" FM_DIAGNOSTICS=1
  mkdir -p "$FM_HOME"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  printf 'working [at=200]: resumed work\n' > "$STATE/task.status"
  {
    printf '100\t1\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: old\n'
    printf '300\t2\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: new\n'
    printf '100\t3\tcheck\tworker-message:missing\tcheck: worker missing stopped without declared status; last message: unknown\n'
    printf '100\t4\tcheck\tinbox\tcheck: independent control\n'
    printf '100\t5\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: already shown\n'
    printf '100\t6\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: no clock\n'
  } > "$FM_WAKE_QUEUE"
  printf '100-1 0 100\n300-2 0 300\n100-3 0 100\n100-4 0 100\n100-5 150 100\n' > "$STATE/.wake-presented"
  fm_wake_delivery_snapshot main | jq -es 'map(.sequence) == ["2","3","4","5","6"]' >/dev/null ||
    fail 'native view did not retire only the positively superseded turn'
  [ "$(cut -f2 "$FM_WAKE_QUEUE" | tr '\n' ' ')" = '2 3 4 5 6 ' ] || fail 'native cleanup removed an uncertain, shown or distinct notice'
  printf 'paused [at=250]: waiting for a job\n' >> "$STATE/task.status"
  printf '100\t7\tcheck\tworker-message:task\tcheck: worker task stopped without declared status; last message: old fallback\n' >> "$FM_WAKE_QUEUE"
  printf '100-7 0 100\n' >> "$STATE/.wake-presented"
  bash "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain" 2> "$dir/drain.err" || fail 'fallback drain failed'
  ! grep -Fq 'old fallback' "$dir/drain" || fail 'fallback presented a superseded notice'
  grep -Fq 'independent control' "$dir/drain" || fail 'the fallback lost an independent notice'
  grep -Fq 'already shown' "$dir/drain" || fail 'the fallback lost the shown notice'
  grep -Fq 'no clock' "$dir/drain" || fail 'the fallback lost an ambiguous notice'
  generation=$(fm_test_wake_generation "$dir/drain.err")
  [ -n "$generation" ] || fail 'fallback did not issue a receipt generation'
  bash "$ROOT/bin/fm-wake-drain.sh" --ack 5 --recovery-generation "$generation" > "$dir/ack" 2> "$dir/ack.err" || fail 'shown notice could not be acknowledged'
  ! grep -Fq 'no presented wake matched' "$dir/ack.err" || fail 'the shown notice lost its exact receipt'
  ! awk -F '\t' '$2 == 5 { found=1 } END { exit !found }' "$FM_WAKE_QUEUE" || fail 'acknowledged notice remains queued'
  printf '100\t8\tcheck\tworker-message:flight\tcheck: worker flight stopped without declared status; last message: in flight\n' > "$FM_WAKE_QUEUE"
  printf '100-8 0 100\n' > "$STATE/.wake-presented"
  printf 'working [at=90]: before the notice\n' > "$STATE/flight.status"
  fm_wake_delivery_snapshot main > "$dir/attempt" || fail 'could not prepare native delivery'
  printf 'working [at=200]: resumed during delivery\n' > "$STATE/flight.status"
  fm_wake_delivery_snapshot main > "$dir/next" || fail 'could not inspect a later native delivery'
  grep -Fq 'in flight' "$FM_WAKE_QUEUE" || fail 'a native delivery in flight lost its exact receipt'
  verify_attempt() { return 0; }
  fm_wake_delivery_retire main "$dir/attempt" "$dir/attempt" verify_attempt || fail 'native receipt could not be applied'
  [ ! -s "$FM_WAKE_QUEUE" ] || fail 'the confirmed native receipt did not retire its exact row'
  {
    printf '200\t9\tcheck\tworker-message:same\tcheck: worker same stopped without declared status; last message: simultaneous\n'
    printf '100\t10\tcheck\tworker-message:legacy\tcheck: worker legacy stopped without declared status; last message: no timestamp\n'
  } > "$FM_WAKE_QUEUE"
  printf '200-9 0 200\n100-10 0 100\n' > "$STATE/.wake-presented"
  printf 'working [at=200]: same second\n' > "$STATE/same.status"
  printf 'working: no authoritative timestamp\n' > "$STATE/legacy.status"
  fm_wake_delivery_snapshot main | jq -es 'map(.sequence) == ["9","10"]' >/dev/null ||
    fail 'ambiguous same-second or legacy evidence retired a notice'
  pass 'superseded worker turn retires while newer, uncertain and independent notices survive'
)

if [ "${FM_TEST_ONLY:-}" = superseded-worker-turn ]; then
  test_superseded_worker_turns
  exit $?
fi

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
