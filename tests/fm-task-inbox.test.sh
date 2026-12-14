#!/usr/bin/env bash
# tests/fm-task-inbox.test.sh - the per-task steering inbox
# (bin/fm-task-inbox-lib.sh) and the watcher's re-ring ladder.
#
# The inbox+doorbell design replaces typed steer payloads with durable
# sequenced records acknowledged by an atomic mv into handled/; the terminal
# carries only a constant doorbell line, and the watcher re-rings an
# unacknowledged message before escalating once as an ordinary stale wake.
# These tests pin the semantics with real processes:
#   1. A message is written durably and appears in the inbox, byte-exact
#      including newlines, with a doorbell naming the inbox glob, numeric order,
#      and handled/.
#   2. Sequencing dedups per worker lifetime: the handled mv retires a record,
#      re-acking it is a no-op, and an acknowledged sequence is never reissued.
#      The idempotent enqueue (the remote steer leg's primitive) additionally
#      dedups an exact-body re-run onto the existing record, handled or not.
#   3. Concurrent writers serialize on the sequence lock: no clobbered records.
#   4. The re-ring ladder: within grace is quiet, past grace rings, ring
#      spacing holds, a spent budget escalates exactly once, and an
#      acknowledgement resets the ladder for the next message.
#   5. A real fm-watch.sh subprocess re-rings the doorbell for an unhandled
#      aged message on an idle pane WITHOUT waking firstmate, waits on a busy
#      pane, stays silent on a healthy/empty inbox, surfaces unwritable ladder
#      bookkeeping only while its record remains unhandled, and emits exactly
#      one stale wake once the ring budget is spent.
#   6. Dead panes: the doorbell line is a shell no-op when executed by a bare
#      shell, the ring skips an agent the backend classifies dead, and the
#      watcher surfaces such a record exactly once instead of re-ringing.
#   7. A fire-and-forget record stays outside the ladder, but one whose first
#      ring did not land gets exactly one retry ring and never escalates. The
#      retry waits while the worker has an open decision of its own.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TASK_STATUS="$ROOT/bin/fm-task-status.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox)
# The doorbell line canonicalizes its paths, so keep the fixture root
# canonical too (a trailing-slash TMPDIR otherwise yields a double slash).

# Run one library function against a state dir through a subshell that sources
# the production library, so the tests exercise the executable surface rather
# than re-implementing any format knowledge here.
inbox_lib() {  # <state> <function> [args...]
  local state=$1
  shift
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fn=$2
    shift 2
    "$fn" "$@"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

# A fake tmux for the watcher cases: capture-pane replays FM_FAKE_TMUX_CAPTURE,
# display-message yields a numeric cursor row, and every literal send-keys is
# logged to FM_SEND_LOG so a doorbell ring is observable. With
# FM_FAKE_TMUX_AGENT set, the inventory lists window fm-t1 and its
# #{pane_current_command} answers with that value, so `zsh` makes
# fm_backend_tmux_agent_state read the pane as a dead bare shell.
make_watch_stubs() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    if [ "${FM_FAKE_TMUX_SEND_FAIL:-0}" = 1 ]; then
      printf 'send failed\n' >> "${FM_SEND_LOG:-/dev/null}"
      exit 1
    fi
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
      printf '%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
      if [ -n "${FM_ACK_RECORD:-}" ] && [ -f "$FM_ACK_RECORD" ]; then
        mv "$FM_ACK_RECORD" "${FM_ACK_RECORD%/*}/handled/"
      fi
      # A concurrent fire-and-forget send marking its newer record mid-ring.
      if [ -n "${FM_RING_MARKS_RETRY:-}" ]; then
        printf '%s\n' "${FM_RING_MARKS_RETRY##*/}" > "${FM_RING_MARKS_RETRY%/*}/.retry-ring"
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '%s\n' "$FM_FAKE_TMUX_AGENT"; exit 0; } ;;
        *pane_tty*) [ -z "${FM_FAKE_TMUX_AGENT:-}" ] || { printf '\n'; exit 0; } ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -n "${FM_FAKE_TMUX_CAPTURE:-}" ] && [ -f "$FM_FAKE_TMUX_CAPTURE" ]; then
      cat "$FM_FAKE_TMUX_CAPTURE"
    else
      printf '╭────╮\n│    │\n╰────╯\n'
    fi
    exit 0 ;;
  list-windows) [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] || printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  make_fake_crew_state "$fb" >/dev/null
  printf '%s\n' "$fb"
}

watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_TASK_INBOX_GRACE_SECS=1 \
    env "$@" "$WATCH" > "$out" 2>/dev/null &
}

wait_watcher_gone() {  # <pid> [limit-ticks]
  local pid=$1 limit=${2:-600} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

age_path() {  # <path>  (set mtime well past any grace under test)
  touch -t 202001010000 "$1"
}

test_write_is_durable_and_exact() {
  local state rec rec2 doorbell doorbell2 doorbell3 expected actual expected2 actual2 text
  state="$TMP_ROOT/write/state"; mkdir -p "$state"
  text=$'line one\nline two with  spaces\n/slash body\n\n'
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text") \
    || fail "inbox write failed"
  [ -f "$rec" ] || fail "inbox write printed a path that does not exist: $rec"
  case "$rec" in
    "$state/t1.inbox/001.msg") : ;;
    *) fail "first record should be 001.msg under the task inbox, got $rec" ;;
  esac
  expected="$state/expected.body"
  actual="$state/actual.body"
  printf '%s' "$text" > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$rec" > "$actual" \
    || fail "record body could not be read"
  cmp -s "$expected" "$actual" \
    || fail "record body did not preserve trailing and blank-line bytes"
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "no trailing newline") \
    || fail "second inbox write failed"
  expected2="$state/expected-no-newline.body"
  actual2="$state/actual-no-newline.body"
  printf '%s' "no trailing newline" > "$expected2"
  inbox_lib "$state" fm_task_inbox_body "$rec2" > "$actual2" \
    || fail "second record body could not be read"
  cmp -s "$expected2" "$actual2" \
    || fail "record body added a trailing newline"
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  doorbell2=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec2")
  [ "$doorbell" = "$doorbell2" ] \
    || fail "every record in one inbox should ring the same drain-all doorbell"
  assert_contains "$doorbell" "list \"\$FM_TASK_INBOX\"/*.msg" "doorbell should list all unhandled records through FM_TASK_INBOX"
  assert_contains "$doorbell" "'t1.inbox' steering inbox" "doorbell should quote and name the inbox"
  assert_contains "$doorbell" "numeric order" "doorbell should require ordered processing"
  assert_contains "$doorbell" "handled/" "doorbell should name the handled dir"
  assert_contains "$doorbell" "Firstmate instruction waiting" "doorbell should be self-describing"
  case "$doorbell" in
    *$'\n'*) fail "the doorbell must be a single line" ;;
  esac
  mkdir -p "$state/t1.inbox/handled"
  mv -f "$rec2" "$state/t1.inbox/handled/${rec2##*/}"
  doorbell3=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$state/t1.inbox/handled/${rec2##*/}")
  [ "$doorbell3" = "$doorbell" ] \
    || fail "a record already acknowledged into handled/ must still ring its own inbox, got: $doorbell3"
  pass "inbox: a steer is written durably and round-trips byte-exact with a self-describing doorbell"
}

# The doorbell may land in a pane whose agent has exited, where it is a shell
# command line. Execute the real line in real shells and assert it is inert:
# exit 0, no output, and nothing in the inbox touched.
test_doorbell_is_a_shell_noop() {
  local state task rec doorbell sh out before after marker
  state="$TMP_ROOT/noop/state"
  task="x; touch marker; #'s space"
  marker="$state/marker"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  case "$doorbell" in
    ': '*) ;;
    *) fail "the doorbell must start with the shell no-op prefix, got: $doorbell" ;;
  esac
  assert_contains "$doorbell" "'\\''s space.inbox'" \
    "the doorbell should escape an embedded single quote in its quoted inbox name"
  before=$(ls -R "$state/$task.inbox")
  for sh in sh bash zsh; do
    command -v "$sh" >/dev/null 2>&1 || continue
    out=$(cd "$state" && FM_TASK_INBOX="$state/$task.inbox" "$sh" -c "$doorbell" 2>&1) \
      || fail "$sh executed the hostile-path doorbell with a non-zero status: $out"
    [ -z "$out" ] || fail "$sh produced output while executing the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "$sh executed shell syntax embedded in the inbox name"
  done
  # An interactive-style zsh with the line fed on stdin, the closest portable
  # stand-in for a dead pane's login shell reading typed keystrokes.
  if command -v zsh >/dev/null 2>&1; then
    out=$(cd "$state" && printf '%s\n' "$doorbell" | FM_TASK_INBOX="$state/$task.inbox" zsh -s 2>&1) \
      || fail "zsh reading the hostile-path doorbell from stdin failed: $out"
    [ -z "$out" ] || fail "zsh printed while reading the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "zsh executed shell syntax from the stdin doorbell"
  fi
  after=$(ls -R "$state/$task.inbox")
  [ "$before" = "$after" ] || fail "executing the doorbell changed the inbox:"$'\n'"$after"
  [ -f "$rec" ] || fail "executing the doorbell removed the unhandled record"
  pass "inbox: a hostile-name doorbell executes as a no-op in bare shells"
}

test_doorbell_rejects_terminal_controls() {
  local dir state task rec doorbell control label log marker rc
  dir="$TMP_ROOT/control-path"
  state="$dir/state"
  marker="$dir/marker"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  for label in etx esc; do
    case "$label" in
      etx) control=$'\003' ;;
      esc) control=$'\033' ;;
    esac
    task="${control}touch marker; # $label"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
    doorbell=
    rc=0
    doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec") || rc=$?
    [ "$rc" -ne 0 ] || fail "a $label inbox name should make doorbell construction fail"
    [ -z "$doorbell" ] || fail "a rejected $label inbox name emitted doorbell bytes"
    log="$dir/$label.send.log"; : > "$log"
    rc=0
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
      inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
    [ "$rc" = 2 ] || fail "a rejected $label inbox name should return send-failed status 2, got $rc"
    [ ! -s "$log" ] || fail "a $label inbox name reached send-keys:"$'\n'"$(cat "$log")"
    [ ! -e "$marker" ] || fail "a $label inbox name executed its crafted command"
    [ -f "$rec" ] || fail "rejecting a $label inbox name removed the durable record"
  done
  pass "inbox: terminal-control inbox names are rejected without typing"
}

# fm_task_inbox_ring against a backend whose agent classifies dead or missing:
# nothing is typed and the distinct return code lets callers route to recovery.
# An unreadable endpoint still rings, so a blind classifier never starves a
# live worker.
test_ring_skips_dead_agent() {
  local dir state rec log rc
  dir="$TMP_ROOT/ring-dead"
  state="$dir/state"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  log="$dir/send.log"; : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=zsh \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a dead agent should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping the ring must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_MISSING=1 \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a missing endpoint should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a missing endpoint was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping a missing endpoint must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=claude \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "a live agent should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "a live agent did not receive the doorbell"
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "an endpoint the classifier cannot see should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "an unclassifiable endpoint did not receive the doorbell"
  pass "inbox: the ring skips dead or missing endpoints and still rings live or unclassifiable endpoints"
}

# A fake tmux whose pane is a Claude-style composer that keeps its content in
# FM_FAKE_COMPOSER: literal input appends to it, capture renders it wrapped
# between rules, and Enter submits it (logged as SUBMIT) unless
# FM_FAKE_DROP_ENTERS still holds a count of Enters to swallow.
make_composer_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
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
      printf '%s' "$1" >> "$FM_FAKE_COMPOSER"
    elif [ "${1:-}" = Enter ]; then
      drops=$(cat "$FM_FAKE_DROP_ENTERS" 2>/dev/null || echo 0)
      if [ "$drops" -gt 0 ]; then
        echo $((drops - 1)) > "$FM_FAKE_DROP_ENTERS"
      elif [ -s "$FM_FAKE_COMPOSER" ]; then
        printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
        : > "$FM_FAKE_COMPOSER"
      fi
    fi
    exit 0 ;;
  display-message)
    case "$*" in *cursor_y*) printf '2\n'; exit 0 ;; esac
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    rule=$(printf '─%.0s' $(seq 64))
    printf '● done\n%s\n' "$rule"
    if [ -s "$FM_FAKE_COMPOSER" ]; then
      fold -w 60 "$FM_FAKE_COMPOSER" | awk 'NR == 1 { print "❯ " $0; next } { print "  " $0 }'
    else
      printf '❯ \n'
    fi
    printf '%s\n  ? for shortcuts\n' "$rule"
    exit 0 ;;
  list-windows) printf 'fm-t1\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/tmux"
}

# The stuck-doorbell deadlock: a doorbell whose Enter never landed sits in the
# composer, and a ring that skipped every pending composer blocked all later
# rings. Our own exact doorbell is submitted instead; any other pending text
# still skips untouched; and a lost Enter after typing gets one retry.
test_ring_submits_its_own_stuck_doorbell() {
  local dir state rec doorbell log composer drops rc other
  dir="$TMP_ROOT/ring-stuck"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"; drops="$dir/drops"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a composer holding our own stuck doorbell should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the stuck doorbell should be submitted exactly once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the stuck doorbell was left in the composer"

  : > "$log"; printf '%s' "$doorbell" > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a stuck doorbell whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the stuck doorbell once, not retype it:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the stuck doorbell unsubmitted"

  for other in 'a half-typed draft' "$doorbell and a draft"; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "other pending text should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "other pending text was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "other pending text was changed: $(cat "$composer")"
  done

  : > "$log"; : > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a ring whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the doorbell once:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the doorbell unsubmitted"
  pass "inbox: the ring submits its own stuck doorbell, skips other pending text, and retries a lost Enter once on both paths"
}

test_idempotent_write_dedups_exact_body() {
  local state r1 r2 r3 r4 count text
  state="$TMP_ROOT/idem/state"; mkdir -p "$state"
  text=$'re-runnable steer\nsecond line'
  r1=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent write failed"
  [ "$r1" = "$state/t1.inbox/001.msg" ] || fail "first idempotent write should create 001.msg, got $r1"
  # Re-running the same enqueue (the safe recovery after an ambiguous remote
  # transport failure) lands on the SAME record, never a duplicate.
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run failed"
  [ "$r2" = "$r1" ] || fail "an identical re-run should return the existing record, got $r2"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "an identical re-run must not enqueue a duplicate, found $count records"
  # A different body - two logical requests differ at least by their embedded
  # correlation token - still enqueues normally.
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'re-runnable steer\nsecond line changed') \
    || fail "idempotent write of a different body failed"
  [ "$r3" = "$state/t1.inbox/002.msg" ] || fail "a different body should enqueue a new record, got $r3"
  # A body the worker already acknowledged still dedups: the re-run reports
  # the handled record rather than re-delivering an instruction that was
  # already acted on.
  mv "$r1" "$state/t1.inbox/handled/"
  r4=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run after the ack failed"
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] \
    || fail "a re-run of an acknowledged steer should land on the handled record, got $r4"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "a re-run of an acknowledged steer must not re-enqueue it, found $count unhandled records"
  if inbox_lib "$state" fm_task_inbox_find_message "$state" t1 "$text"$'\n' >/dev/null; then
    fail 'receipt lookup ignored a trailing newline'
  fi
  r4=$(inbox_lib "$state" fm_task_inbox_find_message "$state" t1 "$text") || fail 'cannot find the acknowledged receipt'
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] || fail "receipt lookup changed the record, got $r4"
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" fire-and-forget) ||
    fail 'cannot enqueue a distinct delivery mode'
  [ "$r3" = "$state/t1.inbox/003.msg" ] || fail 'normal delivery matched a fire-and-forget request'
  r4=$(inbox_lib "$state" fm_task_inbox_find_message "$state" t1 "$text") || fail 'normal receipt lookup failed'
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] || fail 'fire-and-forget receipt matched a normal request'
  pass "inbox: the idempotent enqueue dedups an exact re-run onto the same record, handled or not"
}

test_receipt_lookup_distinguishes_an_incomplete_read() {
  local state
  state="$TMP_ROOT/receipt-io/state"; mkdir -p "$state"
  inbox_lib "$state" fm_task_inbox_write "$state" t1 'possible receipt' >/dev/null || fail 'cannot write the possible receipt'
  inbox_lib "$state" fm_task_inbox_write "$state" t1 'confirmed receipt' >/dev/null || fail 'cannot write the confirmed receipt'
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    cat() {
      body=$(command cat) || return
      printf "%s" "$body"
      [ "$body" != "possible receipt" ]
    }
    rc=0
    fm_task_inbox_find_message "$2" t1 "possible receipt" >/dev/null || rc=$?
    [ "$rc" = 2 ] || exit 1
    [ "$(fm_task_inbox_find_message "$2" t1 "confirmed receipt")" = "$2/t1.inbox/002.msg" ] || exit 2
    if fm_task_inbox_write_idempotent "$2" t1 "possible receipt" >/dev/null; then exit 3; fi
    [ ! -e "$2/t1.inbox/003.msg" ]
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" || fail 'receipt lookup ignored an I/O error or missed a different match'
  pass 'inbox: a failed read cannot prove delivery or absence, and a different match still proves delivery'
}

test_dependency_delivery_identity() {
  local state line direct observed first second origin
  line='working [at=123]: [to=t1] ready'
  for origin in producer laptop:producer; do
    state="$TMP_ROOT/dependency-${origin//:/-}/state"; mkdir -p "$state"
    direct="Task $origin sent you this status:
$line"
    observed="Your dependency $origin published this status:
$line
Wait: review"
    first=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$observed" '' "$origin" "$line") || fail 'observer delivery failed'
    mv "$first" "$state/t1.inbox/handled/"
    second=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$direct" '' "$origin" "$line") || fail 'addressed delivery failed'
    [ "$second" = "$state/t1.inbox/handled/001.msg" ] || fail 'observer-first delivery repeated an acknowledged status'
    second=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$direct" '' other "$line") || fail 'different producer delivery failed'
    [ "$second" = "$state/t1.inbox/001.msg" ] && fail 'different producers were collapsed'
  done
  pass 'dependency delivery recognizes an acknowledged observer-first status and keeps distinct producers'
}

test_idempotent_write_follows_concurrent_ack() {
  local state rec result count text
  state="$TMP_ROOT/idem-ack-race/state"; mkdir -p "$state"
  text="acknowledge while dedup scans"
  rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "race fixture write failed"
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    eval "$(declare -f fm_task_inbox_body | sed "1s/fm_task_inbox_body/_original_fm_task_inbox_body/")"
    fm_task_inbox_body() {
      candidate=$1
      case "$candidate" in
        */handled/*) ;;
        *) mv "$candidate" "${candidate%/*}/handled/" || return 1
           candidate="${candidate%/*}/handled/${candidate##*/}" ;;
      esac
      _original_fm_task_inbox_body "$candidate" "${@:2}"
    }
    fm_task_inbox_write_idempotent "$2" t1 "$3"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text") \
    || fail "idempotent enqueue failed while acknowledgement moved its candidate"
  [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] \
    || fail "dedup did not follow the concurrently acknowledged record: $result"
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "acknowledgement racing dedup created a duplicate record"
  pass "inbox: idempotent enqueue follows a record concurrently moved to handled"
}

test_handled_mv_dedups_by_sequence() {
  local state r1 r2 oldest r3
  state="$TMP_ROOT/dedup/state"; mkdir -p "$state"
  r1=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "first")
  r2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "second")
  [ "$r2" = "$state/t1.inbox/002.msg" ] || fail "second record should be 002.msg, got $r2"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r1" ] || fail "oldest unhandled should be 001, got $oldest"
  mv "$r1" "$state/t1.inbox/handled/"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r2" ] || fail "after the ack mv the oldest should advance to 002, got $oldest"
  # Re-acking the same message is a no-op: the record is already retired and
  # nothing re-lists it as unhandled.
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/" 2>/dev/null \
    && fail "a second mv of an acked record should find nothing to move"
  mv "$r2" "$state/t1.inbox/handled/"
  if inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1 >/dev/null; then
    fail "a fully handled inbox should report no unhandled record"
  fi
  # An acknowledged sequence is never reissued, so a message is processed at
  # most once per worker lifetime even if every doorbell is duplicated.
  r3=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "third")
  [ "$r3" = "$state/t1.inbox/003.msg" ] || fail "a handled sequence was reissued: $r3"
  pass "inbox: the handled mv is the idempotent ack and sequences are never reissued"
}

test_concurrent_writers_never_clobber() {
  local state i pids=() count
  state="$TMP_ROOT/race/state"; mkdir -p "$state"
  for i in 1 2 3 4 5 6; do
    FM_TASK_INBOX_LOCK_WAIT_SECS=30 inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer number $i" >/dev/null &
    pids+=($!)
  done
  for i in "${pids[@]}"; do
    wait "$i" || fail "a concurrent inbox write failed"
  done
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 6 ] || fail "6 concurrent writes should yield 6 records, got $count:"$'\n'"$(ls "$state/t1.inbox")"
  for i in 1 2 3 4 5 6; do
    grep -rqF "steer number $i" "$state/t1.inbox" \
      || fail "steer number $i was lost in the concurrent write race"
  done
  pass "inbox: concurrent writers serialize on the sequence lock and lose nothing"
}

test_writer_retries_after_a_vanished_lock_collision() {
  local state fakebin marker rec real_ln
  state="$TMP_ROOT/vanished-lock-race/state"
  fakebin="$TMP_ROOT/vanished-lock-race/fakebin"
  marker="$TMP_ROOT/vanished-lock-race/first-ln-failed"
  mkdir -p "$state" "$fakebin"
  real_ln=$(command -v ln)
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
set -u
if [ ! -e "$FM_FAKE_LN_MARKER" ]; then
  : > "$FM_FAKE_LN_MARKER"
  exit 1
fi
exec "$FM_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"

  rec=$(PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_FAKE_LN_MARKER="$marker" \
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer after collision") \
    || fail "a writer abandoned an acquisition whose competing lock had already vanished"
  [ -f "$rec" ] || fail "the retry after a vanished lock collision did not write its record"
  pass "inbox: a writer retries when a competing lock vanishes after its failed claim"
}

test_ladder_writes_ignore_vanished_inbox() {
  local state rec
  state="$TMP_ROOT/vanished/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "retired task")
  rm -rf "$state/t1.inbox"
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping should ignore a concurrently removed inbox"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec" \
    || fail "escalation bookkeeping should ignore a concurrently removed inbox"
  [ ! -e "$state/t1.inbox" ] || fail "bookkeeping recreated a retired task inbox"
  pass "inbox: ladder bookkeeping ignores a concurrently removed inbox"
}

test_fire_and_forget_records_never_enter_the_ladder() {
  local state fire tracked action
  state="$TMP_ROOT/fire-and-forget/state"; mkdir -p "$state"
  fire=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fire-and-forget record entered the re-ring ladder: $action"
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $tracked 0" ] \
    || fail "a fire-and-forget record hid the later tracked steer: $action"
  [ -f "$fire" ] || fail "excluding fire-and-forget from escalation removed its durable record"
  pass "inbox: fire-and-forget records stay durable and outside the ladder"
}

test_fire_and_forget_retry_is_owed_once() {
  local state fire tracked action
  state="$TMP_ROOT/faf-retry/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry/config"
  : > "$TMP_ROOT/faf-retry/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a retry inside grace should be quiet, got: $action"
  age_path "$state/t1.inbox/.retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "an aged retry mark should be due its ring, got: $action"
  # An ordinary record's ladder rings the same inbox, so the retry waits behind it.
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $tracked" ] || fail "a pending ordinary record should own the ring, got: $action"
  mv "$tracked" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "the retry should resume once the ordinary record is handled, got: $action"
  # Once spent, the record is quiet for good: no second retry and no escalation.
  inbox_lib "$state" fm_task_inbox_clear_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a spent retry rang or escalated again: $action"
  # An acknowledged record drops its mark.
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  mv "$fire" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an acknowledged record's retry should be dropped, got: $action"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "an acknowledged record kept its retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: a fire-and-forget record whose ring did not land is owed exactly one retry"
}

# A retry mark is ignored while config/wait-no-turns is absent.
test_fire_and_forget_retry_is_quiet_without_the_flag() {
  local state fire action
  state="$TMP_ROOT/faf-retry-off/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry-off/config"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry-off/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an absent flag still owed a retry ring, got: $action"
  [ -e "$state/t1.inbox/.retry-ring" ] || fail "an absent flag removed a retry mark it should have left"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: without config/wait-no-turns a fire-and-forget retry mark stays quiet"
}

test_ring_ladder_policy() {
  local state rec action
  state="$TMP_ROOT/ladder/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "do the thing")
  # Within grace: quiet.
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fresh unhandled message inside grace should be quiet, got: $action"
  # Past grace: one ring is due.
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged unhandled message should be due a ring, got: $action"
  # A just-recorded ring holds the spacing: quiet until another grace elapses.
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a ring within the spacing window should be quiet, got: $action"
  # Backdate the ladder: the next ring becomes due, and at the budget the
  # action turns into a single escalation.
  printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged ladder should ring again, got: $action"
  printf '001.msg\t3\t100\n' > "$state/t1.inbox/.ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $rec 3" ] || fail "a spent ring budget should escalate, got: $action"
  # Escalation fires at most once per message.
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an escalated message should stay quiet for recovery, got: $action"
  # The acknowledgement resets the ladder: the next message starts fresh.
  mv "$rec" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a handled inbox should be quiet, got: $action"
  [ ! -e "$state/t1.inbox/.escalated" ] || fail "the ack should clear the escalation marker"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "next thing")
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "the next message should start a fresh ladder, got: $action"
  pass "inbox: the re-ring ladder paces by grace, escalates once, and resets on ack"
}

setup_watch_case() {  # <name> -> echoes case dir; state in <dir>/state
  local name=$1 dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/state" "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  make_watch_stubs "$dir" >/dev/null
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  printf '%s\n' "$dir"
}

idle_capture() {  # <dir>
  printf '╭────╮\n│    │\n╰────╯\n' > "$1/idle.capture"
  printf '%s\n' "$1/idle.capture"
}

watch_pause_check() {  # <declaration> [<script-dir>]
  bash -c '
    . "$1"
    SCRIPT_DIR=${3:-$SCRIPT_DIR}
    printf "%s\n" "$2" > "$STATE/t1.status"
    paused_until_resume sess:fm-t1 t1 "$2" || exit $?
    [ -z "${!:-}" ] || wait "$!"
  ' _ "$WATCH" "$@"
}

test_watcher_resumes_timed_pause_once() {
  local word dir state log rec line rings
  for word in until hasta; do
    dir=$(setup_watch_case "timed-pause-$word")
    state="$dir/state"; log="$dir/send.log"; rec="$state/t1.inbox/001.msg"
    # Each call sources a fresh watcher shell, as the other inbox checks do.
    resume_check() {
      PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
        FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
        FM_FAKE_TMUX_AGENT=claude watch_pause_check "$1"
    }
    for line in \
      "paused [at=100]: wait $word 2099-01-01T00:00Z" \
      "paused [at=$(date +%s)]: wait $word malformed" \
      "captain-held: wait $word 2000-01-01T00:00Z"; do
      resume_check "$line" || fail "future or invalid pause check failed"
      [ ! -f "$rec" ] || fail "resume without an elapsed pause deadline"
    done
    line="paused [key=timer]: wait $word 2000-01-01T00:00:00Z"
    resume_check "$line" || fail "elapsed pause check failed"
    [ -f "$rec" ] || fail "no resume after $word deadline"
    assert_contains "$(inbox_lib "$state" fm_task_inbox_body "$rec")" \
      'Recheck the waiting condition and resume' "timed pause resume body"
    resume_check "$line" || fail "repeat pause check failed"
    mv "$rec" "$state/t1.inbox/handled/"
    resume_check "$line" || fail "acknowledged pause check failed"
    [ ! -f "$state/t1.inbox/002.msg" ] || fail "duplicate $word resume after restart"
    rings=$(grep -c 'Firstmate instruction waiting' "$log" || true)
    [ "$rings" = 1 ] || fail "$word deadline rang $rings times"
  done
  pass "watcher: until/hasta deadlines send one durable resume, surviving acknowledgement and restart"
}

test_watcher_resumes_load_pause() {
  local dir state rec line
  dir=$(setup_watch_case load-pause); state="$dir/state"; rec="$state/t1.inbox/001.msg"
  # Keep this wait reachable regardless of the host's default per-core ceiling.
  mkdir -p "$dir/config"
  printf '12\nmax-load1 30\n' > "$dir/config/lane-capacity"
  # shellcheck disable=SC2016 # the stub expands the variable when invoked
  printf '#!/usr/bin/env bash\nprintf "load averages: %%s, 1.00, 1.00\\n" "$FM_TEST_LOAD"\n' > "$dir/fakebin/uptime"
  chmod +x "$dir/fakebin/uptime"
  load_check() {
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
      FM_SEND_LOG="$dir/send.log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
      FM_FAKE_TMUX_AGENT=claude FM_TEST_LOAD="$1" watch_pause_check "$2"
  }
  line='paused [at=100]: Pruebas detenidas por carga; reanudar cuando load1 < 30 y Firstmate lo indique.'
  load_check 30 "$line" || fail 'load check at threshold failed'
  # An earlier version could mark a conditional pause as a legacy recheck.
  printf '100' > "$state/.paused-resumed-sess_fm-t1"
  : > "$state/.pause-legacy-checked-t1"
  load_check unknown "$line" || fail 'unknown load check failed'
  [ ! -f "$rec" ] || fail 'resumed at threshold or on unknown load'
  load_check 29.9 "$line" || fail 'load check below threshold failed'
  [ -f "$rec" ] || fail 'no resume below recorded load threshold'
  assert_contains "$(inbox_lib "$state" fm_task_inbox_body "$rec")" 'Recheck the waiting condition and resume' 'load resume body'
  load_check 29 "$line" || fail 'repeated load check failed'
  [ ! -f "$state/t1.inbox/002.msg" ] || fail 'duplicate load resume'
  pass 'watcher: recorded load threshold sends one durable resume after the load falls'
}

test_watcher_rechecks_unreachable_load_pause() {
  local dir state rec line
  dir=$(setup_watch_case unreachable-load); state="$dir/state"; rec="$state/t1.inbox/001.msg"
  mkdir -p "$dir/config"
  printf '12\nmax-load1 40\n' > "$dir/config/lane-capacity"
  line='paused [at=100]: wait for load1 < 4'
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_SEND_LOG="$dir/send.log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_FAKE_TMUX_AGENT=claude watch_pause_check "$line" || fail 'unreachable pause check failed'
  [ -f "$rec" ] || fail 'existing unreachable pause was not rechecked'
  assert_contains "$(inbox_lib "$state" fm_task_inbox_body "$rec")" 'below the admission ceiling' 'unreachable pause guidance'
  pass 'watcher requests a new exit for an existing unreachable load wait'
}

test_watcher_timed_pause_notice_survives_failed_send() {
  local dir state rec line n i
  dir=$(setup_watch_case timed-pause-failed-send)
  state="$dir/state"; rec="$state/t1.inbox"
  mkdir -p "$dir/stub" "$rec"
  printf 'exec bash "%s/bin/fm-tasks-axi.sh" "$@"\n' "$ROOT" > "$dir/stub/fm-tasks-axi.sh"
  # A parked pane has no doorbell: the steer is queued, then fm-send exits nonzero.
  # shellcheck disable=SC2016 # the stub body expands when it runs
  printf '#!/usr/bin/env bash\nn=$(find "$FM_STATE_OVERRIDE/t1.inbox" -name "*.msg" | wc -l)\nprintf x > "$FM_STATE_OVERRIDE/t1.inbox/$((n + 1)).msg"\nexit 3\n' > "$dir/stub/fm-send.sh"
  chmod +x "$dir/stub/fm-send.sh"
  line="paused [at=1795052481]: wait until 2000-01-01T00:00Z"
  for i in 1 2 3; do
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" watch_pause_check "$line" "$dir/stub" || fail 'timed pause check failed'
  done
  n=$(find "$rec" -name '*.msg' | wc -l)
  [ "$n" = 1 ] || fail "failed send re-queued the same deadline $n times"
  pass "watcher: a deadline notice is sent once per declared at= even when fm-send exits nonzero"
}

test_watcher_rerings_idle_pane_quietly() {
  local dir state out log pid rec
  dir=$(setup_watch_case rering)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  local i=0
  while [ "$i" -lt 600 ]; do
    grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" "$log" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never re-rang the doorbell:"$'\n'"$(cat "$log")"; }
  kill -0 "$pid" 2>/dev/null \
    || fail "a healthy re-ring must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  [ ! -s "$state/.wake-queue" ] \
    || { kill "$pid" 2>/dev/null; fail "a healthy re-ring queued a wake:"$'\n'"$(cat "$state/.wake-queue")"; }
  # The acknowledgement silences the ladder: no further doorbells after the mv.
  mv "$rec" "$state/t1.inbox/handled/"
  sleep 2.5
  : > "$log"
  sleep 2.5
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "the watcher kept ringing after the ack:"$'\n'"$(cat "$log")"
  pass "watcher: an unhandled aged message on an idle pane re-rings without waking firstmate, and the ack silences it"
}

# A fresh process for each check proves the busy budget survives watcher restarts.
busy_steer_check() {  # <case-dir> [capture] [busy-max]
  local activity=busy
  [ "${2:-$1/busy.capture}" = "$1/busy.capture" ] || activity=idle
  "$ROOT/bin/fm-busy-event.sh" apply "$1/state" t1 "$activity" --current-gen \
    --source claude-hook --event fixture >/dev/null || fail "Claude activity fixture failed"
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="${2:-$1/busy.capture}" \
    FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_BUSY_MAX="${3-2}" \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$1/check.out" 2>&1
}

busy_case() {
  local dir
  dir=$(setup_watch_case "$1")
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/state" t1 --state busy \
    --source claude-hook --event fixture >/dev/null || fail "Claude activity arm failed"
  printf 'some output\nBUSYTOKEN active\n' > "$dir/busy.capture"
  inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "please continue" >/dev/null
  printf '%s' "$dir"
}

test_watcher_reports_overdue_ack() {
  local dir state out log pid rec
  dir=$(busy_case overdue-ack)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"
  rec="$state/t1.inbox/001.msg"
  age_path "$rec"
  "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 busy --current-gen \
    --source claude-hook --event fixture >/dev/null || fail 'worker busy event was not recorded'
  FM_HOME="$dir" watch_bg "$state" "$dir/fakebin" "$out" FM_SEND_LOG="$log" \
    FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  # The pane observer runs beside the poll. Wait for the watcher to deliver
  # its result, which can arrive after the first poll has completed.
  wait_for_exit "$pid" 1200 \
    || fail "overdue inbox wake failed: $(cat "$out")"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF 'inbox acknowledgement overdue while the worker is busy' "$out" \
    || fail "live watcher did not surface the overdue acknowledgement: $(cat "$out")"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  [ ! -s "$log" ] || fail 'overdue acknowledgement typed into a busy pane'
  [ -f "$rec" ] || fail 'escalation removed the durable instruction'
  busy_steer_check "$dir"
  [ "$(grep -cF 'inbox acknowledgement overdue' "$state/.wake-queue")" = 1 ] \
    || fail 'the same overdue message escalated again'
  pass 'watcher: an overdue busy inbox escalates once without typing'

  dir=$(busy_case overdue-decision)
  rec="$dir/state/t1.inbox/001.msg"
  age_path "$rec"
  printf 'needs-decision [key=next]: waiting for a decision\n' > "$dir/state/t1.status"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -qF 'inbox acknowledgement overdue while the worker waits for a decision' "$dir/state/.wake-queue" \
    || fail 'an open decision hid an overdue acknowledgement'
  [ ! -s "$dir/send.log" ] && [ -f "$rec" ] || fail 'escalation interfered with the waiting worker'
  pass 'watcher: an open decision cannot hide an overdue inbox acknowledgement'
}

test_watcher_waits_on_busy_pane() {
  local dir check
  dir=$(busy_case busywait)
  for check in 1 2 3 4 5 6 7 8; do
    busy_steer_check "$dir"
    [ ! -s "$dir/state/.wake-queue" ] || fail "busy deferral $check woke firstmate across restart"
  done
  [ ! -s "$dir/send.log" ] || fail "busy escalation typed into the pane"
  [ "$(cut -f2 "$dir/state/t1.inbox/.busy-state")" = 8 ] || fail "busy deferrals were not exercised"
  [ ! -e "$dir/state/t1.inbox/.ring-state" ] || fail "busy work spent delivery attempts"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "busy escalation lost the steer"
  pass "watcher: busy deferrals stay silent across restarts and never type"
}

test_watcher_busy_budget_resets_on_ring_and_ack() {
  local dir rec
  dir=$(busy_case busy-reset)
  busy_steer_check "$dir"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "idle transition did not ring"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "delivered ring did not reset busy budget"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next steer")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "ack did not reset busy budget for already queued successor"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -e "$dir/state/t1.inbox/.busy-state" ] || fail "empty inbox retained busy budget"
  pass "watcher: delivery and acknowledgement reset the durable busy budget"
}

test_watcher_busy_bookkeeping_failure_surfaces() {
  local dir
  dir=$(busy_case busy-unwritable)
  mkdir "$dir/state/t1.inbox/.busy-state"
  busy_steer_check "$dir"
  grep -q 'bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "unwritable busy budget silently deferred forever"
  [ ! -s "$dir/send.log" ] || fail "bookkeeping failure typed into busy pane"
  pass "watcher: unwritable busy bookkeeping surfaces without typing"
}

# Fail only the busy-state unlink, leaving reads and escalation-marker writes
# available. Unlike directory permissions, this fault also works as root in CI.
block_busy_reset() {  # <case-dir>
  local real_rm
  real_rm=$(command -v rm)
  cat > "$1/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in */t1.inbox/.busy-state) exit 1 ;; esac
done
exec "$real_rm" "\$@"
SH
  chmod +x "$1/fakebin/rm"
}

test_watcher_successor_busy_reset_failure_surfaces() {
  local mode=$1 dir rec check capture
  dir=$(busy_case "successor-reset-failure-$mode")
  busy_steer_check "$dir"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  [ "$mode" != busy ] || capture="$dir/busy.capture"
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    if [ "$mode" = busy ]; then
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor inherited its predecessor's busy count"
      continue
    fi
    [ "$(wc -l < "$dir/state/.wake-queue" 2>/dev/null | tr -d ' ')" = 1 ] \
      || fail "$mode successor must surface once, including check $check"
  done
  [ "$mode" != busy ] || return 0
  [ "$(cat "$dir/state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "reset failure did not mark the successor as escalated"
  case "$mode" in
    idle)
      grep -q 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" || fail "successor lost the reset failure reason"
      [ "$(cut -f1 "$dir/state/t1.inbox/.busy-state")" = 001.msg ] || fail "successor fixture did not retain predecessor state"
      ;;
    busy)
      grep -q 'stuck-busy after 2 consecutive' "$dir/state/.wake-queue" || fail "successor did not get its own busy budget"
      ;;
  esac
  [ ! -s "$dir/send.log" ] || fail "reset failure tried delivery before reporting the error"
  [ -f "$rec" ] || fail "reset failure lost the queued successor"
  pass "watcher: $mode successor surfaces once despite unremovable predecessor bookkeeping"
}

test_watcher_nonbusy_reset_failure_escalates_once() {
  local mode=$1 dir rec capture check
  dir=$(busy_case "reset-failure-$mode")
  rec="$dir/state/t1.inbox/001.msg"
  busy_steer_check "$dir"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  if [ "$mode" = protected ]; then
    printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
  fi
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    [ "$(grep -c 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" 2>/dev/null)" = 1 ] \
      || fail "$mode reset failure repeated or lost its wake on check $check"
  done
  [ "$(cat "$dir/state/t1.inbox/.escalated")" = 001.msg ] || fail "$mode reset failure was not marked escalated"
  [ ! -s "$dir/send.log" ] || fail "$mode reset failure typed into the pane"
  [ -f "$rec" ] || fail "$mode reset failure lost the unhandled instruction"
  # The marker belongs to this record, not the next one after repair and ack.
  rm "$dir/fakebin/rm"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "after repair")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "$mode repair did not restore delivery"
  [ "$(cut -f1 "$dir/state/t1.inbox/.ring-state")" = "${rec##*/}" ] || fail "$mode repair lost the delivery ladder"
  pass "watcher: persistent $mode busy-reset failure escalates once and later instructions still deliver"
}

test_watcher_busy_limit_validation() {
  local limit=$1 expected=$2 dir
  dir=$(busy_case "busy-limit-$limit")
  # Other cases exercise persistence across watcher restarts. These checks
  # exercise successive polls in one watcher, without reloading it each time.
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" t1 busy --current-gen \
    --source claude-hook --event fixture >/dev/null || fail "Claude activity fixture failed"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$dir/state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" FM_TASK_INBOX_GRACE_SECS=0 \
    FM_TASK_INBOX_BUSY_MAX="$limit" bash -c '
      . "$1"
      for ((check=1; check<=$2; check++)); do
        inbox_steer_check sess:fm-t1 t1 || exit 1
        [ ! -s "$FM_STATE_OVERRIDE/.wake-queue" ] || exit 1
      done
      printf done > "$3"
    ' _ "$WATCH" "$((expected + 1))" "$dir/polls-finished" > "$dir/check.out" 2>&1 \
    || fail "busy limit '$limit' escalated or failed: $(cat "$dir/check.out")"
  [ -f "$dir/polls-finished" ] || fail "busy limit '$limit' did not complete every poll"
  [ ! -s "$dir/state/.wake-queue" ] || fail "busy limit '$limit' queued a wake"
  [ ! -s "$dir/send.log" ] || fail "busy limit '$limit' typed into the pane"
  pass "watcher: busy limit '$limit' cannot turn working into a stuck verdict"
}

test_watcher_retry_ignores_busy_reset_failure() {
  local dir rec check
  dir=$(busy_case retry-reset-failure)
  busy_steer_check "$dir"
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "one-shot steer" fire-and-forget)
  inbox_lib "$dir/state" fm_task_inbox_mark_retry "$dir/state" t1 "$rec"
  block_busy_reset "$dir"
  for check in 1 2 3; do
    FM_CONFIG_OVERRIDE="$dir/config" busy_steer_check "$dir" "$(idle_capture "$dir")"
    [ ! -s "$dir/state/.wake-queue" ] || fail "fire-and-forget retry escalated a busy reset failure on check $check"
  done
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/send.log")" = 1 ] || fail "fire-and-forget retry did not ring exactly once"
  [ ! -e "$dir/state/t1.inbox/.retry-ring" ] || fail "fire-and-forget retry kept its retry mark"
  [ ! -e "$dir/state/t1.inbox/.escalated" ] || fail "fire-and-forget retry entered escalation"
  [ -f "$rec" ] || fail "fire-and-forget retry lost its instruction"
  pass "watcher: unremovable obsolete busy state does not block or escalate a fire-and-forget retry"
}

test_watcher_successor_escalation_stays_quiet() {
  local mode=$1 dir rec agent='' missing=0 check
  dir=$(busy_case "successor-$mode")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "predecessor did not ring"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  case "$mode" in
    busy)
      busy_steer_check "$dir"
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor escalated on its first busy check"
      ;;
    dead) agent=zsh ;;
    missing) missing=1 ;;
    unwritable) mkdir "$dir/state/t1.inbox/.busy-state" ;;
  esac
  FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
  if [ "$mode" = busy ]; then
    [ ! -s "$dir/state/.wake-queue" ] || fail "busy successor escalated"
    return 0
  fi
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "$mode successor did not escalate"
  for check in 1 2 3; do
    FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
    [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] \
      || fail "$mode successor escalation repeated on check $check with stale predecessor ring history"
  done
  [ "$(cut -f1 "$dir/state/t1.inbox/.ring-state")" = 001.msg ] \
    || fail "$mode successor changed the predecessor's delivery history"
  [ "$(wc -l < "$dir/send.log" | tr -d ' ')" = 1 ] || fail "$mode successor was typed into"
  [ -f "$rec" ] || fail "$mode successor lost its unhandled instruction"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next instruction")
  [ "$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$dir/state" fm_task_inbox_due_action "$dir/state" t1)" = "ring $rec" ] \
    || fail "$mode successor escalation suppressed the next instruction"
  pass "watcher: $mode successor escalates once despite stale predecessor ring history"
}

test_watcher_nonbusy_attempt_resets_busy_streak() {
  local mode=$1 dir capture send_fail=0
  dir=$(busy_case "busy-reset-$mode")
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode first busy check escalated"
  capture=$(idle_capture "$dir")
  case "$mode" in
    protected)
      printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
      ;;
    failed) send_fail=1 ;;
  esac
  FM_FAKE_TMUX_SEND_FAIL="$send_fail" busy_steer_check "$dir" "$capture"
  case "$mode" in
    protected) [ ! -s "$dir/send.log" ] || fail "protected composer was typed into" ;;
    failed) grep -q '^send failed$' "$dir/send.log" || fail "delivery failure was not exercised" ;;
  esac
  [ "$(cut -f2 "$dir/state/t1.inbox/.ring-state")" = 1 ] \
    || fail "$mode delivery did not consume one ordinary attempt"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode non-busy delivery did not reset the busy streak"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "fresh busy streak escalated"
  [ "$(cut -f2 "$dir/state/t1.inbox/.ring-state")" = 1 ] \
    || fail "$mode busy checks changed the ordinary attempt ladder"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "$mode lost the unhandled instruction"
  pass "watcher: a non-busy $mode delivery breaks the busy streak and preserves the attempt ladder"
}

test_watcher_quiet_on_healthy_inbox() {
  local dir state out log pid
  dir=$(setup_watch_case healthy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  mkdir -p "$state/t1.inbox/handled"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  sleep 4
  kill -0 "$pid" 2>/dev/null || fail "the watcher exited on a healthy empty inbox:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "an empty inbox rang a doorbell:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "an empty inbox queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a healthy or empty inbox stays completely silent"
}

test_watcher_ack_silences_unwritable_ladder() {
  local dir state out log pid rec rings i=0
  dir=$(setup_watch_case ack-unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/t1.inbox/.ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_ACK_RECORD="$rec" FM_TASK_INBOX_RING_MAX=99
  pid=$!
  while [ "$i" -lt 600 ]; do
    [ -f "$state/t1.inbox/handled/001.msg" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$state/t1.inbox/handled/001.msg" ] \
    || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true; fail "the doorbell stub did not acknowledge the record"; }
  sleep 2
  kill -0 "$pid" 2>/dev/null \
    || fail "the watcher escalated ladder failure after the record was acknowledged:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "acknowledgement should silence retries, got $rings doorbells:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "an acknowledged record queued a bookkeeping wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: acknowledgement silences an unwritable ladder without a stale wake"
}

test_watcher_surfaces_unwritable_ladder() {
  local dir state out log pid rec rings wakes
  dir=$(setup_watch_case unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/t1.inbox/.ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher silently retried with unwritable ladder bookkeeping"; }
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected one doorbell before the bookkeeping wake, got $rings:"$'\n'"$(cat "$log")"
  wakes=$(grep -cF 'steering-inbox ladder bookkeeping unwritable' "$state/.wake-queue" || true)
  [ "$wakes" = 1 ] \
    || fail "expected exactly one bookkeeping-unwritable stale wake, got $wakes:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$state/t1.inbox/.ring-state cannot be written" "$state/.wake-queue" \
    || fail "the stale wake did not identify the unwritable ladder:"$'\n'"$(cat "$state/.wake-queue")"
  [ -f "$rec" ] || fail "the unhandled record disappeared during bookkeeping failure"
  grep -qF 'stale:' "$out" \
    || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  pass "watcher: unwritable ladder bookkeeping surfaces a stale wake after the doorbell"
}

test_watcher_pays_fire_and_forget_retry_once() {
  local dir state out log pid fire rings i=0
  dir=$(setup_watch_case faf-retry)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  while [ "$i" -lt 600 ]; do
    if grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && \
      [ ! -e "$state/t1.inbox/.retry-ring" ]; then
      break
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  # The ring can be logged before its retry marker is retired under load.
  i=0
  while [ "$i" -lt 600 ] && [ -e "$state/t1.inbox/.retry-ring" ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  sleep 3
  kill -0 "$pid" 2>/dev/null \
    || fail "a fire-and-forget retry must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "a fire-and-forget retry queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the retry mark"
  [ ! -e "$state/t1.inbox/.ring-state" ] || fail "a fire-and-forget retry entered the re-ring ladder"
  [ -f "$fire" ] || fail "the retry ring removed the durable record"
  pass "watcher: a fire-and-forget record's owed retry rings exactly once and never escalates"
}

# One watcher inbox check against an idle pane, through the production watcher
# functions, so a status log the case writes is not also read as a wake.
steer_check_once() {  # <case-dir> [output-file]
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$1")" FM_TASK_INBOX_GRACE_SECS=1 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" >"${2:-/dev/null}" 2>&1
}

test_watcher_holds_retry_while_the_worker_decides() {
  local dir state log fire rings
  dir=$(setup_watch_case faf-retry-decision)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  printf 'needs-decision [key=pick]: ship alpha or beta?\n' > "$state/t1.status"
  inbox_lib "$state" fm_task_inbox_write "$state" t1 "checkpoint while waiting" >/dev/null
  steer_check_once "$dir"
  steer_check_once "$dir"
  [ ! -s "$state/.wake-queue" ] || fail "decision wait queued a stale wake"
  [ ! -s "$log" ] || fail "the retry rang a worker waiting on its own decision:"$'\n'"$(cat "$log")"
  [ -e "$state/t1.inbox/.retry-ring" ] || fail "the held retry lost its mark"

  mv "$state/t1.inbox/002.msg" "$state/t1.inbox/handled/"
  printf 'resolved [key=pick]: alpha\n' >> "$state/t1.status"
  steer_check_once "$dir"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring once the decision closed, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: a fire-and-forget retry waits out the worker's own decision, then rings once"
}

test_watcher_retry_keeps_a_newer_mark() {
  local dir state log fire newer rings
  dir=$(setup_watch_case faf-retry-newer)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  newer=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "newer steer" fire-and-forget)
  FM_RING_MARKS_RETRY="$newer" steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected the owed retry to ring once, got $rings:"$'\n'"$(cat "$log")"
  [ "$(cat "$state/t1.inbox/.retry-ring" 2>/dev/null)" = "${newer##*/}" ] \
    || fail "the spent retry removed a newer record's mark written during its ring"
  age_path "$state/t1.inbox/.retry-ring"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 2 ] || fail "the newer record's retry did not ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the newer retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: spending a retry keeps a newer record's mark written during its ring"
}

test_watcher_escalates_once_after_budget() {
  local dir state out log pid rec rings
  dir=$(setup_watch_case escalate)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  if ! wait_watcher_gone "$pid" "$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 10))"; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "the watcher never escalated a spent ring budget: output=$(cat "$out" 2>/dev/null); rings=$(cat "$log" 2>/dev/null); ring_state=$(cat "$state/t1.inbox/.ring-state" 2>/dev/null); queue=$(cat "$state/.wake-queue" 2>/dev/null)"
  fi
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly 1 doorbell before escalation, got $rings:"$'\n'"$(cat "$log")"
  grep -qF 'unread firstmate instruction' "$state/.wake-queue" \
    || fail "the escalation should queue a stale wake naming the unread instruction:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$rec" "$state/.wake-queue" \
    || fail "the stale wake should name the record path:"$'\n'"$(cat "$state/.wake-queue")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue")" = 1 ] \
    || fail "the escalation must fire exactly once:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF 'stale:' "$out" || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  pass "watcher: a spent ring budget emits exactly one ordinary stale wake for recovery"
}

test_watcher_dead_pane_escalates_once_without_ringing() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never surfaced a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a dead pane should surface exactly one stale wake:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "agent has exited" "$state/.wake-queue" \
    || fail "the stale wake should say the agent has exited:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF "$rec" "$state/.wake-queue" || fail "the stale wake should name the record path"
  [ -f "$rec" ] || fail "the durable record must survive for recovery"
  [ "$(cat "$state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "the escalation marker should suppress further surfacing of this record"
  [ ! -e "$state/t1.inbox/.ring-state" ] || fail "a dead pane must not enter the re-ring ladder"
  # The ladder is capped: nothing further is due for this record, so no later
  # poll rings the dead pane or queues a second wake.
  [ "$(inbox_lib "$state" fm_task_inbox_due_action "$state" t1)" = quiet ] \
    || fail "a dead pane already surfaced must be quiet on later polls"
  pass "watcher: a positively dead pane is never typed into and surfaces exactly one stale wake"
}

test_watcher_dead_pane_ignores_stale_busy_state() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane-busy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  "$ROOT/bin/fm-busy-event.sh" arm "$state" t1 --state busy \
    --source claude-hook --event fixture >/dev/null || fail "Claude activity arm failed"
  printf 'some output\nBUSYTOKEN active\n' > "$dir/busy.capture"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" \
    FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "stale busy state hid a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a busy-marked dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a busy-marked dead pane should surface exactly once:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  [ -f "$rec" ] || fail "the durable record must survive stale busy-state recovery"
  [ "$(cat "$state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "stale busy-state recovery should suppress repeated surfacing"
  pass "watcher: dead-pane recovery overrides stale busy state"
}

if [ "${FM_TEST_ONLY:-}" = test_watcher_reports_overdue_ack ]; then
  test_watcher_reports_overdue_ack
  exit $?
fi

if [ -z "${FM_INBOX_TEST_GROUP:-}" ]; then
  FM_INBOX_TEST_GROUP=library bash "$0" &
  library_pid=$!
  FM_INBOX_TEST_GROUP=watcher-a bash "$0" &
  watcher_a_pid=$!
  FM_INBOX_TEST_GROUP=watcher-b bash "$0" &
  watcher_b_pid=$!
  result=0
  wait "$library_pid" || result=1
  wait "$watcher_a_pid" || result=1
  wait "$watcher_b_pid" || result=1
  exit "$result"
fi

if [ "$FM_INBOX_TEST_GROUP" = library ]; then
test_write_is_durable_and_exact
test_doorbell_is_a_shell_noop
test_doorbell_rejects_terminal_controls
test_ring_skips_dead_agent
test_ring_submits_its_own_stuck_doorbell
test_dependency_observation() (
  local route=$1 dir state origin
  dir=$(make_case "dependency-$route"); state="$dir/state"
  origin=producer
  [ "$route" != remote ] || origin=mate:producer
  mkdir -p "$dir/data" "$dir/config"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" bash -s -- "$WATCH" "$origin" <<'SH' || fail "dependency observer fixture failed ($route)"
source "$1"
origin=$2
pause="paused [key=review]: [wait-task=$origin] review"
printf '%s\n' "$pause" > "$STATE/waiter.status"
printf 'park_phase=parked\n' > "$STATE/waiter.parked"
printf 'working: initial\n' > "$STATE/producer.status"
fm_dependency_send() {
  if [ "${FM_SEND_DEFER_PARKED_STATUS:-0}" != 1 ]; then
    printf '%s\n' "$4" >> "$STATE/resumes"
  fi
  fm_task_inbox_write_idempotent "$STATE" "$1" "$2" '' "$3" "$4" >/dev/null
}
fm_dependency_remote_file() { cat "$STATE/producer.status"; }
fm_dependency_remote_attachments() { printf '%s\n' "$4"; }
observe() {
  case "$origin" in
    *:*) fm_dependency_remote_tick waiter "$origin" "$pause" ;;
    *) fm_dependency_local_result waiter "$origin" "$pause" ;;
  esac
}
observe || exit 1
# Redeclaring the wait must retain the publication cursor.
pause="paused [key=review]: [wait-task=$origin] still reviewing"
printf '%s\n' "$pause" >> "$STATE/waiter.status"
for i in 1 2 3 4 5 6; do
  printf 'paused [key=lab-%s]: trial\nresolved [key=lab-%s]: finished\n' "$i" "$i"
done >> "$STATE/producer.status"
cat >> "$STATE/producer.status" <<'STATUS'
working: routine progress
paused: [to=someone-else] another worker's result
paused [review-action=review-abc] [review-owner=primary] [reviewer=waiter]: review abc
paused: [to=waiter] resultado único
needs-decision [key=choice]: Firstmate must choose
blocked [key=access]: Firstmate needs to restore access
done: the result
note: report saved
STATUS
cp "$STATE/producer.status" "$FM_HOME/source.before"
observe && observe || exit 1
cmp "$FM_HOME/source.before" "$STATE/producer.status" || exit 1
for file in "$STATE/waiter.inbox"/*.msg; do
  fm_task_inbox_body "$file" | sed -n '2p'
done > "$FM_HOME/received"
if ! diff -u <(sed -n '16,20p' "$FM_HOME/source.before") "$FM_HOME/received"; then
  printf 'Inbox records (%s): %s\n' "$origin" "$(wc -l < "$FM_HOME/received")"
  exit 1
fi
diff -u <(printf 'done: the result\n') "$STATE/resumes" || exit 1
printf 'failed [key=final]: could not continue\n' >> "$STATE/producer.status"
observe && observe || exit 1
diff -u <(printf 'done: the result\nfailed [key=final]: could not continue\n') "$STATE/resumes"
SH
  pass "dependency observer preserves ordered results and leaves a parked worker alone until completion ($route)"
)

test_dependency_request_identity() (
  local dir state
  dir=$(make_case dependency-request-identity); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" bash -s -- "$WATCH" <<'SH' || fail 'dependency requests did not follow the wait identity'
source "$1"
printf 'kind=scout\nspawn_gen=p1\n' > "$STATE/producer.meta"
printf 'kind=scout\nspawn_gen=w1\n' > "$STATE/waiter.meta"
fm_dependency_send() {
  fm_task_inbox_write_idempotent "$STATE" "$1" "$2" '' "${3:-}" "${4:-}" >/dev/null
}
request() {
  fm_dependency_local_result waiter producer "$(status_declared_wait_line "$STATE/waiter.status")"
  wait
}
count() { find "$STATE/producer.inbox" -name '*.msg' | wc -l | tr -d ' '; }
first='paused [key=review] [at=10]: [wait-task=producer] review'
second='paused [key=review] [at=20]: [wait-task=producer] reworded [to=someone-else]'
printf '%s\n' "$first" > "$STATE/waiter.status"
request
printf 'resolved [key=unrelated]: answered\n%s\n' "$second" >> "$STATE/waiter.status"
request
reword_count=$(count)
[ "$reword_count" = 1 ] || { echo "Reworded wait produced $reword_count requests"; exit 1; }
printf 'resolved [key=review]: reviewed\n%s\n' "$first" >> "$STATE/waiter.status"
request
[ "$(count)" = 2 ] || exit 2
# A pre-upgrade receipt retains its old generation fields after an ACK.
printf 'producer w1 p1 5\n%s\n' "$first" > "$STATE/.dependency-request-waiter"
mkdir -p "$STATE/producer.inbox/handled"
mv "$STATE/producer.inbox/"*.msg "$STATE/producer.inbox/handled/"
printf 'kind=scout\nspawn_gen=p2\n' > "$STATE/producer.meta"
request
printf 'kind=scout\nspawn_gen=p3\n' > "$STATE/producer.meta"
request
printf 'kind=scout\nspawn_gen=w2\n' > "$STATE/waiter.meta"
request
[ "$(count)" = 2 ] || exit 3

direct='paused [key=review] [at=30]: [wait-task=producer] [to=producer] please check'
printf 'resolved [key=review]: reviewed\n%s\n' "$direct" >> "$STATE/waiter.status"
fm_task_inbox_write_idempotent "$STATE" producer "Task waiter sent you this status:
$direct" '' waiter "$direct" >/dev/null
request
[ "$(count)" = 3 ] || exit 6
direct='paused [key=review] [at=40]: [wait-task=producer] [to=producer] ready now'
printf 'resolved [key=review]: reviewed\n%s\n' "$direct" >> "$STATE/waiter.status"
request
fm_task_inbox_write_idempotent "$STATE" producer "Task waiter sent you this status:
$direct" '' waiter "$direct" >/dev/null
[ "$(count)" = 4 ] || exit 7
printf 'kind=scout\nspawn_gen=p4\n' > "$STATE/producer.meta"
request
[ "$(count)" = 4 ] || exit 8

# The old marker contains the text of the request already sent.
printf '%s\n' "$direct" > "$STATE/.dependency-request-waiter"
printf '%s\n' 'paused [key=review] [at=50]: [wait-task=producer] restated after upgrade' >> "$STATE/waiter.status"
request
[ "$(count)" = 4 ] || exit 9

# A genuinely different producer gets its own request, even after a failed send.
printf 'kind=scout\nspawn_gen=q1\n' > "$STATE/other.meta"
printf 'resolved [key=review]: reviewed\npaused [key=review] [at=60]: [wait-task=other] new result\n' >> "$STATE/waiter.status"
fm_dependency_send() { return 1; }
fm_dependency_local_request waiter other "$(status_declared_wait_line "$STATE/waiter.status")" && exit 10
[ -f "$STATE/.dependency-request-waiter.failed" ] || exit 11
fm_dependency_send() {
  fm_task_inbox_write_idempotent "$STATE" "$1" "$2" '' "${3:-}" "${4:-}" >/dev/null
}
# Retry once the normal retry interval has elapsed.
sed '1s/.*/1/' "$STATE/.dependency-request-waiter.failed" > "$STATE/retry-record"
mv "$STATE/retry-record" "$STATE/.dependency-request-waiter.failed"
fm_dependency_local_request waiter other "$(status_declared_wait_line "$STATE/waiter.status")" || exit 12
[ "$(find "$STATE/other.inbox" -name '*.msg' | wc -l | tr -d ' ')" = 1 ] || exit 13
[ ! -e "$STATE/.dependency-request-waiter.failed" ] || exit 14
SH
  pass 'dependency requests coalesce with directed delivery and recur only for a new wait'
)

test_dependency_ship_terminal() (
  local dir state
  dir=$(make_case dependency-ship-terminal); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config" "$dir/repo"
  git -C "$dir/repo" init -q -b main || fail 'cannot create dependency fixture'
  git -C "$dir/repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm base --allow-empty ||
    fail 'cannot create dependency base'
  git -C "$dir/repo" checkout -qb fm/producer || fail 'cannot create dependency branch'
  git -C "$dir/repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm result --allow-empty ||
    fail 'cannot create dependency result'
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" bash -s -- "$WATCH" <<'SH' || fail 'ship terminal delivery or integration release was lost or duplicated'
source "$1"
printf 'kind=ship\nproject=%s/repo\nbase_branch=main\nbranch=fm/producer\n' "$FM_HOME" > "$STATE/producer.meta"
for id in waiter already-landed failed-waiter; do
  printf 'kind=scout\n' > "$STATE/$id.meta"
  printf 'park_phase=parked\n' > "$STATE/$id.parked"
  printf 'paused [key=release] [at=%s]: [wait-task=producer] waiting for integration\n' "$(date +%s)" > "$STATE/$id.status"
done
printf 'done [at=2]: ready in branch fm/producer\n' > "$STATE/producer.status"
pause_backlog_hold() { return 1; }
fm_dependency_local_request() { :; }
fm_dependency_send() {
  fm_task_inbox_write_idempotent "$STATE" "$1" "$2" '' "$3" "$4" >/dev/null
}
pause_operation_start() {
  [ "$3" = pause_timed_delivery ] || return 1
  fm_task_inbox_write "$STATE" "$1" "${10}" >/dev/null
}
tick() { paused_until_resume "fixture:$1" "$1" "$(status_declared_wait_line "$STATE/$1.status")"; }
tick waiter && wait || exit 1
grep -Fq 'done [at=2]: ready in branch fm/producer' "$STATE/waiter.inbox/001.msg" || exit 2
git -C "$FM_HOME/repo" branch -f main fm/producer >/dev/null || exit 3
tick waiter && tick already-landed || exit 4
grep -Fq 'Your declared pause condition has been reached' "$STATE/waiter.inbox/002.msg" || exit 5
grep -Fq 'Your declared pause condition has been reached' "$STATE/already-landed.inbox/001.msg" || exit 6
for id in waiter already-landed; do
  found=$(grep -lF 'done [at=2]: ready in branch fm/producer' "$STATE/$id.inbox"/*.msg | wc -l | tr -d ' ')
  [ "$found" = 1 ] || { echo "Terminal publication count for $id: $found"; exit 7; }
done
printf 'failed [at=3]: producer could not deliver\nnote: report stored\n' >> "$STATE/producer.status"
tick failed-waiter && tick failed-waiter || exit 8
grep -Fq 'failed [at=3]: producer could not deliver' "$STATE/failed-waiter.inbox/001.msg" &&
  [ ! -e "$STATE/failed-waiter.inbox/002.msg" ]
SH
  pass 'ship terminal status arrives once before or at integration and the wait still releases'
)

case "${FM_TEST_ONLY:-}" in
  test_dependency_observation_local) test_dependency_observation local; exit $? ;;
  test_dependency_observation_remote) test_dependency_observation remote; exit $? ;;
  test_dependency_request_identity) test_dependency_request_identity; exit $? ;;
  test_dependency_ship_terminal) test_dependency_ship_terminal; exit $? ;;
esac
test_dependency_observation local
test_dependency_observation remote
test_dependency_request_identity
test_dependency_ship_terminal

# Exercise the two delivery routes with the real status command and watcher.
test_directed_dependency_delivers_once() (
  # shellcheck source=tests/watch-triage-helpers.sh
  . "$ROOT/tests/watch-triage-helpers.sh"
  local dir state window watcher count
  dir=$(make_case dependency-minimal); state="$dir/state"; window=test:fm-parked
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure task fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  printf 'window=%s\nkind=scout\nharness=claude\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf 'window=test:fm-producer\nkind=scout\nharness=claude\nbackend=tmux\n' > "$state/producer.meta"
  printf 'working: initial\n' > "$state/producer.status"
  printf 'building' > "$dir/pane.txt"
  export FM_FAKE_TMUX_WINDOWS=$'fm-parked\nfm-producer'
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" parked paused '[wait-task=producer] espero respuesta' >/dev/null || fail 'cannot declare wait'
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-task-status.sh" producer working '[to=parked] resultado único' >/dev/null || fail 'cannot publish directed status'
  prime_status_seen "$state" "$state/producer.status"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · parked' FM_WATCH_HANDLING_SUCCESSOR=1 FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 & watcher=$!
  wait_poll_cycle "$state" "$watcher" 1800 || { reap "$watcher"; fail 'watcher did not complete a cycle'; }
  reap "$watcher"
  count=$(grep -lF 'resultado único' "$state/parked.inbox/"*.msg | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "directed publication reached the inbox $count times"
  pass 'one directed publication and an observer cycle deliver one status'
)
test_directed_dependency_delivers_once


# A failed request to a producer, such as one that cannot resume, is retried
# after FM_DEPENDENCY_RETRY_SECS rather than on every watcher pass, and the
# pass does not wait for a slow send.
test_failed_dependency_request_waits_before_retrying() (
  local dir state sends started prior
  dir=$(make_case dependency-retry); state="$dir/state"
  printf 'window=fixture:fm-producer\nkind=scout\nbackend=tmux\nharness=codex\n' > "$state/producer.meta"
  request() {  # <send rc> <declaration>
    printf '%s\n' "$2" >> "$state/waiter.status"
    # shellcheck disable=SC2016,SC2031 # Expanded by the inner shell; ROOT is set once at the top.
    FM_HOME="$dir" STATE="$state" SCRIPT_DIR="$ROOT/bin" bash -c '
      . "$SCRIPT_DIR/fm-wake-lib.sh"; . "$SCRIPT_DIR/fm-classify-lib.sh"
      . "$SCRIPT_DIR/fm-backend.sh"; . "$SCRIPT_DIR/fm-task-dependency-lib.sh"
      fm_general_pause_applies() { return 1; }
      send_rc=$1
      fm_dependency_send() { echo send >> "$STATE/sends"; return "$send_rc"; }
      fm_dependency_local_result waiter producer "$2"
      wait
    ' _ "$1" "$2" || fail 'the dependency request failed'
  }
  request 1 'paused: [wait-task=producer] first'
  request 1 'paused: [wait-task=producer] first'
  sends=$(wc -l < "$state/sends" | tr -d ' ')
  [ "$sends" = 1 ] || fail "a failed request was resent on the next pass ($sends sends)"
  request 1 'paused: [wait-task=producer] second'
  [ "$(wc -l < "$state/sends" | tr -d ' ')" = 2 ] || fail 'a new wait did not send at once'
  prior=$(sed -n '2p' "$state/.dependency-request-waiter.failed")
  printf '%s\n%s\n' "$(( $(date +%s) - 700 ))" "$prior" > "$state/.dependency-request-waiter.failed"
  request 0 'paused: [wait-task=producer] second'
  [ "$(wc -l < "$state/sends" | tr -d ' ')" = 3 ] || fail 'a failed request was not retried after its interval'
  [ ! -e "$state/.dependency-request-waiter.failed" ] || fail 'a delivered request kept its failure record'
  request 0 'paused: [wait-task=producer] second'
  [ "$(wc -l < "$state/sends" | tr -d ' ')" = 3 ] || fail 'a delivered request was sent again'
  rm -f "$state/.dependency-request-waiter"
  printf 'paused: [wait-task=producer] slow\n' >> "$state/waiter.status"
  started=$(date +%s)
  # shellcheck disable=SC2016,SC2031 # Expanded by the inner shell; ROOT is set once at the top.
  FM_HOME="$dir" STATE="$state" SCRIPT_DIR="$ROOT/bin" bash -c '
    . "$SCRIPT_DIR/fm-wake-lib.sh"; . "$SCRIPT_DIR/fm-classify-lib.sh"
    . "$SCRIPT_DIR/fm-backend.sh"; . "$SCRIPT_DIR/fm-task-dependency-lib.sh"
    fm_general_pause_applies() { return 1; }
    fm_dependency_send() { sleep 5; }
    fm_dependency_local_result waiter producer "paused: [wait-task=producer] slow"
  ' || fail 'the slow dependency request failed'
  [ $(($(date +%s) - started)) -lt 4 ] || fail 'the watcher pass waited for a slow send'
  pass 'a failed dependency request waits its interval before the next attempt'
)
test_failed_dependency_request_waits_before_retrying

test_addressed_progress_waits_for_a_parked_worker() (
  local dir state note
  local -a fixture_env
  dir=$(make_case addressed-parked); state="$dir/state"
  mkdir -p "$dir/config" "$dir/data"
  printf 'window=fixture:fm-recipient\nkind=scout\nbackend=tmux\nharness=codex\n' > "$state/recipient.meta"
  printf 'park_phase=parked\npark_cause=general-pause\n' > "$state/recipient.parked"
  printf '1\nfixture general pause\n' > "$state/.pause-general"
  fixture_env=(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data"
    FM_CONFIG_OVERRIDE="$dir/config" PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=zsh)

  note='[to=recipient] estimated delivery in two hours'
  env "${fixture_env[@]}" "$TASK_STATUS" producer working "$note" > "$dir/progress.out" 2>&1 ||
    fail "could not publish addressed progress: $(cat "$dir/progress.out")"
  grep -Fq "$note" "$state/recipient.inbox/001.msg" || fail 'the parked inbox lost the estimate'
  [ ! -s "$state/.wake-queue" ] || fail "addressed progress woke supervision: $(cat "$state/.wake-queue")"
  ! grep -Fq 'could not resume' "$dir/progress.out" || fail 'an estimate attempted to resume the parked worker'

  env "${fixture_env[@]}" "$TASK_STATUS" producer 'done' '[to=recipient] completed the requested review' >/dev/null
  grep -Fq 'completed the requested review' "$state/recipient.inbox/002.msg" || fail 'the parked inbox lost the result'
  grep -Fq $'\tsignal\tproducer.status\t' "$state/.wake-queue" || fail 'a real completion stopped waking the primary'
  ! grep -Fq 'dependency-delivery:' "$state/.wake-queue" || fail 'a saved result was reported as a delivery failure'
  [ -f "$state/recipient.parked" ] || fail 'a status publication lifted the recipient pause'
  pass 'addressed progress stays in the parked inbox and a real completion remains actionable'
)
test_addressed_progress_waits_for_a_parked_worker

test_idempotent_write_dedups_exact_body
test_receipt_lookup_distinguishes_an_incomplete_read
test_dependency_delivery_identity
test_idempotent_write_follows_concurrent_ack
test_handled_mv_dedups_by_sequence
test_concurrent_writers_never_clobber
test_writer_retries_after_a_vanished_lock_collision
test_ladder_writes_ignore_vanished_inbox
test_fire_and_forget_records_never_enter_the_ladder
test_fire_and_forget_retry_is_owed_once
test_fire_and_forget_retry_is_quiet_without_the_flag
test_ring_ladder_policy
elif [ "$FM_INBOX_TEST_GROUP" = watcher-a ]; then
test_watcher_rerings_idle_pane_quietly
test_watcher_resumes_timed_pause_once
test_watcher_resumes_load_pause
test_watcher_rechecks_unreachable_load_pause
test_watcher_timed_pause_notice_survives_failed_send
test_watcher_waits_on_busy_pane
test_watcher_reports_overdue_ack
test_watcher_busy_budget_resets_on_ring_and_ack
test_watcher_busy_bookkeeping_failure_surfaces
test_watcher_successor_busy_reset_failure_surfaces idle
test_watcher_successor_busy_reset_failure_surfaces busy
test_watcher_nonbusy_reset_failure_escalates_once idle
test_watcher_nonbusy_reset_failure_escalates_once protected
test_watcher_busy_limit_validation 999999999999999999999999999999 2
test_watcher_busy_limit_validation 1000000000 2
test_watcher_busy_limit_validation 0 2
test_watcher_busy_limit_validation 000 2
test_watcher_busy_limit_validation '' 2
test_watcher_busy_limit_validation invalid 2
test_watcher_busy_limit_validation 1 1
test_watcher_busy_limit_validation 3 3
elif [ "$FM_INBOX_TEST_GROUP" = watcher-b ]; then
test_watcher_retry_ignores_busy_reset_failure
test_watcher_successor_escalation_stays_quiet busy
test_watcher_successor_escalation_stays_quiet dead
test_watcher_successor_escalation_stays_quiet missing
test_watcher_successor_escalation_stays_quiet unwritable
test_watcher_nonbusy_attempt_resets_busy_streak protected
test_watcher_nonbusy_attempt_resets_busy_streak failed
test_watcher_quiet_on_healthy_inbox
test_watcher_ack_silences_unwritable_ladder
test_watcher_surfaces_unwritable_ladder
test_watcher_pays_fire_and_forget_retry_once
test_watcher_holds_retry_while_the_worker_decides
test_watcher_retry_keeps_a_newer_mark
test_watcher_escalates_once_after_budget
test_watcher_dead_pane_escalates_once_without_ringing
test_watcher_dead_pane_ignores_stale_busy_state
else
  fail "unknown inbox test group: $FM_INBOX_TEST_GROUP"
fi
